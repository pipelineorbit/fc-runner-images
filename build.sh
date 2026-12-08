#!/usr/bin/env bash
# Builds, tests and publishes the guest images.
#
#   ./build.sh firecracker                         firecracker FIRECRACKER_VERSION, into output/firecracker
#   ./build.sh kernel                              guest kernel, into output/kernel
#   ./build.sh rootfs <ubuntu-version>             root file system, into output/ubuntu-<version>
#   ./build.sh package <ubuntu-version>            add the kernel, write image.json, compress
#   ./build.sh image <ubuntu-version>              rootfs and package (and kernel, if output/kernel has none)
#   ./build.sh smoke <ubuntu-version> [run.sh options...]
#                                                  boot it with run.sh and run its smoke test
#                                                  (x86_64 Linux with KVM; uses sudo)
#   ./build.sh push <ubuntu-version> <repository> <tag>...
#                                                  push it as an OCI artifact, e.g.
#                                                  ./build.sh push 24.04 ghcr.io/pipelineorbit/fc-runner-images/ubuntu-24.04 latest
#
# output/ubuntu-<version> is then usable as `run.sh --image output/ubuntu-<version>`
# or fc-scaleset's `--image output/ubuntu-<version>`. OUTPUT sets another
# directory than output/ (a disk with ~20 GB free). Needs Docker with BuildKit,
# jq and zstd; push needs oras; smoke needs what run.sh needs. IMAGE_VERSION
# (default: today's date + ".0") and IMAGE_COMMIT (default: git HEAD) go into
# the image.
set -Eeuo pipefail
# Not in macOS's bash 3.2.
shopt -s inherit_errexit 2>/dev/null || true

cd "$(dirname "$0")"
repo=$PWD
mkdir -p "${OUTPUT:=$repo/output}"
OUTPUT=$(cd "$OUTPUT" && pwd)

# Part of the boot contract (README.md): fc-scaleset looks for these.
ARTIFACT_TYPE=application/vnd.pipelineorbit.firecracker.image.v1
KERNEL_MEDIA_TYPE=application/vnd.pipelineorbit.firecracker.kernel.v1+zstd
ROOTFS_MEDIA_TYPE=application/vnd.pipelineorbit.firecracker.rootfs.ext4.v1+zstd
UNCOMPRESSED_SIZE_ANNOTATION=vnd.pipelineorbit.firecracker.uncompressed-size
INFO_MEDIA_TYPE=application/vnd.pipelineorbit.firecracker.image-info.v1+json

# The guest is x86_64; the arm64 parts of the scripts are not used yet.
ARCH=x86_64
# Ubuntu image the kernel and ext4 helper containers run in.
HELPER_IMAGE=ubuntu:24.04
SUPPORTED_UBUNTU=(24.04 26.04)

# shellcheck source=versions.env
source "$repo/versions.env"

export IMAGE_VERSION=${IMAGE_VERSION:-$(date -u +%Y%m%d).0}
export IMAGE_COMMIT=${IMAGE_COMMIT:-$(git rev-parse HEAD 2>/dev/null || echo unknown)}

log() { echo "==> $*"; }

# Helper containers run on the Docker host's own architecture: the kernel
# cross-compiles when that isn't x86_64, which is much faster than emulation.
helper() {
  docker run --rm --platform "linux/$(docker version --format '{{.Server.Arch}}')" "$@"
}
die() {
  echo "build.sh: $*" >&2
  exit 1
}

usage() {
  sed -n '2,/^set -E/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

ubuntu_dir() {
  local version=$1
  [[ " ${SUPPORTED_UBUNTU[*]} " == *" $version "* ]] ||
    die "Ubuntu $version is not supported (${SUPPORTED_UBUNTU[*]})"
  echo "$OUTPUT/ubuntu-$version"
}

fetch_firecracker() {
  local out=$OUTPUT/firecracker tag=v$FIRECRACKER_VERSION tmp sum
  if [[ -x $out/firecracker ]] && "$out/firecracker" --version | grep -qF "Firecracker $tag"; then
    return
  fi
  [[ ${FIRECRACKER_SHA256:-} =~ ^[0-9a-f]{64}$ ]] ||
    die "FIRECRACKER_SHA256 in versions.env must be the release tarball's SHA-256, in lowercase hex"
  log "downloading firecracker $FIRECRACKER_VERSION into $out"
  local tarball=firecracker-$tag-x86_64.tgz
  local release=https://github.com/firecracker-microvm/firecracker/releases/download/$tag
  tmp=$(mktemp -d)
  curl -fsSL --retry 5 -o "$tmp/$tarball" "$release/$tarball"
  # Checked against the hash pinned in versions.env, so a release file replaced
  # after the pin was reviewed doesn't get run.
  sum=$(sha256sum "$tmp/$tarball" | cut -d ' ' -f 1)
  if [[ $sum != "$FIRECRACKER_SHA256" ]]; then
    rm -rf "$tmp"
    die "$tarball has SHA-256 $sum, but versions.env pins $FIRECRACKER_SHA256 (after a version bump, set FIRECRACKER_SHA256 to the new release's hash)"
  fi
  tar -xzf "$tmp/$tarball" -C "$tmp"
  mkdir -p "$out"
  install -m 0755 "$tmp/release-$tag-x86_64/firecracker-$tag-x86_64" "$out/firecracker"
  rm -rf "$tmp"
}

build_kernel() {
  local out=$OUTPUT/kernel
  mkdir -p "$out"
  log "building the guest kernel into $out"
  # shellcheck disable=SC2016 # expanded in the container
  helper -v "$repo:/src:ro" -v "$out:/out" "$HELPER_IMAGE" \
    bash -c '/src/images/kernel/build.sh /out && chown -R "$0" /out' "$(id -u):$(id -g)"
}

build_rootfs() {
  local version=$1 dir
  dir=$(ubuntu_dir "$version")
  mkdir -p "$dir"
  log "building the Ubuntu $version root file system, image version $IMAGE_VERSION"
  # GITHUB_TOKEN, if set, authenticates the build's GitHub API calls.
  local secret=()
  [[ -z ${GITHUB_TOKEN:-} ]] || secret=(--secret "id=github_token,env=GITHUB_TOKEN")
  DOCKER_BUILDKIT=1 docker build \
    ${secret[@]+"${secret[@]}"} \
    --platform linux/amd64 \
    --build-arg "UBUNTU_VERSION=$version" \
    --build-arg "IMAGE_VERSION=$IMAGE_VERSION" \
    --build-arg "IMAGE_COMMIT=$IMAGE_COMMIT" \
    --build-arg "ARCH=$ARCH" \
    --output "type=tar,dest=$dir/rootfs.tar" \
    images/ubuntu

  log "making rootfs.ext4"
  # shellcheck disable=SC2016 # expanded in the container
  helper -v "$repo/images/ubuntu:/src:ro" -v "$dir:/out" "$HELPER_IMAGE" \
    bash -c 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq e2fsprogs >/dev/null &&
      /src/finalize.sh /out/rootfs.tar /out && chown "$0" /out/rootfs.ext4 /out/manifest.json' "$(id -u):$(id -g)"
  rm -f "$dir/rootfs.tar"
}

package() {
  local version=$1 dir kernel=$OUTPUT/kernel
  dir=$(ubuntu_dir "$version")
  [[ -f $dir/rootfs.ext4 && -f $dir/manifest.json ]] || die "no root file system in $dir: run ./build.sh rootfs $version"
  [[ -f $kernel/vmlinux && -f $kernel/kernel.json ]] || die "no kernel in $kernel: run ./build.sh kernel"

  log "packaging $dir"
  install -m 0644 "$kernel/vmlinux" "$dir/vmlinux"
  jq -s '.[0] + {kernel_version: .[1].kernel_version, firecracker_version: .[1].firecracker_version}' \
    "$dir/manifest.json" "$kernel/kernel.json" >"$dir/image.json"
  zstd -q -f -T0 -12 "$dir/vmlinux" -o "$dir/vmlinux.zst"
  zstd -q -f -T0 -12 "$dir/rootfs.ext4" -o "$dir/rootfs.ext4.zst"
  log "$(jq -r '"\(.image) \(.version): kernel \(.kernel_version), runner \(.tools["actions-runner"])"' "$dir/image.json")"
  ls -lh "$dir"
}

smoke() {
  local version=$1 dir sudo=env
  shift
  dir=$(ubuntu_dir "$version")
  [[ -f $dir/vmlinux ]] || die "$dir has no kernel: run ./build.sh package $version"
  fetch_firecracker
  ((EUID == 0)) || sudo=sudo
  log "booting $dir"
  "$sudo" ./run.sh --image "$dir" --smoke --firecracker "$OUTPUT/firecracker/firecracker" "$@"
}

push() {
  local version=$1 repository=$2 dir source created
  shift 2
  (($# > 0)) || die "give at least one tag"
  dir=$(ubuntu_dir "$version")
  for f in vmlinux rootfs.ext4 vmlinux.zst rootfs.ext4.zst image.json; do
    [[ -f $dir/$f ]] || die "$dir/$f is missing: run ./build.sh package $version"
  done
  source=${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-pipelineorbit/fc-runner-images}
  created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  local tags
  tags=$(
    IFS=,
    echo "$*"
  )
  # A local registry (for testing) has no TLS; fc-scaleset pulls from
  # localhost over plain HTTP too.
  local plain_http=()
  case "$repository" in
    localhost[:/]* | 127.0.0.1[:/]*) plain_http=(--plain-http) ;;
  esac
  log "pushing $dir to $repository:$tags"
  (
    cd "$dir"
    # The manifest's annotations, and each compressed layer's uncompressed
    # size in bytes, which hosts check before they pull and while they
    # decompress (the "uncompressed-size" annotation in the README).
    jq -n \
      --arg source "$source" \
      --arg revision "$IMAGE_COMMIT" \
      --arg version "$(jq -r .version image.json)" \
      --arg created "$created" \
      --arg description "Firecracker guest image for GitHub Actions runners: Ubuntu $version, kernel $(jq -r .kernel_version image.json), runner $(jq -r '.tools["actions-runner"]' image.json)" \
      --arg kernel_size "$(wc -c <vmlinux | tr -d ' ')" \
      --arg rootfs_size "$(wc -c <rootfs.ext4 | tr -d ' ')" \
      --arg size_key "$UNCOMPRESSED_SIZE_ANNOTATION" \
      '{
        "$manifest": {
          "org.opencontainers.image.source": $source,
          "org.opencontainers.image.revision": $revision,
          "org.opencontainers.image.version": $version,
          "org.opencontainers.image.created": $created,
          "org.opencontainers.image.description": $description
        },
        "vmlinux.zst": {($size_key): $kernel_size},
        "rootfs.ext4.zst": {($size_key): $rootfs_size}
      }' >annotations.json
    oras push ${plain_http[@]+"${plain_http[@]}"} "$repository:$tags" \
      --artifact-type "$ARTIFACT_TYPE" \
      --annotation-file annotations.json \
      --format json \
      "vmlinux.zst:$KERNEL_MEDIA_TYPE" \
      "rootfs.ext4.zst:$ROOTFS_MEDIA_TYPE" \
      "image.json:$INFO_MEDIA_TYPE" >push.json
  )
  log "pushed $(jq -r .reference "$dir/push.json")"
}

command=${1:-}
(($# > 0)) && shift
case "$command" in
  firecracker) fetch_firecracker ;;
  kernel) build_kernel ;;
  rootfs) build_rootfs "${1:?usage: $0 rootfs <ubuntu-version>}" ;;
  package) package "${1:?usage: $0 package <ubuntu-version>}" ;;
  image)
    version=${1:?usage: $0 image <ubuntu-version>}
    [[ -f $OUTPUT/kernel/vmlinux ]] || build_kernel
    build_rootfs "$version"
    package "$version"
    ;;
  smoke) smoke "${1:?usage: $0 smoke <ubuntu-version> [flags...]}" "${@:2}" ;;
  push) push "${1:?usage: $0 push <ubuntu-version> <repository> <tag>...}" "${2:?usage: $0 push <ubuntu-version> <repository> <tag>...}" "${@:3}" ;;
  -h | --help | help) usage ;;
  *) usage 1 >&2 ;;
esac
