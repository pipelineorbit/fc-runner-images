#!/usr/bin/env bash
# Boots a guest image in a Firecracker microVM, without fc-scaleset or any
# other host software: one job from a just-in-time (JIT) runner config, the
# image's smoke test, or any metadata you give it. The microVM ends when the
# guest is done, and everything this script set up is removed.
#
#   sudo ./run.sh --image <dir> --smoke [options]
#   sudo ./run.sh --image <dir> --jitconfig-file <file|-> [options]
#   sudo ./run.sh --image <dir> --metadata <file.json> [options]
#
#   --image <dir>           a directory with vmlinux and rootfs.ext4: ./build.sh
#                           package writes one, or pull a published image (README.md)
#   --smoke                 run the image's smoke test; exit 0 only if it passes
#   --jitconfig-file <f>    run one job with this encoded JIT config (- for stdin);
#                           exits with the runner's status
#   --metadata <f>          the microVM's metadata (MMDS) as JSON, for anything else
#   --vcpus <n>             vCPUs: 1 or an even number up to 32 (default 2)
#   --memory-mib <n>        memory (default 4096)
#   --disk-gib <n>          root disk, sparse (default 20)
#   --dns <a[,b]>           one or two DNS servers for the guest (default 1.1.1.1,8.8.8.8)
#   --hostname <name>       the guest's hostname (default fc-<random>)
#   --tap <name>            tap device to create (default fcrun0)
#   --subnet <a.b.c.d/30>   host and guest addresses (default 172.30.255.0/30)
#   --boot-args <args>      extra kernel arguments
#   --timeout <duration>    stop the microVM after this long, in timeout(1)'s
#                           syntax (default: none; 15m with --smoke)
#   --work-dir <dir>        where the copy of the root file system goes (default /var/tmp)
#   --firecracker <path>    the firecracker binary (default: $FIRECRACKER, firecracker
#                           in PATH, then output/firecracker/firecracker from
#                           ./build.sh firecracker)
#
# Needs an x86_64 Linux host with /dev/kvm, root, and iproute2, nftables, jq and
# e2fsprogs. The guest reaches the internet through NAT out of the default
# route's interface; it can't reach the host, private or link-local ranges, or
# port 25, or send from any address but its own. The console streams to
# standard output.
#
# This runs Firecracker directly, without jailer. It's for building and testing
# images and for trying them out; fc-scaleset is what runs them in production.
set -Eeuo pipefail
shopt -s inherit_errexit

here=$(cd "$(dirname "$0")" && pwd)

log() { echo "run.sh: $*" >&2; }
die() {
  log "$*"
  exit 1
}
usage() {
  sed -n '2,/^set -E/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

image="" mode="" input="" vcpus=2 memory_mib=4096 disk_gib=20 dns=1.1.1.1,8.8.8.8
hostname="" tap=fcrun0 subnet=172.30.255.0/30 boot_args="" timeout="" work_parent=/var/tmp
firecracker=${FIRECRACKER:-}
set_mode() {
  [[ -z $mode ]] || die "give only one of --smoke, --jitconfig-file and --metadata"
  mode=$1
}
while (($# > 0)); do
  case "$1" in
    --image) image=${2:?--image needs a directory} && shift ;;
    --smoke) set_mode smoke ;;
    --jitconfig-file) set_mode jitconfig && input=${2:?--jitconfig-file needs a file} && shift ;;
    --metadata) set_mode metadata && input=${2:?--metadata needs a file} && shift ;;
    --vcpus) vcpus=${2:?} && shift ;;
    --memory-mib) memory_mib=${2:?} && shift ;;
    --disk-gib) disk_gib=${2:?} && shift ;;
    --dns) dns=${2:?} && shift ;;
    --hostname) hostname=${2:?} && shift ;;
    --tap) tap=${2:?} && shift ;;
    --subnet) subnet=${2:?} && shift ;;
    --boot-args) boot_args=${2?} && shift ;;
    --timeout) timeout=${2:?} && shift ;;
    --work-dir) work_parent=${2:?} && shift ;;
    --firecracker) firecracker=${2:?} && shift ;;
    -h | --help) usage ;;
    *)
      log "unknown option $1"
      usage 2 >&2
      ;;
  esac
  shift
done

[[ -n $image ]] || die "--image is required (see --help)"
[[ -n $mode ]] || die "give one of --smoke, --jitconfig-file and --metadata (see --help)"
[[ -f $image/vmlinux && -f $image/rootfs.ext4 ]] || die "$image needs vmlinux and rootfs.ext4"
for value in "$vcpus" "$memory_mib" "$disk_gib"; do
  [[ $value =~ ^[1-9][0-9]*$ ]] || die "--vcpus, --memory-mib and --disk-gib take positive whole numbers, not '$value'"
done
((vcpus == 1 || (vcpus % 2 == 0 && vcpus <= 32))) || die "--vcpus must be 1 or an even number up to 32, not $vcpus"
((memory_mib >= 128)) || die "--memory-mib must be at least 128"
[[ $tap =~ ^[a-z0-9-]{1,15}$ ]] || die "--tap must be 1 to 15 characters of a-z, 0-9 and -"
[[ -z $hostname || $hostname =~ ^[A-Za-z0-9-]{1,63}$ ]] || die "--hostname may only contain A-Z, a-z, 0-9 and -"
[[ $mode != smoke || -n $timeout ]] || timeout=15m

# The /30: network, host end of the tap, guest.
[[ $subnet =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)/30$ ]] || die "--subnet must be an IPv4 /30, like 172.30.255.0/30"
net=0
for octet in "${BASH_REMATCH[@]:1:4}"; do
  ((10#$octet <= 255)) || die "--subnet $subnet is not a valid address"
  net=$((net * 256 + 10#$octet))
done
net=$((net & ~3))
ipv4() { echo "$(($1 >> 24 & 255)).$(($1 >> 16 & 255)).$(($1 >> 8 & 255)).$(($1 & 255))"; }
host_ip=$(ipv4 $((net + 1)))
guest_ip=$(ipv4 $((net + 2)))
guest_mac=$(printf '06:00:%02x:%02x:%02x:%02x' $((net >> 24 & 255)) $((net >> 16 & 255)) $((net >> 8 & 255)) $(((net & 255) + 2)))

IFS=, read -r -a dns_servers <<<"$dns"
((${#dns_servers[@]} >= 1 && ${#dns_servers[@]} <= 2)) || die "--dns takes one or two addresses"

((EUID == 0)) || die "run as root (it creates a tap device and firewall rules)"
[[ $(uname -m) == x86_64 ]] || die "the guest images are x86_64, and this is $(uname -m)"
[[ -c /dev/kvm ]] || die "/dev/kvm is missing: this needs a Linux host with KVM"
for tool in ip nft jq cp truncate e2fsck resize2fs; do
  command -v "$tool" >/dev/null || die "$tool is missing (packages: iproute2, nftables, jq, coreutils, e2fsprogs)"
done
if [[ -z $firecracker ]]; then
  firecracker=$(command -v firecracker || true)
  [[ -n $firecracker || ! -x $here/output/firecracker/firecracker ]] || firecracker=$here/output/firecracker/firecracker
fi
[[ -n $firecracker && -x $firecracker ]] ||
  die "no firecracker binary: run ./build.sh firecracker, or pass --firecracker"

uplink=$(ip -4 route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
[[ -n $uplink ]] || die "no default IPv4 route, so the guest would have no internet"
if ip link show "$tap" >/dev/null 2>&1; then
  die "$tap already exists: is another microVM using it? Pass another --tap and --subnet"
fi

# Everything below is undone on exit.
mkdir -p "$work_parent"
work=$(mktemp -d "$work_parent/fc-run.XXXXXX")
nft_table=fc_run_${tap//-/_}
forward_was=$(sysctl -n net.ipv4.ip_forward)
docker_rules=()
fc_pid=""
tail_pid=""
cleanup() {
  local status=$?
  trap - EXIT INT TERM
  [[ -z $fc_pid ]] || kill "$fc_pid" 2>/dev/null || true
  [[ -z $fc_pid ]] || wait "$fc_pid" 2>/dev/null || true
  [[ -z $tail_pid ]] || kill "$tail_pid" 2>/dev/null || true
  ip link del "$tap" 2>/dev/null || true
  nft delete table inet "$nft_table" 2>/dev/null || true
  local rule
  for rule in ${docker_rules[@]+"${docker_rules[@]}"}; do
    # shellcheck disable=SC2086 # the rules are word lists
    iptables -D DOCKER-USER $rule 2>/dev/null || true
  done
  [[ $forward_was == 1 ]] || sysctl -q -w net.ipv4.ip_forward="$forward_was" || true
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "$mode" in
  smoke) echo '{"smoke": true}' >"$work/metadata.json" ;;
  jitconfig)
    jitconfig=$(if [[ $input == - ]]; then cat; else cat -- "$input"; fi | tr -d '[:space:]')
    [[ -n $jitconfig ]] || die "the JIT config in $input is empty"
    jq -n --arg jitconfig "$jitconfig" '{runner: {jitconfig: $jitconfig}}' >"$work/metadata.json"
    unset jitconfig
    ;;
  metadata)
    jq -e 'type == "object"' "$input" >/dev/null || die "$input is not a JSON object"
    cp -- "$input" "$work/metadata.json"
    ;;
esac
chmod 0600 "$work/metadata.json"

hostname=${hostname:-fc-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')}
log "preparing a ${disk_gib} GiB root file system in $work"
cp --reflink=auto --sparse=always "$image/rootfs.ext4" "$work/rootfs.ext4"
truncate -s "${disk_gib}G" "$work/rootfs.ext4"
# e2fsck exits with 1 when it corrected something, which is fine here.
fsck_status=0
output=$(e2fsck -f -p "$work/rootfs.ext4" 2>&1) || fsck_status=$?
((fsck_status <= 1)) || die "e2fsck failed on the root file system: $output"
output=$(resize2fs "$work/rootfs.ext4" 2>&1) || die "resize2fs failed: $output"

log "creating $tap ($host_ip, guest $guest_ip) with NAT out of $uplink"
ip tuntap add dev "$tap" mode tap
ip addr add "$host_ip/30" dev "$tap"
ip link set dev "$tap" up
sysctl -q -w net.ipv4.ip_forward=1
# The same isolation as fc-scaleset's host/network-up, for this tap only.
nft -f - <<EOF
table inet $nft_table {
  set blocked {
    type ipv4_addr
    flags interval
    elements = {
      0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
      172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15,
      224.0.0.0/4, 240.0.0.0/4
    }
  }
  chain input {
    type filter hook input priority filter - 1; policy accept;
    iifname "$tap" drop
  }
  chain forward {
    type filter hook forward priority filter - 1; policy accept;
    iifname "$tap" meta nfproto ipv6 drop
    iifname "$tap" ip saddr != $guest_ip drop
    iifname "$tap" oifname != "$uplink" drop
    iifname "$tap" ip daddr @blocked drop
    iifname "$tap" tcp dport 25 drop
    iifname "$tap" accept
    oifname "$tap" ct state established,related accept
    oifname "$tap" drop
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    oifname "$uplink" ip saddr $guest_ip masquerade
  }
}
EOF
# Docker sets the iptables FORWARD policy to drop; DOCKER-USER is where it
# allows exceptions.
if command -v iptables >/dev/null && iptables -n -L DOCKER-USER >/dev/null 2>&1; then
  for rule in "-i $tap -o $uplink -j ACCEPT" "-o $tap -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"; do
    # shellcheck disable=SC2086 # the rules are word lists
    iptables -I DOCKER-USER $rule
    docker_rules+=("$rule")
  done
fi

# The kernel configures eth0 from ip= before init starts, and lists the DNS
# servers in /proc/net/pnp, which the image links /etc/resolv.conf to. With
# reboot=k, the guest's reboot at the end makes Firecracker exit.
kernel_args="console=ttyS0 reboot=k panic=1 pci=off ip=$guest_ip::$host_ip:255.255.255.252:$hostname:eth0:off:$(
  IFS=:
  echo "${dns_servers[*]}"
)"
[[ -z ${boot_args// /} ]] || kernel_args+=" $boot_args"
jq -n \
  --arg kernel_path "$(cd "$image" && pwd)/vmlinux" \
  --arg rootfs "$work/rootfs.ext4" \
  --arg args "$kernel_args" \
  --arg tap "$tap" \
  --arg mac "$guest_mac" \
  --argjson vcpus "$vcpus" \
  --argjson memory "$memory_mib" \
  '{
    "boot-source": {kernel_image_path: $kernel_path, boot_args: $args},
    drives: [{drive_id: "rootfs", path_on_host: $rootfs, is_root_device: true, is_read_only: false}],
    "network-interfaces": [{iface_id: "eth0", host_dev_name: $tap, guest_mac: $mac}],
    "machine-config": {vcpu_count: $vcpus, mem_size_mib: $memory},
    "mmds-config": {version: "V2", network_interfaces: ["eth0"]},
    entropy: {}
  }' >"$work/config.json"

log "booting $hostname: $vcpus vCPUs, $memory_mib MiB, $("$firecracker" --version | head -n 1)"
timeout_cmd=()
[[ -z $timeout ]] || timeout_cmd=(timeout --kill-after 10s "$timeout")
# The console is the guest's serial port, on Firecracker's standard output.
# Standard input is closed so a terminal isn't put in raw mode.
${timeout_cmd[@]+"${timeout_cmd[@]}"} "$firecracker" --no-api \
  --config-file "$work/config.json" --metadata "$work/metadata.json" \
  </dev/null >"$work/console.log" 2>&1 &
fc_pid=$!
tail -n +1 -F --pid "$fc_pid" "$work/console.log" 2>/dev/null &
tail_pid=$!
fc_status=0
wait "$fc_pid" || fc_status=$?
fc_pid=""
wait "$tail_pid" || true
tail_pid=""

# fc-runner's result lines; serial output ends lines with \r\n.
result() { tr -d '\r' <"$work/console.log" | grep -a -m 1 -E "^fc-runner: $1\$" || true; }
if ((fc_status == 124 || fc_status == 137)) && [[ -n $timeout ]]; then
  die "the microVM was still running after $timeout"
fi
case "$mode" in
  smoke)
    [[ -n $(result 'smoke test PASS') ]] || die "the smoke test failed or didn't finish (firecracker exited with $fc_status)"
    log "smoke test passed"
    ;;
  jitconfig)
    line=$(result 'the runner exited with status [0-9]+')
    [[ -n $line ]] || die "the runner didn't run (firecracker exited with $fc_status); see the console output above"
    status=${line##* }
    log "the runner exited with status $status"
    exit "$status"
    ;;
  metadata)
    log "firecracker exited with status $fc_status"
    exit "$fc_status"
    ;;
esac
