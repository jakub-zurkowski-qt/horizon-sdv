#!/bin/bash

# Copyright (c) 2026 The Qt Company Ltd., All Rights Reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#         http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Logs the workstation user in to Squish with the Qt Account stored in Secret Manager (JSON
# {"email": "...", "password": "..."}): runs `squishconfig --license-qt-account --login --disable-telemetry` as that
# user, which configures the user's Qt License Service (~/.local/share/Qt/qtlicd) and writes ~/.squish-license.
# The workstation needs internet access (Cloud NAT) to reach the Qt Account license service.
# Run by squish-license.service after permit-traffic.service: during /etc/workstation-startup.d the boot firewall
# still drops all non-loopback input, so neither Secret Manager nor the Qt license service can be reached from there.

set -euo pipefail

# shellcheck disable=SC1091
source "/google/scripts/common.sh"

_HOME_DIR="/home/${WORKSTATION_USER}"
_QT_DIR="/opt/qt"
_SQUISHCONFIG="${_QT_DIR}/squish/bin/squishconfig"
_SQUISH_GCP_QT_ACCOUNT_SECRET_NAME=".squish-gcp-qt-account-secret"
_QTLICD_DIR="${_HOME_DIR}/.local/share/Qt/qtlicd"
_ATTEMPTS=10
_METADATA_URL="http://metadata.google.internal/computeMetadata/v1/project/project-id"

# systemd does not inherit GOOGLE_CLOUD_PROJECT (start_systemd.sh propagates only ENABLE_*, DEFAULT_*, GCP_REGION),
# so fall back to the metadata server.
squish_project_id() {
  if [[ -n "${GOOGLE_CLOUD_PROJECT:-}" ]]; then
    printf '%s' "${GOOGLE_CLOUD_PROJECT}"
    return 0
  fi
  curl -fsS --retry 5 --retry-connrefused --connect-timeout 5 --max-time 30 \
    -H 'Metadata-Flavor: Google' "${_METADATA_URL}"
}

# Copies stdin to stdout with every occurrence of each literal string given as an argument replaced by "***".
mask_secret() {
  local line secret
  while IFS= read -r line || [[ -n "${line}" ]]; do
    for secret in "$@"; do
      [[ -n "${secret}" ]] && line="${line//"${secret}"/***}"
    done
    printf '%s\n' "${line}"
  done
}

squish_fetch_qt_account() {
  local secret project account attempt
  secret="$(cat "${_QT_DIR}/${_SQUISH_GCP_QT_ACCOUNT_SECRET_NAME}")"
  project="$(squish_project_id)"
  if [[ -z "${project}" ]]; then
    log "ERROR: cannot determine the GCP project."
    return 1
  fi

  account=""
  for attempt in $(seq 1 "${_ATTEMPTS}"); do
    if account="$(gcloud secrets versions access latest --secret="${secret}" --project="${project}" --quiet)"; then
      break
    fi
    log "Reading Secret Manager secret ${secret} failed (attempt ${attempt}/${_ATTEMPTS}); retrying in 10s..." >&2
    account=""
    sleep 10
  done
  if ! jq -e '(.email | type == "string" and length > 0) and (.password | type == "string" and length > 0)' \
      <<< "${account}" > /dev/null 2>&1; then
    log "ERROR: Secret Manager secret ${secret} (project ${project}) is missing or not JSON {\"email\": \"...\", \"password\": \"...\"}." >&2
    return 1
  fi
  printf '%s' "${account}"
}

# Runs squishconfig as the workstation user. The credentials reach it on stdin and from there only its environment
# (QT_ACCOUNT_LOGIN_*, read by qtlicensetool --login), never a command line (visible in the process list).
squish_login() {
  local email="$1" password="$2"
  printf '%s\n%s\n' "${email}" "${password}" | runuser -u "${WORKSTATION_USER}" -- \
    env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="${_HOME_DIR}" USER="${WORKSTATION_USER}" \
      LOGNAME="${WORKSTATION_USER}" LANG=C.UTF-8 SQUISHCONFIG="${_SQUISHCONFIG}" \
    bash -c 'IFS= read -r QT_ACCOUNT_LOGIN_EMAIL && IFS= read -r QT_ACCOUNT_LOGIN_PASSWORD &&
             export QT_ACCOUNT_LOGIN_EMAIL QT_ACCOUNT_LOGIN_PASSWORD &&
             cd "${HOME}" &&
             exec "${SQUISHCONFIG}" --license-qt-account --login --disable-telemetry < /dev/null'
}

# The Qt License Service daemon (qtlicd) keeps its lock and port files in the user's home, which is a persistent
# disk. After a workstation restart they are left over from the previous session, and qtlicensetool then fails
# ("Failed to initialize the client socket ...") instead of starting a new daemon, so squishconfig fails with
# "Failed to configure QLS service". Remove them while no qtlicd of the user is running.
squish_clear_stale_qtlicd_state() {
  if pgrep -u "${WORKSTATION_USER}" -x qtlicd > /dev/null; then
    return 0
  fi
  if [[ -e "${_QTLICD_DIR}/qtlicd.lock" || -e "${_QTLICD_DIR}/qtlicd.port" ]]; then
    log "Removing stale Qt License Service state from the previous session."
    rm -f "${_QTLICD_DIR}/qtlicd.lock" "${_QTLICD_DIR}/qtlicd.port"
  fi
}

squish_configure_license() {
  local account email password attempt
  account="$(squish_fetch_qt_account)"
  email="$(jq -r .email <<< "${account}")"
  password="$(jq -r .password <<< "${account}")"
  account=""

  for attempt in $(seq 1 "${_ATTEMPTS}"); do
    squish_clear_stale_qtlicd_state
    # squishconfig's output may contain the account e-mail address; mask both values before it reaches the journal.
    if squish_login "${email}" "${password}" 2>&1 | mask_secret "${password}" "${email}"; then
      log "Squish configured for Qt Account licensing for ${WORKSTATION_USER}."
      return 0
    fi
    log "Qt Account login failed (attempt ${attempt}/${_ATTEMPTS}); retrying in 10s..."
    sleep 10
  done
  log "ERROR: could not log ${WORKSTATION_USER} in to Squish with the Qt Account. Check internet access (Cloud NAT)."
  return 1
}

main() {
  squish_configure_license
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
