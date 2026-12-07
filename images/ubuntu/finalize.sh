#!/usr/bin/env bash
# Turns the exported Docker build into the guest's ext4 root file system.
#
#   images/ubuntu/finalize.sh <rootfs.tar> <output dir>
#
# Writes rootfs.ext4 and manifest.json to the output directory. Runs as root
# (to keep file ownership) on Ubuntu with e2fsprogs, normally in the container
# that `build.sh rootfs` starts.
set -Eeuo pipefail
shopt -s inherit_errexit

tarball=${1:?usage: $0 <rootfs.tar> <output dir>}
out=${2:?usage: $0 <rootfs.tar> <output dir>}
log() { echo "[finalize $(date -u +%H:%M:%S)] $*"; }

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
log "unpacking $tarball"
tar -xpf "$tarball" -C "$root" --numeric-owner --xattrs --xattrs-include='*'

# Docker provides these during a build; the exported copies are placeholders.
log "writing /etc/hosts, /etc/resolv.conf and /etc/hostname"
cat >"$root/etc/hosts" <<EOF
127.0.0.1 localhost
::1 localhost ip6-localhost ip6-loopback
EOF
# The kernel lists the DNS servers from its ip= argument in /proc/net/pnp, in
# resolv.conf format, so the host decides them per microVM.
ln -sfn /proc/net/pnp "$root/etc/resolv.conf"
# Without /etc/hostname, the hostname from the kernel's ip= argument stays.
rm -f "$root/etc/hostname" "$root/.dockerenv"

install -m 0644 "$root/etc/fc-image/manifest.json" "$out/manifest.json"

# Big enough for the files plus some room, and for enough inodes at ext4's
# default of one per 16 KiB. The host grows it to each microVM's disk size.
used_mib=$(du -s --block-size=1M "$root" | cut -f1)
files=$(find "$root" -xdev | wc -l)
size_mib=$((used_mib + used_mib / 5 + 256))
inode_mib=$((files * 3 * 16 / 2048))
((size_mib >= inode_mib)) || size_mib=$inode_mib
log "making a ${size_mib} MiB ext4 file system for ${used_mib} MiB in $files files"
rm -f "$out/rootfs.ext4"
# Features e2fsprogs older than 1.47 (Ubuntu 22.04 hosts) can't resize are off.
mkfs.ext4 -q -F -L rootfs -O ^orphan_file,^metadata_csum_seed -d "$root" "$out/rootfs.ext4" "${size_mib}M"
e2fsck -fn "$out/rootfs.ext4" >/dev/null
log "done"
