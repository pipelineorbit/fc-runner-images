#!/usr/bin/env bash
# Base system: checks the base image is the requested Ubuntu release and
# architecture, turns off automatic apt updates, installs all updates, what a
# booting guest needs (the Docker base image has no init system) and the base
# tools.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

[[ $VERSION_ID == "$UBUNTU_VERSION" ]] ||
  die "the base image is Ubuntu $VERSION_ID, but UBUNTU_VERSION is $UBUNTU_VERSION"
[[ $(dpkg --print-architecture) == "$(arch_name deb)" ]] ||
  die "the base image is $(dpkg --print-architecture), but ARCH is $ARCH"

# Jobs must never find apt locked by a background update. Security fixes come
# from rebuilding the image instead. needrestart goes too: after an apt install
# it can restart services, Docker included, in the middle of a job.
log "installing updates"
apt_get update
apt_get full-upgrade -y --no-install-recommends

log "installing systemd and what a booting guest needs"
apt_install \
  systemd systemd-sysv udev dbus kmod iproute2 iputils-ping iptables procps \
  sudo lsb-release tzdata locales less

log "turning off unattended-upgrades and the apt-daily timers, removing needrestart"
systemctl mask apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service
apt_purge unattended-upgrades needrestart

log "installing base packages"
apt_install \
  git git-lfs curl wget jq zip unzip tar zstd xz-utils rsync openssh-client \
  ca-certificates openssl gnupg build-essential pkg-config python3 python3-venv python3-pip

log "setting the locale to C.UTF-8"
echo 'LANG=C.UTF-8' >/etc/default/locale

log "done"
