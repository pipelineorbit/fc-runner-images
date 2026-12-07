#!/usr/bin/env bash
# Writes /etc/fc-image/manifest.json: what the image is, how it was built, and
# the version of every tool. build.sh copies it out of the root file system
# and adds the kernel to make the artifact's image.json.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

manifest=/etc/fc-image/manifest.json
tool_versions=/usr/local/libexec/fc-image/tool-versions
install -d -m 0755 /etc/fc-image /usr/local/libexec/fc-image
install -m 0755 "$FILES/tool-versions" "$tool_versions"

log "reading tool versions"
tools=$("$tool_versions")
echo "$tools"

# pinned <tool> <version>: fails the build if a pinned tool has another version.
pinned() {
  local actual
  actual=$(awk -v tool="$1" '$1 == tool { print $2 }' <<<"$tools")
  [[ $actual == "$2" ]] || die "$1 is $actual, but versions.env pins $2"
}
pinned actions-runner "$RUNNER_VERSION"
pinned aws-cli "$AWS_CLI_VERSION"
pinned docker "$DOCKER_VERSION"
pinned containerd "$CONTAINERD_VERSION"
pinned docker-buildx "$BUILDX_VERSION"
pinned docker-compose "$COMPOSE_VERSION"
pinned gcloud "$GCLOUD_VERSION"
pinned azure-cli "$AZURE_CLI_VERSION"

log "writing $manifest"
jq -n \
  --arg image "ubuntu-$UBUNTU_VERSION" \
  --arg image_os "$IMAGE_OS" \
  --arg version "$IMAGE_VERSION" \
  --arg commit "$IMAGE_COMMIT" \
  --arg build_date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg base_image "$PRETTY_NAME" \
  --arg ubuntu_version "$UBUNTU_VERSION" \
  --arg arch "$ARCH" \
  --arg tools "$tools" \
  '{
    image: $image,
    image_os: $image_os,
    version: $version,
    commit: $commit,
    build_date: $build_date,
    base_image: $base_image,
    ubuntu_version: $ubuntu_version,
    arch: $arch,
    tools: ($tools | split("\n") | map(select(. != "") | split(" ") | { (.[0]): .[1] }) | add)
  }' >"$manifest"
chmod 0644 "$manifest"

log "done"
