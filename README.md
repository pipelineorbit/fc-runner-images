# fc-runner-images

Guest images for running GitHub Actions jobs in
[Firecracker](https://firecracker-microvm.github.io/) microVMs: a kernel and an
ext4 root file system for Ubuntu 24.04 and 26.04, with the runner in a
`runner` user's home, Docker and the usual tools. The software is the same as
[pipelineorbit/runner-images](https://github.com/pipelineorbit/runner-images).

The images don't depend on any particular host software. Anything that boots
them the way the [boot contract](#boot-contract) describes can run them:

- [run.sh](run.sh), in this repository, boots one with a plain `firecracker`
  binary to run one job or the smoke test. It's for building, testing and
  trying images.
- [fc-scaleset](https://github.com/pipelineorbit/fc-scaleset) runs them as an
  autoscaling [runner scale set](https://github.com/actions/scaleset), each
  job in a fresh microVM behind jailer.

CI builds both images every week, boots each in a microVM to test it, and
publishes them to GHCR as OCI artifacts:

```text
ghcr.io/pipelineorbit/fc-runner-images/ubuntu-24.04:latest
ghcr.io/pipelineorbit/fc-runner-images/ubuntu-26.04:latest
```

## What's in an image

Firecracker boots a kernel and a root file system, not a cloud image, so each
image is two files:

- `vmlinux`: Linux from [kernel.org](https://www.kernel.org) (the longterm
  series in [versions.env](versions.env)), configured with Firecracker's own
  guest config for that series, its `ci.config` (keyboard controller, for
  Ctrl-Alt-Del), and [images/kernel/docker.config](images/kernel/docker.config),
  which adds what Docker and iptables-nft need in the guest. Everything is
  built in; there are no modules. The same kernel goes into every image.
- `rootfs.ext4`: Ubuntu 24.04 or 26.04, built from the Docker image
  `ubuntu:<version>` with [images/ubuntu/Dockerfile](images/ubuntu/Dockerfile)
  and turned into ext4.

The root file system has the same software as pipelineorbit/runner-images, with
the same pinned versions ([images/ubuntu/versions.env](images/ubuntu/versions.env))
and provision scripts adapted to a Docker build:

| Group | Contents |
|---|---|
| Base | systemd, git, git-lfs, curl, wget, jq, zip/unzip, tar, zstd, xz, rsync, openssh-client, build-essential, pkg-config, python3 (venv, pip) |
| Runner | The latest [actions/runner](https://github.com/actions/runner) in `/home/runner/actions-runner`, with its system dependencies |
| Containers | Docker Engine with the buildx and compose plugins, from Docker's apt repository |
| Cloud CLIs | GitHub CLI, AWS CLI v2, Google Cloud CLI (core only), Azure CLI |
| Language runtimes | None. Workflows use `actions/setup-*`, which install into the tool cache, `/opt/hostedtoolcache`. |

System configuration:

- a `runner` user (UID 1001, as on GitHub-hosted runners) with passwordless
  sudo, in the `docker` group
- unattended-upgrades, the apt-daily timers, motd-news and maintenance timers
  off, and needrestart removed; rebuilding the image brings security updates
- `ImageOS` (`ubuntu24` or `ubuntu26`), `ImageVersion`, `RUNNER_TOOL_CACHE` and
  `AGENT_TOOLSDIRECTORY` in `/etc/environment`
- `/tmp` on disk, like GitHub-hosted runners
- no network configuration: the kernel sets eth0's address, gateway and
  hostname from the `ip=` argument, and `/etc/resolv.conf` links to
  `/proc/net/pnp`, where the kernel lists the DNS servers from the same
  argument. One image boots in every network slot; `fc-runner` adds the
  hostname to `/etc/hosts` at boot.
- an empty `/etc/machine-id`, so every boot gets a new one
- `fc-runner.service` ([images/ubuntu/files/fc-runner](images/ubuntu/files/fc-runner)),
  which reads the microVM's metadata from Firecracker's MMDS and runs one job
  with the JIT config in it, or the smoke test, then reboots the guest, which
  ends the microVM
- warnings from the journal, and `fc-runner`'s output, on the serial console
- `/etc/fc-image/manifest.json`: version, commit, build date, base image and
  the version of every tool

There's no swap (each microVM's memory is fixed) and no SSH server (nothing
connects to a guest).

## Run an image without fc-scaleset

You need an x86_64 Linux machine with KVM (`/dev/kvm`): bare metal, or a VM
with nested virtualization. GitHub-hosted Ubuntu runners have it too.
[run.sh](run.sh) needs root, iproute2, nftables, jq and e2fsprogs, and a
`firecracker` binary (`./build.sh firecracker` downloads the pinned release
into `output/firecracker`).

Pull a published image with [oras](https://oras.land):

```sh
oras pull ghcr.io/pipelineorbit/fc-runner-images/ubuntu-24.04:latest -o ubuntu-24.04
zstd -d --rm ubuntu-24.04/*.zst
```

Run its smoke test:

```sh
./build.sh firecracker
sudo ./run.sh --image ubuntu-24.04 --smoke
```

Or run one real job. Get a
[just-in-time runner config](https://docs.github.com/en/rest/actions/self-hosted-runners#create-configuration-for-a-just-in-time-runner-for-an-organization)
(the runner group ID is `1` for the default group), and the microVM registers
an ephemeral runner, runs one job that targets its labels, and exits:

```sh
gh api -X POST orgs/<org>/actions/runners/generate-jitconfig \
  -f name=fc-test -F runner_group_id=1 -f 'labels[]=fc-test' \
  --jq .encoded_jit_config >jitconfig
sudo ./run.sh --image ubuntu-24.04 --jitconfig-file jitconfig --vcpus 4 --memory-mib 8192 --disk-gib 40
```

The console streams to your terminal. `run.sh` exits with the runner's
status, and removes the tap device, firewall rules and disk copy it made. See
`./run.sh --help` for the sizes, network and other options.

`run.sh` runs Firecracker directly, without jailer, and doesn't clear the JIT
config from the metadata service once the job starts (the guest blocks the
address itself). Use fc-scaleset for anything long-running.

## Boot contract

What a host has to do to run an image. fc-scaleset and `run.sh` both do this;
change it only together with them.

- **Kernel and disk**: boot `vmlinux` with `rootfs.ext4` as the root drive
  (`/dev/vda`, read-write). Give each microVM its own copy; the image is
  never modified in place. Grow the copy to the disk size you want before
  booting (`truncate -s`, `e2fsck -f -p`, `resize2fs`): the guest doesn't
  grow its file system.
- **Kernel command line**:
  `console=ttyS0 reboot=k panic=1 pci=off ip=<guest>::<gateway>:<netmask>:<hostname>:eth0:off:<dns1>[:<dns2>]`.
  `ip=` is the guest's whole network configuration, hostname and DNS servers
  included. With `reboot=k`, the guest's reboot when it's done makes
  Firecracker exit.
- **Network**: one interface, `eth0`, on a tap device whose host end is the
  gateway. The guest needs outbound internet access (GitHub, package
  registries), normally through NAT on the host.
- **Metadata**: MMDS version 2 on `eth0`, holding a JSON object, at boot:
  - `{"runner": {"jitconfig": "<encoded JIT config>"}}` runs one job with
    that config. The guest blocks the metadata address before the runner
    starts; a host that can should also replace the metadata (with `{}`)
    once the runner is listening, since a job with sudo can lift the block.
  - `{"smoke": true}` runs the smoke test instead.
- **Entropy**: a virtio-rng device, so the guest doesn't wait for entropy at
  boot.
- **Console**: the serial console (Firecracker's standard output) carries
  `fc-runner`'s output, journal warnings and these lines:
  - `fc-runner: listening`, once the runner is listening for jobs
  - `fc-runner: the runner exited with status <n>`
  - `fc-runner: smoke test PASS` or `fc-runner: smoke test FAIL`
- **Size**: the smoke test passes with 2 vCPUs, 4 GiB of memory and a 20 GiB
  disk. fc-scaleset defaults to 2 vCPUs, 8 GiB and 40 GiB per job.

## The artifact

Each image is one OCI artifact, `ghcr.io/pipelineorbit/fc-runner-images/ubuntu-<version>`,
tagged with its version (`YYYYMMDD.<run number>`) and `latest`:

| | Media type |
|---|---|
| Artifact type | `application/vnd.pipelineorbit.firecracker.image.v1` |
| `vmlinux.zst` | `application/vnd.pipelineorbit.firecracker.kernel.v1+zstd` |
| `rootfs.ext4.zst` | `application/vnd.pipelineorbit.firecracker.rootfs.ext4.v1+zstd` |
| `image.json` | `application/vnd.pipelineorbit.firecracker.image-info.v1+json` |

`image.json` is the root file system's manifest plus `kernel_version` and
`firecracker_version`. The artifact also has the standard
`org.opencontainers.image.*` annotations (source, revision, version, created,
description). fc-scaleset pulls these media types; don't change them without
changing it.

The kernel and root file system layers each declare their size uncompressed,
in bytes as a decimal string, in the annotation
`vnd.pipelineorbit.firecracker.uncompressed-size`. A host sets that much disk
aside before it pulls, and stops a layer that decompresses to more, so a
broken or hostile image can't fill its disk. fc-scaleset's
[runner images](https://pipelineorbit.github.io/fc-scaleset/design/09-runner-images#the-artifact)
page describes the artifact, and the contract an image of your own has to
meet.

Pin a digest (`...ubuntu-24.04@sha256:...`) to control when hosts change images.

## Build locally

You need Docker with BuildKit, `jq` and `zstd`. On a machine that isn't x86_64
(an Apple Silicon Mac, say), the kernel cross-compiles in a native container,
and the root file system builds under emulation, which is slow.

```sh
./build.sh kernel          # output/kernel: vmlinux, config, kernel.json (10 to 20 minutes)
./build.sh rootfs 24.04    # output/ubuntu-24.04: rootfs.ext4, manifest.json
./build.sh package 24.04   # adds vmlinux and image.json, and the .zst files
# or all three at once:
./build.sh image 26.04
```

`IMAGE_VERSION` (default: today's date + `.0`) and `IMAGE_COMMIT` (default:
`git rev-parse HEAD`) are recorded in the image. `OUTPUT` puts the output
somewhere other than `output/`; an image needs about 20 GB while it's built.

Test it on an x86_64 Linux machine with KVM:

```sh
./build.sh smoke 24.04 --memory-mib 4096 --disk-gib 20
```

This downloads firecracker if needed and runs `sudo ./run.sh --smoke`: it
boots the image with `{"smoke": true}` as its metadata, and the guest runs
[images/ubuntu/tests/smoke.sh](images/ubuntu/tests/smoke.sh) instead of a
runner. That checks the tools against the manifest, DNS and HTTPS,
`docker run`, apt, the environment, the hostname from the kernel, that the
root file system was grown to the disk size, and that no systemd unit failed.

The smoke test doesn't reach `fc-runner`'s job path, which has a test of its
own that needs neither KVM nor a JIT config:
[images/ubuntu/tests/fc-runner-test.sh](images/ubuntu/tests/fc-runner-test.sh)
runs `fc-runner` in a throwaway container with a fake metadata service and
runner, and checks its console lines:

```sh
docker run --rm --privileged -v "$PWD:/src:ro" ubuntu:24.04 /src/images/ubuntu/tests/fc-runner-test.sh
```

Use a local build without pushing it (`run.sh --image output/ubuntu-24.04`, or
fc-scaleset's `--image output/ubuntu-24.04`), or push it to your own registry:

```sh
oras login ghcr.io -u <user>
./build.sh push 24.04 ghcr.io/<owner>/<repo>/ubuntu-24.04 dev
```

## CI

[images.yml](.github/workflows/images.yml) builds the kernel (cached until
`versions.env` or `images/kernel` changes), then both images in parallel on
GitHub-hosted runners, boots each with `./build.sh smoke` (these runners have
KVM), and pushes the ones that pass to GHCR. It runs on pushes to `main` that
touch the images or the scripts, weekly for security updates and runner
releases, and by hand. Pull requests build and test without pushing. The job
summary lists the kernel, runner and Docker versions and the pushed digest.
Its `fc-runner` job runs `fc-runner-test.sh`.
[lint.yml](.github/workflows/lint.yml) runs shellcheck and actionlint.

The first push creates the GHCR packages as private. Make them public in the
package settings, or log in on each host with a token that can read them.

## Updating versions

- Guest software: [images/ubuntu/versions.env](images/ubuntu/versions.env),
  kept current by Renovate. GitHub stops sending jobs to a runner version 63
  days after a newer one is released, and the weekly build fails when the
  runner is more than 21 days behind
  ([images/ubuntu/check-runner-version.sh](images/ubuntu/check-runner-version.sh)).
- Firecracker: `FIRECRACKER_VERSION` in [versions.env](versions.env), also
  Renovate, and `FIRECRACKER_SHA256` next to it, by hand: the release
  tarball's SHA-256, which `./build.sh firecracker` checks the download
  against. The version sets the guest config the kernel starts from and the
  firecracker that `run.sh` tests with. fc-scaleset pins the host's own
  firecracker; keep the two on the same release when you can.
- Kernel: `KERNEL_VERSION` in [versions.env](versions.env), by hand: take the
  newest release of the series from kernel.org. For a new series, also set
  `KERNEL_CONFIG` to Firecracker's guest config for it.

## Layout

| Path | Contains |
|------|----------|
| [images/kernel](images/kernel) | Guest kernel build and config fragment |
| [images/ubuntu](images/ubuntu) | Root file system: Dockerfile, provision scripts, `fc-runner`, smoke test, pinned versions |
| [build.sh](build.sh) | Build, test and push the images |
| [run.sh](run.sh) | Boot an image in a microVM, without other host software |
| [versions.env](versions.env) | Kernel and Firecracker versions |
