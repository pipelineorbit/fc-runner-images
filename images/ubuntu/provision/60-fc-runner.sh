#!/usr/bin/env bash
# The image's entry point: fc-runner.service reads the microVM's metadata at
# boot and runs one job (or the smoke test). The image never contains a
# registration token. See "Boot contract" in README.md.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

log "installing fc-runner.service and the smoke test"
install -d -m 0755 /usr/local/libexec/fc-image
install -m 0755 "$FILES/fc-runner" /usr/local/libexec/fc-image/fc-runner
install -m 0755 "$IMAGE_DIR/tests/smoke.sh" /usr/local/libexec/fc-image/smoke
install -m 0644 "$FILES/fc-runner.service" /etc/systemd/system/fc-runner.service
systemctl enable fc-runner.service

log "done"
