<div align="center">
  <img src="assets/icon.png" width="68" height="68" alt="dokar" />
  <h1>dokar</h1>
  <p>Fast, lightweight Linux containers for Apple Silicon Macs, without a background daemon.</p>
  <p>
    <img src="https://img.shields.io/badge/macOS-Apple%20Silicon-26262E?style=flat-square&logo=apple&logoColor=white" alt="macOS Apple Silicon" />
    <img src="https://img.shields.io/badge/written%20in-Odin-26262E?style=flat-square" alt="Written in Odin" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-CE1B50?style=flat-square" alt="MIT License" /></a>
  </p>
  <p>
    <img src="assets/screenshot.jpg" width="100%" alt="Dokar.app showing a running Compose stack with live CPU and memory telemetry" />
  </p>
</div>

## What is Dokar?

Dokar runs each Linux container on Apple Silicon macOS as a standalone microVM process instead of using a shared, always-on Linux VM and background daemon. Native `linux/arm64` containers run directly on Dokar's pure-Odin `Hypervisor.framework` VMM, and `linux/amd64` containers run zero-bloat through Apple's official Rosetta 2 lane (`Virtualization.framework` + AOT caching) with automatic fallback for `amd64`-only images.

<!-- rabbet:claim key=readme-highlights-architecture kind=derived_fact supports=entity-425e6b973f5fe660,entity-1f99d61648b9e4be,entity-c7517b8bedc1e42d,entity-8ed910fc5f07cb1a,entity-bbdff5ce8d57140e,entity-fafa509f976262cf,entity-74f0fa2c30ca917f,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961,entity-1efa81ced2f7d64a,entity-7a5cc9b590723bb5,entity-59eb9dcc6eac7041,entity-0ae78d2c8b89a95c,entity-1e6a31fce45e1f04 relies=behavior tests=entity-151a32242a33da82,entity-42e11b002655b77c,entity-a45e04afb6687258,entity-f56b1a85007ab554,entity-3c7a5e7cd626813d -->
<!-- dowel:claim key=readme-highlights-architecture kind=derived_fact supports=entity-425e6b973f5fe660,entity-1f99d61648b9e4be,entity-c7517b8bedc1e42d,entity-8ed910fc5f07cb1a,entity-bbdff5ce8d57140e,entity-fafa509f976262cf,entity-74f0fa2c30ca917f,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961,entity-1efa81ced2f7d64a,entity-7a5cc9b590723bb5,entity-59eb9dcc6eac7041,entity-0ae78d2c8b89a95c,entity-1e6a31fce45e1f04 relies=behavior tests=entity-151a32242a33da82,entity-42e11b002655b77c,entity-a45e04afb6687258,entity-f56b1a85007ab554,entity-3c7a5e7cd626813d -->
What sets Dokar apart is the combination: zero background daemon (no `system start`, and `0 B` idle RAM when nothing is running), a custom pure-Odin `Hypervisor.framework` VMM for native `linux/arm64` (with Firecracker-style millisecond warm VM snapshots and ~32 ms custom-kernel cold boots) paired with a zero-bloat Apple Rosetta 2 lane for `linux/amd64`, and drop-in Docker CLI and Compose workflows alongside a native macOS app.

## Why Dokar?

**Zero daemon, zero idle tax.** There is no always-on background service and no shared monolithic VM to manage. Each container is an isolated microVM process with its own copy-on-write filesystem. When nothing is running, Dokar uses zero memory; while containers are running, unused guest memory is automatically reclaimed back to macOS.

**Minimal by design, fast from cold start to snapshots.** The virtual machine monitor, virtual devices, networking stack, image pulls and Dockerfile builds, Compose runner, and tiny guest `/init` are all written from scratch in Odin, with no QEMU or heavyweight distro VM in between. Cold boots take around 100 ms out of the box (~32 ms with the optional custom kernel), and warm VM snapshots restore pre-booted environments in milliseconds.

**Familiar workflow, plus a native macOS app.** Dokar speaks the Docker CLI you already know (`run`, `build`, `compose`, `exec`, `cp`, `stats`, private registries, and an optional `docker` shim), so existing scripts and habits carry over. It also includes `Dokar.app`, a native macOS app for managing Compose stacks, live CPU and memory metrics, logs, interactive terminals, images, volumes, networks, and snapshots.

## Getting Started

### Requirements

<!-- rabbet:claim key=readme-requirements-and-install kind=derived_fact supports=entity-4e2b9c3353f2a22f,entity-5d5a2356b2955fdf,entity-59c00905373921b6,entity-8d78cc4bf581423f,entity-1b1da42ab888764c -->
<!-- dowel:claim key=readme-requirements-and-install kind=derived_fact supports=entity-4e2b9c3353f2a22f,entity-5d5a2356b2955fdf,entity-59c00905373921b6,entity-8d78cc4bf581423f,entity-1b1da42ab888764c -->
- **Mac:** Apple Silicon (`darwin/arm64`) running macOS 15+ with Xcode Command Line Tools
- **Odin & linker:** `brew install odin lld`
- **Rosetta 2 (optional, for `linux/amd64`):** `softwareupdate --install-rosetta`
- **Desktop app only:** Go 1.27+ and `python3` *(not needed for CLI-only installs)*
- **Utilities:** `curl` and `tar` *(used during install to fetch the guest kernel and terminal library)*

### Install

All install targets build out-of-tree in a temporary directory and leave the repository clean.

```sh
# Install Dokar.app (~/Applications/Dokar.app) + dokar CLI (~/.local/bin/dokar)
make install

# Or install the CLI only (no Go or python3 required)
make install-cli
```

Make sure `~/.local/bin` is on your `PATH`. Container images are pulled automatically on your first `dokar run` or `dokar pull`.

<details>
<summary>Optional installs (custom ~32 ms kernel, docker shim, signed DMG release, uninstall)</summary>

- **Custom ~32 ms kernel:** `make kernel-custom` *(or `sh scripts/install.sh --build-kernel`)* builds and caches a stripped monolithic ARM64 Linux kernel in `~/.cache/dokar/kernel/` (~32 ms cold boot, zero kernel modules; reused automatically on future installs).
- **Drop-in `docker` shim:** `make install-docker-shim` symlinks `~/.local/bin/docker` to `dokar`.
- **Signed & notarized `.dmg` release:** `make release` *(or `bash scripts/release-app.sh`)* builds a signed, Apple-notarized `.dmg` (with Hardened Runtime) in `~/.cache/dokar/releases/` using credentials from `~/.config/dokar/apple-credentials` (or `DOKAR_APPLE_CREDENTIALS`).
- **Uninstall:** `make uninstall` removes installed binaries, `Dokar.app`, and dokar-managed files (`make uninstall-app` and `make uninstall-docker-shim` remove those pieces individually).

</details>

## Quick Start

**Run containers and mount host files**

```sh
dokar run --rm alpine echo hi
dokar run --rm --platform linux/amd64 alpine uname -m
dokar run --rm -it alpine
dokar run --rm -v "$PWD":/workspace -w /workspace alpine ls -la
```

**Run services in the background, inspect logs, exec, copy, and watch stats**

```sh
dokar run -d --name web -p 8080:80 alpine httpd -f -p 80
dokar logs -f web
dokar exec -it web /bin/sh
dokar cp ./hello.txt web:/tmp/hello.txt
dokar stats --no-stream web
dokar stop web && dokar rm web
```

**Build, tag, and push images**

```sh
dokar build -t myapp:latest .
dokar tag myapp:latest ghcr.io/you/myapp:v1
dokar login ghcr.io
dokar push ghcr.io/you/myapp:v1
```

**Container networking and Compose stacks**

```sh
dokar network create appnet
dokar run -d --name api --network appnet alpine httpd -f -p 8080
dokar run --rm --network appnet alpine wget -qO- http://api:8080
dokar stop api && dokar rm api && dokar network rm appnet

# Manage multi-service stacks from a compose.yaml
dokar compose up -d
dokar compose ps
dokar compose down
```

**Warm VM snapshots**

```sh
dokar snapshot create alpine warm-alpine
dokar run --rm --from-snapshot warm-alpine echo hi
dokar snapshot ls
```

## CLI Reference

Run `dokar --help` for full flag details.

<!-- rabbet:claim key=readme-cli-subcommands kind=derived_fact supports=entity-c4c6056d283a213b,entity-8e8c15e191376c91,entity-fb208ccd40b343c4,entity-f2422556445eb9b6,entity-74f0fa2c30ca917f,entity-c5e42bec914f9954,entity-b0863dc5fabb7803,entity-52d40b32e620be77,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961,entity-4acf268e3130bf2b,entity-9a7ed24c7825a780,entity-ce0e504afe5183d6,entity-618acd6e19df8917,entity-62205a5e87c7a0f1,entity-90bf7080ffbae0a2,entity-8efeb66f068a0f90 relies=behavior tests=entity-a867329511b6ea9e,entity-9d10b474e6465169,entity-4550057b0b5a7c8e,entity-4668e22229081715,entity-fc424482ab8018aa -->
<!-- dowel:claim key=readme-cli-subcommands kind=derived_fact supports=entity-c4c6056d283a213b,entity-8e8c15e191376c91,entity-fb208ccd40b343c4,entity-f2422556445eb9b6,entity-74f0fa2c30ca917f,entity-c5e42bec914f9954,entity-b0863dc5fabb7803,entity-52d40b32e620be77,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961,entity-4acf268e3130bf2b,entity-9a7ed24c7825a780,entity-ce0e504afe5183d6,entity-618acd6e19df8917,entity-62205a5e87c7a0f1,entity-90bf7080ffbae0a2,entity-8efeb66f068a0f90 relies=behavior tests=entity-a867329511b6ea9e,entity-9d10b474e6465169,entity-4550057b0b5a7c8e,entity-4668e22229081715,entity-fc424482ab8018aa -->
| Area | Commands |
| :--- | :--- |
| **Containers** | `run`, `start`, `restart`, `stop`, `kill`, `rm`, `ps`, `exec`, `cp`, `logs`, `wait`, `stats`, `inspect`, `container <ls\|ps\|start\|restart\|exec\|cp\|logs\|wait\|rm\|stop\|kill\|stats\|inspect\|prune>` |
| **Images & Registries** | `build`, `builder prune`, `tag`, `pull`, `push`, `login`, `logout`, `images`, `rmi`, `image <ls\|rm\|tag\|push\|inspect\|prune>` |
| **Compose** | `compose <up\|down\|ps\|logs\|exec\|stop\|start\|restart\|rm\|build\|config\|ls>` |
| **Networking** | `network <create\|ls\|inspect\|rm\|prune>` |
| **Volumes** | `volume <create\|ls\|inspect\|rm\|prune>` |
| **Snapshots** | `snapshot <create\|ls\|rm>` *(and `run --from-snapshot <name>`)* |
| **System** | `system <prune\|info>`, `info`, `version` |

<details>
<summary>Low-level runtime helpers</summary>

- `dokar boot [options]`: Boot an ARM64 Linux kernel `Image` and `initramfs.cpio` directly and measure `/init` readiness.
- `dokar mkrootfs --tar <rootfs.tar.gz> --out <image.img> [--size <MiB>]`: Materialize a rootfs tarball into an `ext2` image.
- `dokar pack-initrd --init <path> [--modules-dir <dir>] --out <path>`: Pack the static guest `/init` and optional modules into `initramfs.cpio`.

</details>

## Architecture

The host runtime and freestanding Linux guest `/init` are written in Odin; `Dokar.app` is a native macOS GUI written in Go with MyGo UI.

```text
.
├── src/          # Odin VMM, Hypervisor.framework + VZ Rosetta 2 bridge, VirtIO, networking, OCI, build, compose, CLI
├── guest/        # Freestanding Odin Linux ARM64 PID 1 /init (no libc, zero heap allocations)
├── kernel/       # Minimal monolithic ARM64 Linux kernel config (dokar_arm64.config)
├── desktop/      # Native macOS app (Dokar.app, Go + MyGo UI)
├── scripts/      # Out-of-tree installer, custom kernel builder, and notarized DMG release pipeline
├── packaging/    # macOS Hypervisor.framework and Virtualization.framework entitlements
├── assets/       # Project assets (Dokar.app icon and screenshot)
├── Makefile      # Build, test, kernel, and install targets
└── LICENSE       # MIT License
```

## Development

```sh
make build         # Build and ad-hoc sign build/dokar
make test          # Run all Odin package tests (0 failures, 0 memory leaks)
make test-desktop  # Run all Go desktop tests
make clean         # Remove build/ (use make clean-all to also remove .cache/)
```

Prefer `make install` or `scripts/install.sh` for day-to-day local installation so the repository working tree stays free of build and cache artifacts.

## Current Scope

<!-- rabbet:claim key=readme-current-scope kind=derived_fact supports=entity-c4c6056d283a213b,entity-8e8c15e191376c91,entity-74f0fa2c30ca917f,entity-c5e42bec914f9954,entity-b0863dc5fabb7803,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961,entity-4acf268e3130bf2b,entity-9a7ed24c7825a780,entity-1efa81ced2f7d64a,entity-7a5cc9b590723bb5,entity-a0072b89fac1fe9e,entity-ce0e504afe5183d6,entity-618acd6e19df8917,entity-62205a5e87c7a0f1,entity-90bf7080ffbae0a2,entity-8efeb66f068a0f90,entity-59eb9dcc6eac7041,entity-0ae78d2c8b89a95c,entity-ffa1ebb69c0ad539,entity-06a568354f8f7c0e relies=behavior tests=entity-9d10b474e6465169,entity-42e11b002655b77c,entity-a45e04afb6687258,entity-4550057b0b5a7c8e,entity-4668e22229081715,entity-fc424482ab8018aa,entity-f56b1a85007ab554,entity-eeebb696c1e1328c,entity-0bf0b67a3dd59efe -->
<!-- dowel:claim key=readme-current-scope kind=derived_fact supports=entity-c4c6056d283a213b,entity-8e8c15e191376c91,entity-74f0fa2c30ca917f,entity-c5e42bec914f9954,entity-b0863dc5fabb7803,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961,entity-4acf268e3130bf2b,entity-9a7ed24c7825a780,entity-1efa81ced2f7d64a,entity-7a5cc9b590723bb5,entity-a0072b89fac1fe9e,entity-ce0e504afe5183d6,entity-618acd6e19df8917,entity-62205a5e87c7a0f1,entity-90bf7080ffbae0a2,entity-8efeb66f068a0f90,entity-59eb9dcc6eac7041,entity-0ae78d2c8b89a95c,entity-ffa1ebb69c0ad539,entity-06a568354f8f7c0e relies=behavior tests=entity-9d10b474e6465169,entity-42e11b002655b77c,entity-a45e04afb6687258,entity-4550057b0b5a7c8e,entity-4668e22229081715,entity-fc424482ab8018aa,entity-f56b1a85007ab554,entity-eeebb696c1e1328c,entity-0bf0b67a3dd59efe -->
- **Platform:** Apple Silicon Macs (`darwin/arm64`) running native `linux/arm64` images (pure-Odin `Hypervisor.framework` VMM) and `linux/amd64` images via Apple's official Rosetta 2 lane (`Virtualization.framework` + AOT caching, with automatic fallback for `amd64`-only images; requires macOS Rosetta 2 installed). No Intel Macs, Linux, or Windows hosts.
- **Resources:** Per-container memory ceiling is set at launch (host-aware default 2-4 GiB) with automatic downward memory reclaim via `virtio-balloon`, and `1-16` vCPUs per microVM.
- **Networking:** IPv4 user-space NAT (with TCP/UDP port publishing and `host.docker.internal`) and daemonless user-defined bridge networks with peer DNS; no IPv6, `--network=host`, or attaching a container to multiple networks (`network connect`/`disconnect`) yet.
- **Builds & Compose:** Local multi-stage `dokar build` (with `.dockerignore`, BuildKit cache/bind/tmpfs mounts, step cache, and `builder prune`) and single-replica `dokar compose` stacks (including healthcheck-gated `depends_on`); no `buildx`, `--secret`/`--ssh`, or `compose --scale` yet.
- **Registries & Storage:** Authenticated pulls and single-platform (`linux/arm64` or `linux/amd64`) `dokar push` via `dokar login`/`logout` and `~/.docker/config.json` (`credsStore` and `credHelpers` included); warm VM snapshots require native `linux/arm64` VMs without active host bind or volume mounts; `commit`, `save`, and `load` are not implemented yet.
- **Distribution:** Installed from source via `make install` or packaged into signed, Apple-notarized `.dmg` releases via `make release`; no Homebrew formula or prebuilt GitHub release downloads yet.

## License

Licensed under the [MIT License](LICENSE).
