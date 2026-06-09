#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_UNIT_DIR="${HOME}/.config/systemd/user"
UNIT_NAME="camera-time-sync.service"

mkdir -p "$USER_UNIT_DIR"
cp "${SCRIPT_DIR}/${UNIT_NAME}" "${USER_UNIT_DIR}/${UNIT_NAME}"

systemctl --user daemon-reload
systemctl --user enable --now "$UNIT_NAME"
systemctl --user --no-pager status "$UNIT_NAME"
