#!/usr/bin/env bash
# Builds the guest kernel: Linux KERNEL_VERSION from kernel.org, configured with
# Firecracker's guest config (KERNEL_CONFIG), its ci.config and docker.config,
# all built in. Writes vmlinux, config and kernel.json to the output directory.
#
#   images/kernel/build.sh <output dir>
#
# Runs as root on Ubuntu, normally in the container that `build.sh kernel`
# starts. On a machine that isn't x86_64 it cross-compiles.
set -Eeuo pipefail
shopt -s inherit_errexit

out=$(realpath -m "${1:?usage: $0 <output dir>}")
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=../../versions.env
source "$here/../../versions.env"

log() { echo "[kernel $(date -u +%H:%M:%S)] $*"; }
die() {
  log "ERROR: $*" >&2
  exit 1
}
retry() {
  local attempt=1
  until "$@"; do
    ((attempt < 5)) || return 1
    log "attempt $attempt failed, retrying: $*"
    sleep $((attempt * 5))
    attempt=$((attempt + 1))
  done
}

make_args=(ARCH=x86_64)
packages=(build-essential bc bison flex libelf-dev libssl-dev curl ca-certificates xz-utils)
if [[ $(uname -m) != x86_64 ]]; then
  make_args+=(CROSS_COMPILE=x86_64-linux-gnu-)
  packages+=(gcc-x86-64-linux-gnu binutils-x86-64-linux-gnu)
fi
if [[ ${SKIP_APT:-} != 1 ]]; then
  log "installing build dependencies"
  export DEBIAN_FRONTEND=noninteractive
  retry apt-get update -q
  retry apt-get install -y -q --no-install-recommends "${packages[@]}"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

series=v${KERNEL_VERSION%%.*}.x
tarball=linux-$KERNEL_VERSION.tar.xz
log "downloading Linux $KERNEL_VERSION"
retry curl -fsSLO "https://cdn.kernel.org/pub/linux/kernel/$series/$tarball"
retry curl -fsSL -o sha256sums.asc "https://cdn.kernel.org/pub/linux/kernel/$series/sha256sums.asc"
want=$(awk -v f="$tarball" '$2 == f { print $1 }' sha256sums.asc)
[[ -n $want ]] || die "no checksum for $tarball in sha256sums.asc"
got=$(sha256sum "$tarball" | awk '{ print $1 }')
[[ $got == "$want" ]] || die "SHA-256 of $tarball is $got, expected $want"
tar -xf "$tarball"

configs="https://raw.githubusercontent.com/firecracker-microvm/firecracker/v$FIRECRACKER_VERSION/resources/guest_configs"
log "downloading $KERNEL_CONFIG and ci.config from Firecracker v$FIRECRACKER_VERSION"
retry curl -fsSL -o base.config "$configs/$KERNEL_CONFIG"
retry curl -fsSL -o ci.config "$configs/ci.config"

cd "linux-$KERNEL_VERSION"
# Later files override earlier ones; olddefconfig resolves the rest.
awk 1 ../base.config ../ci.config "$here/docker.config" >.config
make "${make_args[@]}" olddefconfig

# Every option we ask for must survive olddefconfig, except ci.config's
# options for other architectures.
missing=$(grep -hE '^CONFIG_' ../ci.config "$here/docker.config" |
  grep -vE '^CONFIG_(DEVMEM|STRICT_DEVMEM|SERIO_GSCPS2)=' |
  grep -vxF -f .config || true)
[[ -z $missing ]] || die "options not set after olddefconfig (missing dependencies?): ${missing//$'\n'/ }"
if grep -q '=m$' .config; then
  die "the config builds modules, but the image has none: $(grep '=m$' .config | tr '\n' ' ')"
fi

log "building vmlinux with $(nproc) jobs"
make "${make_args[@]}" -j "$(nproc)" vmlinux
release=$(cat include/config/kernel.release)

mkdir -p "$out"
install -m 0644 vmlinux "$out/vmlinux"
install -m 0644 .config "$out/config"
cat >"$out/kernel.json" <<EOF
{
  "kernel_version": "$release",
  "kernel_config": "$KERNEL_CONFIG",
  "firecracker_version": "$FIRECRACKER_VERSION",
  "config_sha256": "$(sha256sum .config | awk '{ print $1 }')"
}
EOF
log "done: Linux $release, $(du -h "$out/vmlinux" | cut -f1)"
