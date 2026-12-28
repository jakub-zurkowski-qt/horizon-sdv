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

# Runs as root from /etc/workstation-startup.d, before systemd starts and while the boot firewall
# (traffic_control.sh block) still drops all non-loopback input: only offline steps belong here. The Qt Account
# login is done later by squish-license.service (/usr/local/sbin/fetch-squish-license.sh).

_HOME_DIR="/home/${WORKSTATION_USER}"
_SQUISH_DIR="/opt/qt/squish"

# /home is a persistent disk: the link survives restarts, so (re)create it idempotently.
squish_make_symlink() {
    ln -sfn "${_SQUISH_DIR}" "${_HOME_DIR}/squish"
    chown -h "${WORKSTATION_USER}:" "${_HOME_DIR}/squish"
}

# Squish keeps its installation-wide configuration in /opt/qt/squish/etc (paths.ini, ...), which squishconfig (run as
# the workstation user by squish-license.service, and by users reconfiguring Squish, e.g. --python) and the Squish
# tools write in place. The image is installed by root, so hand the directory and its contents to the workstation user
# (who has sudo anyway). /opt is part of the image, not the persistent disk: redo it on every start.
squish_own_etc() {
    if [[ -d "${_SQUISH_DIR}/etc" ]]; then
        chown -R "${WORKSTATION_USER}:" "${_SQUISH_DIR}/etc"
    fi
}

main() {
  echo "Setting Squish..."
  squish_make_symlink
  squish_own_etc
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
