#!/usr/bin/env bash
# Runs last in the Docker build. Removes caches, logs and everything that must
# differ between microVMs. build.sh replaces the files Docker manages during a
# build (/etc/hosts, /etc/hostname, /etc/resolv.conf) when it makes the ext4
# file system (images/ubuntu/finalize.sh).
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

log "cleaning apt"
apt_get autoremove -y --purge
apt-get clean
rm -rf /var/lib/apt/lists/*

log "removing the machine ID"
# An empty machine-id (not "uninitialized") gets a new ID at every boot,
# without systemd's first-boot handling, which could re-enable units this image
# turned off.
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id /var/lib/systemd/random-seed

log "clearing caches and logs written during the build"
rm -rf /root/.cache /root/.config/gcloud /root/.azure /home/runner/.cache \
  /home/runner/actions-runner/_diag /tmp/* /var/tmp/*
find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' \) -delete
find /var/log -type f -exec truncate -s 0 {} +

log "done"
