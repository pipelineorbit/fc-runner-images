#!/usr/bin/env bash
# Smoke test, run in a microVM booted from the image. fc-runner runs it as the
# runner user when the microVM's metadata is {"smoke": true}, which is what
# `run.sh --smoke` (and `fc-scaleset smoke`) do, and prints the result on the
# console.
#
# Every check runs; the script exits non-zero if any of them failed.
set -uo pipefail

manifest_file=/etc/fc-image/manifest.json
passed=0
failed=0

# check <description> <command...>: runs one check and prints ok or FAIL, with
# the command's output when it fails.
check() {
  local description=$1 output
  shift
  if output=$("$@" 2>&1); then
    echo "ok    $description"
    passed=$((passed + 1))
  else
    echo "FAIL  $description"
    [[ -z $output ]] || awk '{ print "        " $0 }' <<<"$output"
    failed=$((failed + 1))
  fi
}

# manifest <jq filter>: a value from the image manifest.
manifest() { jq -r "$1" "$manifest_file"; }

# same <what> <actual> <expected>
same() {
  [[ $2 == "$3" ]] || {
    echo "$1 is '$2', expected '$3'"
    return 1
  }
}

no_failed_units() {
  local units
  units=$(systemctl --failed --no-legend --plain)
  [[ -z $units ]] || {
    echo "$units"
    return 1
  }
}

tools_match_manifest() {
  diff <(manifest '.tools | to_entries[] | "\(.key) \(.value)"') \
    <(/usr/local/libexec/fc-image/tool-versions)
}

image_variables() {
  same ImageOS "${ImageOS:-}" "$(manifest .image_os)" &&
    same ImageVersion "${ImageVersion:-}" "$(manifest .version)"
}

tool_cache_writable() {
  same RUNNER_TOOL_CACHE "${RUNNER_TOOL_CACHE:-}" /opt/hostedtoolcache &&
    same AGENT_TOOLSDIRECTORY "${AGENT_TOOLSDIRECTORY:-}" /opt/hostedtoolcache &&
    touch /opt/hostedtoolcache/.smoke-test &&
    rm /opt/hostedtoolcache/.smoke-test
}

apt_updates_off() {
  local unit state bad=0
  for unit in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service motd-news.timer; do
    state=$(systemctl is-enabled "$unit" 2>/dev/null)
    [[ $state == masked ]] || {
      echo "$unit is ${state:-missing}, not masked"
      bad=1
    }
  done
  if dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q 'ok installed'; then
    echo "unattended-upgrades is installed"
    bad=1
  fi
  return "$bad"
}

apt_works() {
  # Fails at once, instead of waiting, if another process holds the lock. Also
  # shows that DNS and HTTPS to the Ubuntu archive work.
  sudo dpkg --configure -a && sudo apt-get update -qq
}

dns_from_kernel() {
  same /etc/resolv.conf "$(readlink /etc/resolv.conf)" /proc/net/pnp &&
    grep -q '^nameserver ' /etc/resolv.conf &&
    getent hosts github.com
}

# Any HTTP answer means DNS, routing, NAT and TLS all work, which is what this
# checks. api.github.com answers unauthenticated requests from a shared address
# (a CI runner's, say) with 403 or 429 once its rate limit is used up, so those
# count too; curl fails without a status for network and TLS errors.
github_reachable() {
  local status
  status=$(curl -sS --max-time 20 -o /dev/null -w '%{http_code}' https://api.github.com/zen) || return 1
  case $status in
    200 | 403 | 429) ;;
    *)
      echo "api.github.com answered HTTP $status"
      return 1
      ;;
  esac
}

runner_config_help() {
  cd ~/actions-runner && ./config.sh --help >/dev/null
}

tmp_on_disk() {
  local fstype
  fstype=$(findmnt -n -o FSTYPE --target /tmp)
  [[ $fstype != tmpfs ]] || {
    echo "/tmp is $fstype"
    return 1
  }
}

machine_id_valid() {
  local id
  id=$(cat /etc/machine-id)
  [[ $id =~ ^[0-9a-f]{32}$ ]] || {
    echo "machine ID '$id' is not valid"
    return 1
  }
}

hostname_from_kernel() {
  # The host names each microVM through the kernel's ip= argument
  # (<client>:<server>:<gateway>:<netmask>:<hostname>:...).
  local arg expected
  arg=$(tr ' ' '\n' </proc/cmdline | grep -m 1 '^ip=' || true)
  expected=$(cut -d : -f 5 <<<"${arg#ip=}")
  [[ -n $expected ]] || {
    echo "no hostname in the kernel's ip= argument: '$arg'"
    return 1
  }
  same hostname "$(hostname)" "$expected"
}

root_disk_grown() {
  local fs device
  fs=$(findmnt -bno SIZE /)
  device=$(lsblk -bdno SIZE /dev/vda)
  # The file system fills the disk the host prepared, less ext4's overhead.
  ((fs * 100 / device >= 90)) || {
    echo "/ is $fs bytes on a $device-byte disk"
    return 1
  }
}

runner_service_active() {
  same "fc-runner.service enabled" "$(systemctl is-enabled fc-runner.service)" enabled &&
    same "fc-runner.service state" "$(systemctl show -p ActiveState --value fc-runner.service)" active
}

echo "Image $(manifest .image) $(manifest .version) ($(manifest .arch)), commit $(manifest .commit), kernel $(uname -r)"
echo "Waiting for the boot to finish..."
# fc-runner.service runs this, so the system stays "starting" until it ends.
# shellcheck disable=SC2016 # expanded by the inner bash
timeout 120 bash -c 'until [[ $(systemctl show -p ActiveState --value multi-user.target) == active ]]; do sleep 1; done'

check "tool versions match manifest.json" tools_match_manifest
check "DNS servers from the kernel command line" dns_from_kernel
check "HTTPS to api.github.com" github_reachable
check "docker run --rm hello-world" docker run --rm hello-world
check "docker buildx version" docker buildx version
check "passwordless sudo" sudo -n true
check "apt timers, unattended-upgrades and motd-news are off" apt_updates_off
check "apt is not locked and can reach the archive" apt_works
check "/opt/hostedtoolcache is writable and set as the tool cache" tool_cache_writable
check "ImageOS and ImageVersion are set" image_variables
check "runner: ./config.sh --help" runner_config_help
check "/tmp is on disk" tmp_on_disk
check "machine ID is valid" machine_id_valid
check "hostname comes from the host" hostname_from_kernel
check "root file system fills the disk" root_disk_grown
check "fc-runner.service is enabled and running" runner_service_active
# Last, so it also covers the interfaces that `docker run` added.
check "no failed systemd units" no_failed_units

echo
echo "smoke test: $passed passed, $failed failed"
((failed == 0))
