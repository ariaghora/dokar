# dokar

A daemonless, pure-Odin microVM container runtime for Apple Silicon macOS built directly on `Hypervisor.framework`, with drop-in Docker CLI ergonomics, ephemeral-by-default APFS Copy-on-Write isolation, and an optional native macOS desktop app (`Dokar.app`).

## Highlights

<!-- dowel:claim key=readme-highlights-architecture kind=derived_fact supports=entity-425e6b973f5fe660,entity-1f99d61648b9e4be,entity-c7517b8bedc1e42d,entity-6b7729ffc21b29eb,entity-8ed910fc5f07cb1a,entity-bbdff5ce8d57140e,entity-fafa509f976262cf -->
- **Zero-daemon architecture (`0 B` idle footprint):** Every container runs as a self-contained microVM process with no background daemon.
- **Fast cold boot (~100 ms):** Minimal ARM64 microVM startup directly on macOS `Hypervisor.framework` (`hv_vm_*`, `hv_vcpu_*`, `hv_gic_*`) paired with a tiny static Linux ARM64 guest `/init`.
- **Pure-Odin VMM and guest `/init`:** Host VMM, VirtIO devices, user-space network stack, OCI client, and `ext2` builder live in `src/`; the freestanding no-CRT Linux ARM64 PID 1 `/init` in `guest/` is cross-compiled from Odin with zero libc and zero heap allocations.
- **OCI Registry v2 & local image store:** Pulls `linux/arm64` images directly (`dokar pull` or automatic `--pull missing|always|never` on `run`) into a content-addressed store and materializes cached `ext2` rootfs images.
- **APFS CoW rootfs isolation & restartable containers:** Clones the rootfs per container via APFS `clonefile` CoW (with automatic `overlayfs` + `tmpfs` fallback), leaving base images immutable; `--rm` containers auto-delete their clone on exit while non-`--rm` containers retain their CoW rootfs for `dokar start` / `dokar restart` until `dokar rm` or `prune`.
- **VirtIO I/O & user-space NAT:** VirtIO-Blk rootfs, VirtIO-FS host directory/single-file bind mounts and named/anonymous volumes (`-v`, `--mount`, `dokar volume`), and VirtIO-Net with an in-process IPv4 user-space NAT stack (`10.0.2.15/24`, gateway `10.0.2.2`, `host.docker.internal` / `host.dokar.internal` DNS synthesis, macOS `scutil --dns` VPN/split-DNS discovery, and TCP/UDP port forwarding via `-p` with ephemeral ports and explicit bind IPs).
- **Drop-in Docker CLI & native macOS app:** Supports familiar container workflows, an optional `docker` CLI symlink shim, and a native macOS GUI (`Dokar.app`) in `desktop/`.

## Requirements

<!-- dowel:claim key=readme-requirements-and-install kind=derived_fact supports=entity-4e2b9c3353f2a22f,entity-59c00905373921b6,entity-8d78cc4bf581423f,entity-1b1da42ab888764c -->
- **Host:** Apple Silicon Mac (`darwin/arm64`) running macOS 13+ with Xcode Command Line Tools (`codesign`)
- **Odin:** `brew install odin`
- **LLVM `ld.lld`:** `brew install lld` (for cross-linking the static ARM64 Linux guest `/init`; auto-discovered in `PATH` and standard Homebrew `lld` paths)
- **Go 1.27+:** Required only for building `Dokar.app` (not needed with `--cli-only` / `make install-cli`)
- **`curl` and `tar`:** Used by the installer to fetch the Alpine ARM64 guest kernel (and optional `--with-alpine` local rootfs)

## Installation

All install targets build out-of-tree in a temporary directory and never leave artifacts inside the repository.

**Full install (`Dokar.app` + `dokar` CLI):**

```sh
make install
# or: sh scripts/install.sh
```

This builds a lean, self-contained `~/Applications/Dokar.app` (GUI, Hypervisor-entitled `dokar` CLI, and guest kernel/initramfs) and symlinks `~/.local/bin/dokar` into the bundle. Container images pull on demand via OCI.

**CLI-only install (no Go / `Dokar.app` required):**

```sh
make install-cli
# or: sh scripts/install.sh --cli-only
```

Installs `~/.local/bin/dokar` and places guest assets in `$DOKAR_HOME` (default `~/.local/share/dokar`).

**Optional `docker` CLI shim (`~/.local/bin/docker -> dokar`):**

```sh
make install-docker-shim
# or: sh scripts/install.sh --docker-shim
```

Ensure `~/.local/bin` is on your `PATH`. To uninstall, run `make uninstall` (or `make uninstall-app` / `make uninstall-docker-shim`).

## Quick Start

```sh
# Run a one-off command in an ephemeral Alpine microVM
dokar run --rm alpine echo hi

# Interactive shell
dokar run --rm -it alpine

# Pull and run an OCI image
dokar pull busybox:1.37
dokar run --rm busybox:1.37 uname -a

# Bind-mount a host directory and set working directory
dokar run --rm -v "$PWD":/workspace -w /workspace alpine ls -la

# Run detached with multiple vCPUs and loopback TCP port forwarding
dokar run -d --name web --cpus 2 -p 8080:80 alpine httpd -f -p 80
dokar ps
dokar logs -f web
dokar exec -it web /bin/sh
dokar stop web && dokar rm web
```

<!-- dowel:claim key=readme-cli-subcommands kind=derived_fact supports=entity-c4c6056d283a213b,entity-6955f39fc2475522,entity-2073e18da276c64b,entity-4acf268e3130bf2b,entity-8f12b96f069abdb3,entity-dad1028202ac3ac8,entity-9a7ed24c7825a780 relies=behavior tests=entity-daec900fdcd4d620,entity-a867329511b6ea9e -->
Supported subcommands: `run`, `start`, `restart`, `pull`, `images`, `image <ls|rm|inspect|prune>`, `rmi`, `ps`, `exec`, `logs`, `wait`, `rm`, `stop`, `kill`, `inspect`, `container <ls|ps|start|restart|exec|logs|wait|rm|stop|kill|inspect|prune>`, `volume <create|ls|inspect|rm|prune>`, `system <prune|info>`, `version`, and `info` (run `dokar --help` for full flags and low-level `boot` / `mkrootfs` / `pack-initrd` helpers).

## Repository Layout

```text
.
├── src/          # Pure-Odin VMM, Hypervisor.framework bindings, VirtIO, user-space NAT, ext2, OCI, CLI
├── guest/        # Freestanding pure-Odin Linux ARM64 PID 1 /init (no CRT, zero heap allocations)
├── desktop/      # Native macOS desktop app (Dokar.app, Go + MyGo UI)
├── scripts/      # Out-of-tree installer and Alpine ARM64 kernel/rootfs fetch scripts
├── packaging/    # macOS Hypervisor.framework entitlements.plist
├── Makefile      # Build, test, initramfs, and install targets
├── LICENSE       # MIT License
└── README.md
```

## Development & Testing

```sh
make build         # Compile build/dokar and ad-hoc sign with packaging/entitlements.plist
make test          # Run all Odin package tests (0 failures, 0 leaks)
make test-desktop  # Run all Go desktop tests
make clean         # Remove build/ (use make clean-all to also remove .cache/)
```

Prefer `make install` / `scripts/install.sh` for day-to-day local installation so the repository working tree stays free of build and cache artifacts.

## Current Scope

<!-- dowel:claim key=readme-current-scope kind=derived_fact supports=entity-c4c6056d283a213b,entity-1f99d61648b9e4be,entity-4acf268e3130bf2b,entity-8f12b96f069abdb3,entity-dad1028202ac3ac8,entity-9a7ed24c7825a780,entity-ef9b16a91a0b589d relies=behavior tests=entity-a2ebf3da8283f9b8,entity-0e0f43a7e09aca7e -->
- **Platform:** Apple Silicon macOS (`darwin/arm64`) host and `linux/arm64` images only (no `linux/amd64` / Rosetta 2 translation, and no Intel Mac, Linux, or Windows hosts).
- **Networking:** IPv4 user-space NAT (`10.0.2.15/24`, gateway `10.0.2.2`, `host.docker.internal` / `host.dokar.internal`, macOS `scutil --dns` upstream discovery) and TCP/UDP port publishing (`-p`); no IPv6 or custom container-to-container networks yet.
- **CLI parity:** Focused on container execution, volumes, lifecycle (`start`/`restart`), and cleanup (`container`/`image`/`volume`/`system prune`); `build` / `buildx`, `compose`, `push`, `network`, and `system df` are not implemented yet.
- **Resources & lifecycle:** Static guest RAM (minimum `32 MiB`, default `128 MiB`) and `1..16` vCPUs per microVM; non-`--rm` containers persist APFS CoW rootfs for `start`/`restart` (containers on `overlayfs` fallback reset their upper layer on restart).

## License

Licensed under the [MIT License](LICENSE).
