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

set -euo pipefail

# shellcheck disable=SC1091
source "/google/scripts/common.sh"

# Define variables
CURL_OPTS="${CURL_OPTS}"
GCP_PROJECT="${GCP_PROJECT:-}"
SQUISH_DOWNLOAD_URL="${SQUISH_DOWNLOAD_URL}"
SQUISH_GCP_QT_ACCOUNT_SECRET="${SQUISH_GCP_QT_ACCOUNT_SECRET}"
SQUISH_SHA256="${SQUISH_SHA256}"

_INSTALLER_NAME="squish-installer.run"
_QT_DIR="/opt/qt"
_SQUISH_GCP_QT_ACCOUNT_SECRET_NAME=".squish-gcp-qt-account-secret"
_SQUISH_TARGET_DIR="${_QT_DIR}/squish"

umask 077
_WORK_DIR="$(mktemp -d)"
_QT_ACCOUNT_PATH="${_WORK_DIR}/qt-account.json"


# Download a file and verify its SHA-256 checksum (the Horizon Desktop base has no fetch_assets.sh helper).
# https:// URLs are fetched with curl; gs:// URLs (a private bucket, e.g. for a release that is not public yet)
# with gcloud as the build's service account, which then needs roles/storage.objectViewer on the bucket.
download_and_validate() {
  local url="$1"
  local sha256="$2"
  local output="$3"
  case "${url}" in
    gs://*)
      gcloud storage cp --quiet "${url}" "${output}"
      ;;
    https://*)
      # shellcheck disable=SC2086
      curl ${CURL_OPTS} -o "${output}" "${url}"
      ;;
    *)
      log "ERROR: unsupported installer URL scheme (expected https:// or gs://): ${url}"
      return 1
      ;;
  esac
  echo "${sha256}  ${output}" | sha256sum -c -
}


fetch_installer() {
  log "Fetching Squish installer from ${SQUISH_DOWNLOAD_URL}..."
  download_and_validate "${SQUISH_DOWNLOAD_URL}" "${SQUISH_SHA256}" "${_WORK_DIR}/${_INSTALLER_NAME}"
  chmod 700 "${_WORK_DIR}/${_INSTALLER_NAME}"
}


# The secret holds the Qt Account credentials as JSON: {"email": "...", "password": "..."}.
fetch_qt_account() {
  if [[ -z "${GCP_PROJECT}" ]]; then
    log "ERROR: GCP_PROJECT is not set; cannot read the Qt Account from Secret Manager."
    return 1
  fi
  log "Fetching Qt Account from GCP Secret Manager (project: ${GCP_PROJECT}, secret: ${SQUISH_GCP_QT_ACCOUNT_SECRET})..."
  gcloud \
    secrets \
    versions \
    access \
    latest \
    --secret="${SQUISH_GCP_QT_ACCOUNT_SECRET}" \
    --project="${GCP_PROJECT}" \
    --quiet \
    > "${_QT_ACCOUNT_PATH}"
  if ! jq -e '(.email | type == "string" and length > 0) and (.password | type == "string" and length > 0)' \
      "${_QT_ACCOUNT_PATH}" > /dev/null 2>&1; then
    log "ERROR: Secret Manager secret ${SQUISH_GCP_QT_ACCOUNT_SECRET} must be JSON {\"email\": \"...\", \"password\": \"...\"}."
    return 1
  fi
  # umask 022: /opt/qt must stay traversable (755) for the non-root workstation user; the script-wide umask is 077.
  (
    umask 022
    mkdir -p "${_QT_DIR}"
    printf "%s" \
      "${SQUISH_GCP_QT_ACCOUNT_SECRET}" \
      > "${_QT_DIR}/${_SQUISH_GCP_QT_ACCOUNT_SECRET_NAME}"
  )
}


# Copies stdin to stdout with every occurrence of each literal string given as an argument replaced by "***".
# The installer's whole output goes through this filter so that the Qt Account credentials can never reach the build
# log, whatever the installer, squishconfig or qtlicensetool decide to print.
mask_secret() {
  local line secret
  while IFS= read -r line || [[ -n "${line}" ]]; do
    for secret in "$@"; do
      [[ -n "${secret}" ]] && line="${line//"${secret}"/***}"
    done
    printf '%s\n' "${line}"
  done
}

install() {
  log "Running Squish installer (license: Qt Account)..."
  (
    umask 022
    mkdir -p "${_SQUISH_TARGET_DIR}" "${_WORK_DIR}/home"
    cd "${_WORK_DIR}"
    # The installer reads the credentials from these variables (never from the command line). The Qt License
    # Service state it creates (login, qtlicd.ini) goes to the throw-away HOME, which cleanup() removes; unset XDG_*
    # so that nothing is written outside it.
    unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME
    export HOME="${_WORK_DIR}/home"
    export QT_ACCOUNT_LOGIN_EMAIL QT_ACCOUNT_LOGIN_PASSWORD
    QT_ACCOUNT_LOGIN_EMAIL="$(jq -r .email "${_QT_ACCOUNT_PATH}")"
    QT_ACCOUNT_LOGIN_PASSWORD="$(jq -r .password "${_QT_ACCOUNT_PATH}")"
    # pipefail (set above) keeps the installer's exit status.
    "./${_INSTALLER_NAME}" \
        unattended=1 \
        targetdir="${_SQUISH_TARGET_DIR}" \
        license-qt-account=1 \
        telemetry=0 \
        2>&1 | mask_secret "${QT_ACCOUNT_LOGIN_PASSWORD}" "${QT_ACCOUNT_LOGIN_EMAIL}"
  )
}


# Runs on every exit (also on failure) so that neither the credentials nor the build-time Qt License Service state
# stay in the image layer. The installer may have started a Qt License Service daemon (qtlicd) for the build user.
cleanup() {
  log "Removing installer, Qt Account credentials and build-time license state..."
  pkill -x qtlicd 2> /dev/null || true
  rm -rf "${_WORK_DIR}" /root/.squish-license /root/.squish /root/.local/share/Qt /root/.config/Qt
}


main() {
  log "Begin Squish installation..."
  trap cleanup EXIT
  fetch_installer
  fetch_qt_account
  install
}


if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
