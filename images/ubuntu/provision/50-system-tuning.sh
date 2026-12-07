#!/usr/bin/env bash
# System settings for microVMs that run one job each: environment variables,
# /tmp, and no background services that compete with jobs.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

# set_env <name> <value>: sets a variable in /etc/environment, which
# fc-runner.service passes to the runner and its jobs.
set_env() {
  if grep -q "^$1=" /etc/environment 2>/dev/null; then
    sed -i "s|^$1=.*|$1=$2|" /etc/environment
  else
    echo "$1=$2" >>/etc/environment
  fi
}

log "setting ImageOS, ImageVersion and the tool cache in /etc/environment"
set_env ImageOS "$IMAGE_OS"
set_env ImageVersion "$IMAGE_VERSION"
set_env RUNNER_TOOL_CACHE /opt/hostedtoolcache
set_env AGENT_TOOLSDIRECTORY /opt/hostedtoolcache

# Ubuntu 26.04 mounts /tmp as tmpfs, in guest RAM. GitHub-hosted runners keep
# it on disk, and so does this image.
log "/tmp: on disk"
systemctl mask tmp.mount

# No tool in the image needs snaps. The Docker base image has none, but keep a
# package from pulling snapd in.
log "keeping snapd out"
apt_purge snapd lxd-installer
cat >/etc/apt/preferences.d/no-snapd.pref <<EOF
# snapd is not part of this image; don't let a package pull it in.
Package: snapd
Pin: release a=*
Pin-Priority: -10
EOF

# A microVM lives for one job: timers for long-running machines only compete
# with it.
log "turning off motd-news and maintenance timers"
systemctl mask motd-news.timer motd-news.service \
  e2scrub_all.timer e2scrub_reap.service fstrim.timer man-db.timer dpkg-db-backup.timer
if [[ -f /etc/default/motd-news ]]; then
  sed -i 's/^ENABLED=.*/ENABLED=0/' /etc/default/motd-news
fi

# Warnings and errors go to the console as well, so the host's console log
# shows why a guest failed.
log "journald: forward warnings to the console"
install -d -m 0755 /etc/systemd/journald.conf.d
cat >/etc/systemd/journald.conf.d/90-fc-image.conf <<EOF
# From images/ubuntu/provision/50-system-tuning.sh
[Journal]
ForwardToConsole=yes
MaxLevelConsole=warning
EOF

log "done"
