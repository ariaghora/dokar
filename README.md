<div align="center">
  <img src="assets/icon.png" width="128" height="128" alt="dokar" />
  <h1>dokar</h1>
  <p><strong>Daemonless, pure-Odin microVM container runtime for Apple Silicon macOS.</strong><br/>Built directly on <code>Hypervisor.framework</code> with drop-in Docker CLI ergonomics, APFS CoW isolation, and a native macOS app.</p>
  <p>
    <img src="https://img.shields.io/badge/platform-macOS%20Apple%20Silicon-26262E?style=flat-square&logo=apple&logoColor=white" alt="Platform: macOS Apple Silicon" />
    <img src="https://img.shields.io/badge/language-Odin-26262E?style=flat-square" alt="Language: Odin" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-CE1B50?style=flat-square" alt="License: MIT" /></a>
  </p>
  <p>
    <a href="#features">Features</a> &middot;
    <a href="#installation">Installation</a> &middot;
    <a href="#quick-start">Quick Start</a> &middot;
    <a href="#cli-reference">CLI Reference</a> &middot;
    <a href="#architecture">Architecture</a> &middot;
    <a href="#development">Development</a> &middot;
    <a href="#current-scope">Scope</a>
  </p>
</div>

## Features

<!-- dowel:claim key=readme-highlights-architecture kind=derived_fact supports=entity-425e6b973f5fe660,entity-1f99d61648b9e4be,entity-c7517b8bedc1e42d,entity-8ed910fc5f07cb1a,entity-bbdff5ce8d57140e,entity-fafa509f976262cf,entity-74f0fa2c30ca917f,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961 -->
Every container runs in an isolated ARM64 Linux microVM directly atop macOS `Hypervisor.framework` (`hv_vm_*`, `hv_vcpu_*`, `hv_gic_*`) with zero background daemon, a pure-Odin host VMM (`src/`) paired with a freestanding no-CRT guest `/init` (`guest/`), APFS `clonefile` CoW rootfs isolation (with `overlayfs` + `tmpfs` fallback), native OCI pulls and Dockerfile builds, daemonless container-to-container networking, warm VM snapshots, Compose orchestration, and a native macOS app (`Dokar.app`).

| Capability | Details |
| :--- | :--- |
| **Zero-daemon architecture** | `0 B` idle footprint — every container runs as a self-contained microVM process with no background service. |
| **Fast boot & warm snapshots** | **~32 ms** cold boot with `dokar`'s custom stripped monolithic ARM64 Linux kernel (`make kernel-custom` / `--build-kernel`, `6.2 MiB` `Image`, `52.6 KiB` 0-module `initramfs`), ~107 ms with stock Alpine `linux-virt`, plus millisecond CoW warm restore (`dokar snapshot`, `run --from-snapshot`). |
| **Pure-Odin VMM & guest `/init`** | Host VMM, VirtIO devices, user-space network stack, OCI client, Dockerfile builder, Compose runner, and `ext2` builder live in `src/`; freestanding Linux ARM64 PID 1 `/init` in `guest/` compiles with zero libc and zero heap allocations. |
| **APFS CoW isolation & lifecycle** | Per-container APFS `clonefile` CoW rootfs clones (with automatic `overlayfs` + `tmpfs` fallback); `--rm` auto-cleans on exit while retained containers support in-place `start`/`restart`, `--restart` policies, and foreground/detached `logs`. |
| **OCI store & Dockerfile builds** | Pulls `linux/arm64` images directly via OCI Registry v2 (`dokar pull`, `--pull missing\|always\|never`), supports `dokar tag`, and runs pure-Odin `dokar build` with `.dockerignore`, multi-stage builds, isolated microVM `RUN` steps, and content-addressed step caching. |
| **VirtIO storage & mounts** | VirtIO-Blk rootfs, VirtIO-FS host directory/single-file bind mounts and named/anonymous volumes (`-v`, `--mount`, `dokar volume`), plus real Linux `tmpfs` mounts (`--tmpfs`). |
| **User-space NAT & container networks** | VirtIO-Net with an in-process IPv4 NAT stack (`10.0.2.15/24`, gateway `10.0.2.2`, `host.docker.internal` / `host.dokar.internal`, macOS `scutil --dns` split-DNS discovery, TCP/UDP `-p` publishing) and daemonless user-defined bridge networks (`dokar network`, Unix datagram virtual Ethernet switch + embedded peer DNS). |
| **Compose, `exec` & `Dokar.app`** | Pure-Odin `dokar compose` orchestration, up to 16 concurrent multiplexed `dokar exec` sessions per container (TTY & non-TTY), `--format` Go templates and `-f`/`--filter`, optional `docker` CLI shim, and native macOS `Dokar.app` in `desktop/`. |

## Installation

> [!NOTE]
> All install targets build out-of-tree in a temporary directory and leave the repository working tree free of build or cache artifacts.

| Mode | Command | Installs |
| :--- | :--- | :--- |
| **Full (`Dokar.app` + CLI)** | `make install` *(or `sh scripts/install.sh`)* | Self-contained `~/Applications/Dokar.app` (GUI, signed `dokar` CLI, bundled `libghostty-vt.dylib`, guest kernel/initramfs) + `~/.local/bin/dokar` symlink |
| **CLI-only** *(no Go needed)* | `make install-cli` *(or `sh scripts/install.sh --cli-only`)* | Standalone `~/.local/bin/dokar` + guest assets in `$DOKAR_HOME` (default `~/.local/share/dokar`) |
| **Custom monolithic kernel** *(optional, one-time)* | `make kernel-custom` *(or `sh scripts/install.sh --build-kernel`)* | Builds & caches `6.2 MiB` stripped monolithic ARM64 Linux `6.12.123-dokar` in `~/.cache/dokar/kernel/` (~32 ms cold boot, zero `.ko` modules; reused automatically on future installs) |
| **Notarized macOS `.dmg` release** | `make release` *(or `bash scripts/release-app.sh`)* | Hardened-Runtime signed, Apple-notarized, and stapled `Dokar-<version>-<build>-arm64.dmg` + `SHA256SUMS` out-of-tree in `~/.cache/dokar/releases/` (uses `~/.config/dokar/apple-credentials` and requires the custom monolithic kernel) |
| **Optional `docker` shim** | `make install-docker-shim` *(or `sh scripts/install.sh --docker-shim`)* | Drop-in `~/.local/bin/docker -> dokar` symlink |
| **Uninstall** | `make uninstall` | Removes installed binaries, `Dokar.app`, and dokar-managed files (`make uninstall-app` / `make uninstall-docker-shim` remove individually) |

> [!TIP]
> Ensure `~/.local/bin` is on your `PATH`. Container images are pulled on demand via OCI on first `dokar run` or `dokar pull`.

### Requirements

<!-- dowel:claim key=readme-requirements-and-install kind=derived_fact supports=entity-4e2b9c3353f2a22f,entity-5d5a2356b2955fdf,entity-59c00905373921b6,entity-8d78cc4bf581423f,entity-1b1da42ab888764c -->
- **Host:** Apple Silicon Mac (`darwin/arm64`) running macOS 15+ with Xcode Command Line Tools (`codesign`, `otool`, `plutil`)
- **Odin:** `brew install odin`
- **LLVM `ld.lld`:** `brew install lld` (for cross-linking the static ARM64 Linux guest `/init`; auto-discovered in `PATH` and standard Homebrew `lld` paths)
- **Go 1.27+ & `python3`:** Required only for building `Dokar.app` (not needed with `--cli-only` / `make install-cli`)
- **`curl` and `tar`:** Used by the installer to fetch `libghostty-vt.dylib` and the Alpine ARM64 guest kernel (and optional `--with-alpine` local rootfs)

## Quick Start

**Run, pull, and interactive shell**

```sh
# Ephemeral one-off command
dokar run --rm alpine echo hi

# Interactive shell
dokar run --rm -it alpine

# Pull and run a specific OCI image
dokar pull busybox:1.37
dokar run --rm busybox:1.37 uname -a
```

**Bind mounts, volumes, and `tmpfs`**

```sh
# Bind-mount the current directory into the container
dokar run --rm -v "$PWD":/workspace -w /workspace alpine ls -la

# Combine a named volume with an in-memory tmpfs mount
dokar volume create appdata
dokar run --rm -v appdata:/data --tmpfs /tmp:size=64m alpine df -h /data /tmp
```

**Detached containers, port publishing, logs, and `exec`**

```sh
# Run detached with 2 vCPUs, loopback port forwarding, and restart policy
dokar run -d --name web --cpus 2 -p 8080:80 --restart unless-stopped alpine httpd -f -p 80

# Inspect, stream logs, and open an interactive shell inside the running microVM
dokar ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
dokar logs -f web
dokar exec -it web /bin/sh

dokar stop web && dokar rm web
```

**Build images and run Compose stacks**

```sh
# Build from a Dockerfile and tag locally
dokar build -t myapp:latest .
dokar tag myapp:latest myapp:v1

# Launch and manage a multi-service Compose stack
dokar compose up -d
dokar compose ps
dokar compose down
```

**Container-to-container networking**

```sh
dokar network create appnet
dokar run -d --name api --network appnet --network-alias backend alpine httpd -f -p 8080
dokar run --rm --network appnet alpine wget -qO- http://backend:8080
dokar stop api && dokar rm api && dokar network rm appnet
```

**Warm VM snapshots**

```sh
# Boot an image once into a warm snapshot, then restore isolated CoW runs in milliseconds
dokar snapshot create alpine warm-alpine
dokar run --rm --from-snapshot warm-alpine echo hi
dokar snapshot ls
```

## CLI Reference

<!-- dowel:claim key=readme-cli-subcommands kind=derived_fact supports=entity-c4c6056d283a213b,entity-8e8c15e191376c91,entity-74f0fa2c30ca917f,entity-c5e42bec914f9954,entity-b0863dc5fabb7803,entity-52d40b32e620be77,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961,entity-4acf268e3130bf2b,entity-9a7ed24c7825a780 relies=behavior tests=entity-a867329511b6ea9e,entity-9d10b474e6465169 -->
Supported subcommands: `run`, `build`, `builder prune`, `tag`, `pull`, `images`, `image <ls|rm|tag|inspect|prune>`, `rmi`, `ps`, `start`, `restart`, `exec`, `logs`, `wait`, `rm`, `stop`, `kill`, `inspect`, `container <ls|ps|start|restart|exec|logs|wait|rm|stop|kill|inspect|prune>`, `volume <create|ls|inspect|rm|prune>`, `network <create|ls|inspect|rm|prune>`, `compose <up|down|ps|logs|exec|stop|start|restart|rm|build|config|ls>`, `snapshot <create|ls|rm>`, `system <prune|info>`, `version`, and `info` (run `dokar --help` for full flags).

| Group | Subcommands |
| :--- | :--- |
| **Containers** | `run`, `start`, `restart`, `stop`, `kill`, `rm`, `ps`, `exec`, `logs`, `wait`, `inspect`, `container <ls\|ps\|start\|restart\|exec\|logs\|wait\|rm\|stop\|kill\|inspect\|prune>` |
| **Images & Builds** | `build`, `builder prune`, `tag`, `pull`, `images`, `rmi`, `image <ls\|rm\|tag\|inspect\|prune>` |
| **Compose** | `compose <up\|down\|ps\|logs\|exec\|stop\|start\|restart\|rm\|build\|config\|ls>` |
| **Networking** | `network <create\|ls\|inspect\|rm\|prune>` |
| **Volumes** | `volume <create\|ls\|inspect\|rm\|prune>` |
| **VM Snapshots** | `snapshot <create\|ls\|rm>` *(and `run --from-snapshot <name>`)* |
| **System** | `system <prune\|info>`, `info`, `version` |

<details>
<summary>Low-level runtime helpers</summary>

- `dokar boot [options]` — Boot an ARM64 Linux kernel `Image` + `initramfs.cpio` directly and time `/init` readiness
- `dokar mkrootfs --tar <rootfs.tar.gz> --out <image.img> [--size <MiB>]` — Materialize a tarball into an `ext2` rootfs image
- `dokar pack-initrd --init <path> [--modules-dir <dir>] --out <path>` — Pack the static guest `/init` and kernel modules into `initramfs.cpio`

</details>

## Architecture

```text
.
├── assets/       # Project visual assets (Dokar.app icon)
├── src/          # Pure-Odin VMM, Hypervisor.framework bindings, VirtIO, user-space NAT/switch, ext2, OCI, build, compose, snapshots, CLI
├── guest/        # Freestanding pure-Odin Linux ARM64 PID 1 /init (no CRT, zero heap allocations)
├── kernel/       # Phase 4 minimal monolithic ARM64 Linux kernel Kconfig fragment (dokar_arm64.config)
├── desktop/      # Native macOS desktop app (Dokar.app, Go + MyGo UI)
├── scripts/      # Out-of-tree installer, notarized DMG release pipeline, custom monolithic kernel builder, and kernel/rootfs fetch scripts
├── packaging/    # macOS Hypervisor.framework entitlements.plist
├── Makefile      # Build, test, initramfs, and install targets
├── LICENSE       # MIT License
└── README.md
```

## Development

```sh
make build         # Compile build/dokar and ad-hoc sign with packaging/entitlements.plist
make test          # Run all Odin package tests (0 failures, 0 leaks)
make test-desktop  # Run all Go desktop tests
make release       # Build, sign (Hardened Runtime), notarize, staple, and DMG-package Dokar.app out-of-tree
make clean         # Remove build/ (use make clean-all to also remove .cache/)
```

> [!TIP]
> Prefer `make install` or `scripts/install.sh` for day-to-day local installation so the repository working tree stays free of build and cache artifacts. For signed/notarized `.dmg` releases, place your Developer ID and App Store Connect API credentials (`0600`) in `~/.config/dokar/apple-credentials` (or set `DOKAR_APPLE_CREDENTIALS`) and run `make release` (pass `bash scripts/release-app.sh --build-kernel` if the monolithic kernel is not yet cached).

## Current Scope

<!-- dowel:claim key=readme-current-scope kind=derived_fact supports=entity-c4c6056d283a213b,entity-8e8c15e191376c91,entity-74f0fa2c30ca917f,entity-c5e42bec914f9954,entity-b0863dc5fabb7803,entity-382d62a870611837,entity-bfa0164a7e699201,entity-2fed6a4cfe743961,entity-4acf268e3130bf2b,entity-9a7ed24c7825a780,entity-1efa81ced2f7d64a,entity-7a5cc9b590723bb5,entity-a0072b89fac1fe9e relies=behavior tests=entity-9d10b474e6465169,entity-42e11b002655b77c,entity-a45e04afb6687258 -->
- **Platform & resources:** Apple Silicon macOS (`darwin/arm64`) host and `linux/arm64` images only (no `linux/amd64` / Rosetta 2 translation, Intel Mac, Linux, or Windows hosts); fixed guest RAM ceiling (`>= 32 MiB`, host-aware default `2048..4096 MiB` with automatic `virtio-balloon` reclaim, no upward hot-plug) and `1..16` vCPUs per microVM (host-aware default up to `8`).
- **Networking:** IPv4 user-space NAT (`10.0.2.15/24`, `host.docker.internal` / `host.dokar.internal`, startup `scutil --dns` snapshot, TCP/UDP `-p` port publishing) and daemonless user-defined bridge networks (up to 64 peers per network, single network attachment per container); no IPv6, `--network=host`, or `network connect`/`disconnect`.
- **Builds & Compose:** Local pure-Odin `dokar build` (multi-stage, `.dockerignore`, step cache, `dokar builder prune`) and single-replica `dokar compose` stacks; no BuildKit remote builders (`buildx`), `--secret`/`--ssh`, or `compose --scale` yet.
- **Snapshots & storage:** Explicit warm snapshots (`dokar snapshot` / `run --from-snapshot`) for VMs without active `virtio-fs` mounts; up to 8 bind/volume mounts and 16 `tmpfs` mounts per container; fixed-size materialized `ext2` rootfs; no `dokar commit`, `push`, `save`, or `load`.
- **Distribution & auth:** Installed from source via `scripts/install.sh` or packaged into signed, Apple-notarized `.dmg` releases via `make release` / `scripts/release-app.sh` (no Homebrew formula/cask or CI-hosted binary downloads yet); OCI registry auth reads plaintext `auths` from `~/.docker/config.json` without credential helpers.

## License

Licensed under the [MIT License](LICENSE).
