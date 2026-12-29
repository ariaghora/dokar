#!/bin/sh
set -eu

# Out-of-tree installer/uninstaller for dokar.
# Builds dokar (including the thin Virtualization.framework Rosetta 2 bridge),
# signs it with Hypervisor.framework and Virtualization.framework entitlements,
# cross-compiles the static ARM64 Linux /init binary, packs initramfs.cpio, and
# prepares the ARM64 guest kernel without modifying any files inside the repo.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)"

strip_trailing_slashes() {
    p="$1"
    while [ "${#p}" -gt 1 ] && [ "${p%/}" != "${p}" ]; do
        p="${p%/}"
    done
    printf '%s' "${p}"
}

print_help() {
    cat <<'EOF'
Usage: scripts/install.sh [options]

Build and install Dokar out-of-tree without writing into the repository.
By default, builds a self-contained Dokar.app bundle (GUI + signed dokar CLI +
guest runtime: kernel Image + initramfs.cpio + modules) in ${APP_DIR} and
symlinks ${BIN_DIR}/dokar into the bundle. Container images pull on demand via
OCI (`dokar run alpine` / `dokar pull`).

Options:
  --bin-dir <dir>    Install directory for the dokar CLI symlink/binary
                     (default: ${DOKAR_BIN_DIR:-$HOME/.local/bin})
  --data-dir <dir>   Runtime data directory ($DOKAR_HOME); also stores guest
                     assets in --cli-only mode
                     (default: ${DOKAR_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/dokar})
  --skip-kernel      Skip downloading the Alpine ARM64 Linux kernel Image
  --build-kernel     Build (or reuse cached) custom stripped monolithic ARM64 Linux kernel
                     via scripts/build-kernel.sh (zero .ko modules, <50 ms cold boot)
  --force-kernel     Re-download the Alpine guest kernel (or force rebuild with --build-kernel)
  --kernel-cache-dir <dir>
                     Out-of-tree cache directory for the custom monolithic kernel
                     (default: ${DOKAR_KERNEL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/dokar/kernel})
  --with-alpine      Also fetch & build optional local alpine.img ext2 rootfs (~64 MiB)
  --skip-rootfs      Skip building optional alpine.img (default; images pull via OCI)
  --force-rootfs     Rebuild optional local alpine.img (implies --with-alpine)
  --docker-shim      Install a ${BIN_DIR}/docker -> dokar drop-in symlink
                     (refuses to overwrite a non-dokar docker unless --force)
  --force, --force-docker-shim
                     Overwrite an existing docker binary/symlink when installing --docker-shim
  --uninstall-docker-shim Remove ${BIN_DIR}/docker only if it is a dokar-managed symlink
  --app              Build and bundle self-contained Dokar.app in ${APP_DIR} (default)
  --cli-only         Install standalone dokar CLI + guest assets in ${DATA_DIR}
                     without building Dokar.app (useful for headless/CI setups)
  --app-dir <dir>    Install directory for Dokar.app
                     (default: ${DOKAR_APP_DIR:-$HOME/Applications})
  --uninstall-app    Remove installed ${APP_DIR}/Dokar.app
  --uninstall        Remove installed dokar binary and dokar-managed data files
  -h, --help         Show this help message
EOF
}

# Defaults (overridable via env vars or CLI flags)
BIN_DIR="${DOKAR_BIN_DIR-${HOME}/.local/bin}"
APP_DIR="${DOKAR_APP_DIR-${HOME}/Applications}"
if [ -n "${DOKAR_HOME:-}" ]; then
    DATA_DIR="${DOKAR_HOME}"
elif [ -n "${XDG_DATA_HOME:-}" ]; then
    DATA_DIR="$(strip_trailing_slashes "${XDG_DATA_HOME}")/dokar"
else
    DATA_DIR="${HOME}/.local/share/dokar"
fi
if [ -n "${DOKAR_KERNEL_CACHE:-}" ]; then
    KERNEL_CACHE_DIR="${DOKAR_KERNEL_CACHE}"
elif [ -n "${XDG_CACHE_HOME:-}" ]; then
    KERNEL_CACHE_DIR="$(strip_trailing_slashes "${XDG_CACHE_HOME}")/dokar/kernel"
else
    KERNEL_CACHE_DIR="${HOME}/.cache/dokar/kernel"
fi

SKIP_KERNEL=0
BUILD_KERNEL=0
FORCE_KERNEL=0
WITH_ALPINE=0
FORCE_ROOTFS=0
DOCKER_SHIM=0
FORCE_DOCKER_SHIM=0
UNINSTALL_DOCKER_SHIM=0
BUILD_APP=1
UNINSTALL_APP=0
UNINSTALL=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --bin-dir)
            if [ "$#" -lt 2 ]; then
                echo "error: --bin-dir requires a directory path" >&2
                exit 2
            fi
            BIN_DIR="$2"
            shift 2
            ;;
        --bin-dir=*)
            BIN_DIR="${1#--bin-dir=}"
            shift
            ;;
        --data-dir)
            if [ "$#" -lt 2 ]; then
                echo "error: --data-dir requires a directory path" >&2
                exit 2
            fi
            DATA_DIR="$2"
            shift 2
            ;;
        --data-dir=*)
            DATA_DIR="${1#--data-dir=}"
            shift
            ;;
        --skip-kernel)
            SKIP_KERNEL=1
            shift
            ;;
        --build-kernel)
            BUILD_KERNEL=1
            shift
            ;;
        --force-kernel)
            FORCE_KERNEL=1
            shift
            ;;
        --kernel-cache-dir)
            if [ "$#" -lt 2 ]; then
                echo "error: --kernel-cache-dir requires a directory path" >&2
                exit 2
            fi
            KERNEL_CACHE_DIR="$2"
            shift 2
            ;;
        --kernel-cache-dir=*)
            KERNEL_CACHE_DIR="${1#--kernel-cache-dir=}"
            shift
            ;;
        --with-alpine)
            WITH_ALPINE=1
            shift
            ;;
        --skip-rootfs)
            WITH_ALPINE=0
            shift
            ;;
        --force-rootfs)
            WITH_ALPINE=1
            FORCE_ROOTFS=1
            shift
            ;;
        --docker-shim)
            DOCKER_SHIM=1
            shift
            ;;
        --force)
            FORCE_DOCKER_SHIM=1
            shift
            ;;
        --force-docker-shim)
            DOCKER_SHIM=1
            FORCE_DOCKER_SHIM=1
            shift
            ;;
        --uninstall-docker-shim)
            UNINSTALL_DOCKER_SHIM=1
            shift
            ;;
        --app)
            BUILD_APP=1
            shift
            ;;
        --cli-only)
            BUILD_APP=0
            shift
            ;;
        --app-dir)
            if [ "$#" -lt 2 ]; then
                echo "error: --app-dir requires a directory path" >&2
                exit 2
            fi
            APP_DIR="$2"
            shift 2
            ;;
        --app-dir=*)
            APP_DIR="${1#--app-dir=}"
            shift
            ;;
        --uninstall-app)
            UNINSTALL_APP=1
            shift
            ;;
        --uninstall)
            UNINSTALL=1
            shift
            ;;
        -h|--help)
            print_help
            exit 0
            ;;
        *)
            echo "error: unknown option '$1'" >&2
            echo "Run '$0 --help' for usage." >&2
            exit 2
            ;;
    esac
done

validate_target_dir() {
    opt_name="$1"
    dir_val="$2"
    if [ -z "${dir_val}" ]; then
        echo "error: ${opt_name} cannot be empty" >&2
        exit 2
    fi
    case "${dir_val}" in
        -*)
            echo "error: ${opt_name} cannot start with '-': ${dir_val}" >&2
            exit 2
            ;;
        .|..|../*|*/..|*/../*)
            echo "error: ${opt_name} contains unsafe path component: ${dir_val}" >&2
            exit 2
            ;;
    esac
    stripped="$(strip_trailing_slashes "${dir_val}")"
    if [ -z "${stripped}" ] || [ "${stripped}" = "/" ]; then
        echo "error: ${opt_name} cannot resolve to '/': ${dir_val}" >&2
        exit 2
    fi
}

assert_dokar_app_path() {
    p="$1"
    case "${p}" in
        ""|"/"|"/Dokar.app"|-*|*/Dokar.app/*)
            echo "error: refusing unsafe Dokar.app target path: ${p}" >&2
            exit 2
            ;;
        */Dokar.app) ;;
        *)
            echo "error: refusing unexpected Dokar.app target path: ${p}" >&2
            exit 2
            ;;
    esac
}

validate_target_dir "--bin-dir" "${BIN_DIR}"
validate_target_dir "--data-dir" "${DATA_DIR}"
validate_target_dir "--app-dir" "${APP_DIR}"
validate_target_dir "--kernel-cache-dir" "${KERNEL_CACHE_DIR}"

BIN_DIR="$(strip_trailing_slashes "${BIN_DIR}")"
DATA_DIR="$(strip_trailing_slashes "${DATA_DIR}")"
APP_DIR="$(strip_trailing_slashes "${APP_DIR}")"
KERNEL_CACHE_DIR="$(strip_trailing_slashes "${KERNEL_CACHE_DIR}")"

HOME_NORM="$(strip_trailing_slashes "${HOME:-}")"
if [ -n "${HOME_NORM}" ] && [ "${DATA_DIR}" = "${HOME_NORM}" ]; then
    echo "error: --data-dir cannot be HOME (${HOME_NORM})" >&2
    exit 2
fi

is_monolithic_kernel_dir() {
    kdir="$1"
    [ -f "${kdir}/Image" ] && [ -f "${kdir}/kernel.version" ] || return 1
    case "$(cat "${kdir}/kernel.version" 2>/dev/null || true)" in
        dokar-monolithic-*) return 0 ;;
    esac
    return 1
}

expected_kernel_cfg_hash() {
    if [ -f "${REPO_ROOT}/kernel/dokar_arm64.config" ] && command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "${REPO_ROOT}/kernel/dokar_arm64.config" | awk '{print substr($1, 1, 8)}'
    fi
}

is_matching_monolithic_kernel_dir() {
    kdir="$1"
    cfg_hash="$2"
    [ -n "${cfg_hash}" ] && [ -f "${kdir}/Image" ] && [ -f "${kdir}/kernel.version" ] || return 1
    case "$(cat "${kdir}/kernel.version" 2>/dev/null || true)" in
        dokar-monolithic-*-"${cfg_hash}") return 0 ;;
    esac
    return 1
}

verify_dokar_entitlements() {
    bin_path="$1"
    ent_xml="$(codesign -d --entitlements :- "${bin_path}" 2>/dev/null || true)"
    case "${ent_xml}" in
        *com.apple.security.hypervisor*) ;;
        *)
            echo "error: com.apple.security.hypervisor entitlement missing on ${bin_path}" >&2
            exit 1
            ;;
    esac
    case "${ent_xml}" in
        *com.apple.security.virtualization*) ;;
        *)
            echo "error: com.apple.security.virtualization entitlement missing on ${bin_path}" >&2
            exit 1
            ;;
    esac
}

is_dokar_docker_shim() {
    shim_path="$1"
    if [ ! -L "${shim_path}" ]; then
        return 1
    fi
    target="$(readlink "${shim_path}")"
    case "${target}" in
        dokar|./dokar|"${BIN_DIR}/dokar"|*/Dokar.app/Contents/Helpers/dokar|*/Dokar.app/Contents/MacOS/dokar)
            return 0
            ;;
    esac
    return 1
}

# -----------------------------------------------------------------------------
# Uninstall docker shim only (no build tools required)
# -----------------------------------------------------------------------------
if [ "${UNINSTALL_DOCKER_SHIM}" -eq 1 ] && [ "${UNINSTALL}" -eq 0 ]; then
    shim_path="${BIN_DIR}/docker"
    if [ ! -e "${shim_path}" ] && [ ! -L "${shim_path}" ]; then
        echo "No docker shim installed at ${shim_path}."
        exit 0
    fi
    if is_dokar_docker_shim "${shim_path}"; then
        rm -f "${shim_path}"
        echo "Removed dokar docker shim: ${shim_path}"
        exit 0
    fi
    echo "error: refusing to remove '${shim_path}' because it is not a dokar-managed symlink" >&2
    exit 1
fi

# -----------------------------------------------------------------------------
# Uninstall Dokar.app only (no build tools required)
# -----------------------------------------------------------------------------
if [ "${UNINSTALL_APP}" -eq 1 ] && [ "${UNINSTALL}" -eq 0 ]; then
    app_path="${APP_DIR}/Dokar.app"
    assert_dokar_app_path "${app_path}"
    removed_any=0
    if [ -e "${app_path}" ] || [ -L "${app_path}" ]; then
        rm -rf -- "${app_path:?}"
        echo "Removed: ${app_path}"
        removed_any=1
    fi
    if [ -L "${BIN_DIR}/dokar" ]; then
        cli_target="$(readlink "${BIN_DIR}/dokar")"
        case "${cli_target}" in
            "${app_path}/Contents/Helpers/dokar"|*/Dokar.app/Contents/Helpers/dokar)
                rm -f "${BIN_DIR}/dokar"
                echo "Removed bundle CLI symlink: ${BIN_DIR}/dokar"
                removed_any=1
                ;;
        esac
    fi
    if [ "${removed_any}" -eq 0 ]; then
        echo "No Dokar.app installed at ${app_path}."
    fi
    exit 0
fi

# -----------------------------------------------------------------------------
# Uninstall mode (no build tools required)
# -----------------------------------------------------------------------------
if [ "${UNINSTALL}" -eq 1 ]; then
    removed=0

    app_path="${APP_DIR}/Dokar.app"
    assert_dokar_app_path "${app_path}"
    if [ -e "${app_path}" ] || [ -L "${app_path}" ]; then
        rm -rf -- "${app_path:?}"
        echo "Removed: ${app_path}"
        removed=1
    fi

    if is_dokar_docker_shim "${BIN_DIR}/docker"; then
        rm -f "${BIN_DIR}/docker"
        echo "Removed dokar docker shim: ${BIN_DIR}/docker"
        removed=1
    fi

    if [ -e "${BIN_DIR}/dokar" ] || [ -L "${BIN_DIR}/dokar" ]; then
        rm -f "${BIN_DIR}/dokar"
        echo "Removed: ${BIN_DIR}/dokar"
        removed=1
    fi

    for managed in Image initramfs.cpio kernel.version alpine.img rootfs.version; do
        target="${DATA_DIR}/${managed}"
        if [ -e "${target}" ] || [ -L "${target}" ]; then
            rm -f "${target}"
            echo "Removed: ${target}"
            removed=1
        fi
    done

    if [ -d "${DATA_DIR}/modules" ]; then
        rm -rf "${DATA_DIR}/modules"
        echo "Removed: ${DATA_DIR}/modules"
        removed=1
    fi

    if [ -d "${DATA_DIR}/run" ]; then
        rm -rf "${DATA_DIR}/run"
        echo "Removed: ${DATA_DIR}/run"
        removed=1
    fi

    if [ -d "${DATA_DIR}" ]; then
        if rmdir "${DATA_DIR}" 2>/dev/null; then
            echo "Removed empty directory: ${DATA_DIR}"
            removed=1
        fi
    fi

    if [ "${removed}" -eq 0 ]; then
        echo "Nothing to uninstall in ${BIN_DIR} or ${DATA_DIR}."
    else
        echo "Uninstall complete."
    fi
    exit 0
fi

# -----------------------------------------------------------------------------
# Up-front docker-shim safety check (fail fast before building)
# -----------------------------------------------------------------------------
if [ "${DOCKER_SHIM}" -eq 1 ]; then
    shim_path="${BIN_DIR}/docker"
    if [ -e "${shim_path}" ] || [ -L "${shim_path}" ]; then
        if ! is_dokar_docker_shim "${shim_path}" && [ "${FORCE_DOCKER_SHIM}" -eq 0 ]; then
            echo "error: '${shim_path}' already exists and is not managed by dokar" >&2
            echo "  hint: pass '--force' (or '--force-docker-shim') to replace it, or omit '--docker-shim'" >&2
            exit 1
        fi
    fi
fi

# -----------------------------------------------------------------------------
# Up-front tool checks
# -----------------------------------------------------------------------------
missing=0

check_tool() {
    tool="$1"
    hint="$2"
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "error: required tool '${tool}' not found in PATH (${hint})" >&2
        missing=1
    fi
}

find_ld_lld() {
    if [ -n "${LD_LLD:-}" ] && [ -x "${LD_LLD}" ]; then
        printf '%s' "${LD_LLD}"
        return 0
    fi
    if command -v ld.lld >/dev/null 2>&1; then
        command -v ld.lld
        return 0
    fi
    for cand in \
        /opt/homebrew/bin/ld.lld \
        /opt/homebrew/opt/lld/bin/ld.lld \
        /opt/homebrew/opt/lld@*/bin/ld.lld \
        /usr/local/bin/ld.lld \
        /usr/local/opt/lld/bin/ld.lld \
        /usr/local/opt/lld@*/bin/ld.lld
    do
        if [ -x "${cand}" ]; then
            printf '%s' "${cand}"
            return 0
        fi
    done
    return 1
}

check_tool odin     "install via Homebrew: brew install odin"
check_tool clang    "requires macOS Xcode Command Line Tools: xcode-select --install"
check_tool codesign "requires macOS Xcode Command Line Tools: xcode-select --install"

LD_LLD_BIN="$(find_ld_lld || true)"
if [ -z "${LD_LLD_BIN}" ]; then
    echo "error: required tool 'ld.lld' not found in PATH or Homebrew lld paths (needed to link the static ARM64 Linux guest /init; install via Homebrew: brew install lld)" >&2
    missing=1
fi

if [ "${SKIP_KERNEL}" -eq 0 ] || [ "${WITH_ALPINE}" -eq 1 ]; then
    check_tool curl "needed to download the Alpine Linux ARM64 kernel, or pass --skip-kernel"
    check_tool tar  "needed to extract the Alpine Linux ARM64 kernel, or pass --skip-kernel"
fi

if [ "${BUILD_APP}" -eq 1 ]; then
    check_tool go "needed to build Dokar.app (or pass --cli-only); install Go 1.27+"
    check_tool python3 "needed to read mygo-plugin.json for Dokar.app (or pass --cli-only)"
    check_tool otool "requires macOS Xcode Command Line Tools: xcode-select --install"
    check_tool plutil "requires macOS Xcode Command Line Tools: xcode-select --install"
    check_tool shasum "requires macOS standard tools"
    check_tool curl "needed to fetch libghostty-vt for Dokar.app (or pass --cli-only)"
fi

if [ "${missing}" -ne 0 ]; then
    exit 1
fi

# -----------------------------------------------------------------------------
# Temp workspace & atomic staging cleanup
# -----------------------------------------------------------------------------
TMP_WORK="$(mktemp -d "$(strip_trailing_slashes "${TMPDIR:-/tmp}")/dokar-install.XXXXXX")"
BIN_STAGE=""
INITRD_STAGE=""
TERMINAL_STAGE=""
APP_STAGE_DIR=""
LINK_STAGE_DIR=""
SHIM_STAGE_DIR=""

cleanup() {
    if [ -n "${TMP_WORK}" ] && [ -d "${TMP_WORK}" ]; then
        rm -rf -- "${TMP_WORK}"
    fi
    if [ -n "${BIN_STAGE}" ] && [ -e "${BIN_STAGE}" ]; then
        rm -f -- "${BIN_STAGE}"
    fi
    if [ -n "${INITRD_STAGE}" ] && [ -e "${INITRD_STAGE}" ]; then
        rm -f -- "${INITRD_STAGE}"
    fi
    if [ -n "${TERMINAL_STAGE}" ] && [ -e "${TERMINAL_STAGE}" ]; then
        rm -f -- "${TERMINAL_STAGE}"
    fi
    if [ -n "${APP_STAGE_DIR}" ] && [ -d "${APP_STAGE_DIR}" ]; then
        rm -rf -- "${APP_STAGE_DIR}"
    fi
    if [ -n "${LINK_STAGE_DIR}" ] && [ -d "${LINK_STAGE_DIR}" ]; then
        rm -rf -- "${LINK_STAGE_DIR}"
    fi
    if [ -n "${SHIM_STAGE_DIR}" ] && [ -d "${SHIM_STAGE_DIR}" ]; then
        rm -rf -- "${SHIM_STAGE_DIR}"
    fi
}
trap cleanup EXIT INT TERM

# -----------------------------------------------------------------------------
# 1. Build and codesign Odin dokar CLI binary in temp workspace
# -----------------------------------------------------------------------------
MIN_MACOS="${DOKAR_MIN_MACOS:-15.0}"
echo "Compiling Virtualization.framework Rosetta 2 bridge (src/vz/vz_bridge.m)..."
clang -fobjc-arc -O2 -mmacosx-version-min="${MIN_MACOS}" \
    -c "${REPO_ROOT}/src/vz/vz_bridge.m" \
    -o "${TMP_WORK}/vz_bridge.o"

echo "Building dokar (minimum macOS ${MIN_MACOS})..."
odin build "${REPO_ROOT}/src" -out:"${TMP_WORK}/dokar-cli" -o:speed \
    -minimum-os-version:"${MIN_MACOS}" \
    -extra-linker-flags:"${TMP_WORK}/vz_bridge.o -framework Virtualization -framework Foundation"
chmod 755 "${TMP_WORK}/dokar-cli"

echo "Signing dokar with Hypervisor.framework + Virtualization.framework entitlements..."
codesign --entitlements "${REPO_ROOT}/packaging/entitlements.plist" --force -s - "${TMP_WORK}/dokar-cli"
codesign --verify "${TMP_WORK}/dokar-cli"
verify_dokar_entitlements "${TMP_WORK}/dokar-cli"

if [ "${BUILD_APP}" -eq 0 ]; then
    # Standalone CLI mode (--cli-only): atomically install binary into ${BIN_DIR}/dokar
    mkdir -p "${BIN_DIR}"
    BIN_STAGE="$(mktemp "${BIN_DIR}/.dokar.tmp.XXXXXX")"
    cp "${TMP_WORK}/dokar-cli" "${BIN_STAGE}"
    chmod 755 "${BIN_STAGE}"
    codesign --entitlements "${REPO_ROOT}/packaging/entitlements.plist" --force -s - "${BIN_STAGE}"
    codesign --verify "${BIN_STAGE}"
    verify_dokar_entitlements "${BIN_STAGE}"

    # Atomic rename replaces the inode so macOS Apple Silicon AMFI/vnode codesign
    # cache never holds a stale signature for an overwritten executable.
    mv -f "${BIN_STAGE}" "${BIN_DIR}/dokar"
    BIN_STAGE=""
    WORK_CLI="${BIN_DIR}/dokar"
    ASSET_DIR="${DATA_DIR}"
    mkdir -p "${ASSET_DIR}"
else
    # Default all-in-one Dokar.app mode: stage guest assets in TMP_WORK (reusing
    # existing cached assets from Dokar.app or DATA_DIR so re-installs stay fast)
    # without duplicating guest runtime assets into ${DATA_DIR}.
    WORK_CLI="${TMP_WORK}/dokar-cli"
    ASSET_DIR="${TMP_WORK}/guest"
    mkdir -p "${ASSET_DIR}"

    existing_bundle_guest="${APP_DIR}/Dokar.app/Contents/Resources/guest"

    if [ "${WITH_ALPINE}" -eq 1 ] && [ "${FORCE_ROOTFS}" -eq 0 ]; then
        rootfs_cache_src=""
        if [ -f "${existing_bundle_guest}/alpine.img" ]; then
            rootfs_cache_src="${existing_bundle_guest}"
        elif [ -f "${DATA_DIR}/alpine.img" ]; then
            rootfs_cache_src="${DATA_DIR}"
        fi
        if [ -n "${rootfs_cache_src}" ]; then
            cp -p "${rootfs_cache_src}/alpine.img" "${ASSET_DIR}/alpine.img"
            if [ -f "${rootfs_cache_src}/rootfs.version" ]; then
                cp -p "${rootfs_cache_src}/rootfs.version" "${ASSET_DIR}/rootfs.version"
            fi
        fi
    fi
fi

# -----------------------------------------------------------------------------
# 2. Prepare guest ARM64 Linux kernel (reuse cached custom monolithic kernel if
#    present, build on --build-kernel, or fall back to Alpine linux-virt)
# -----------------------------------------------------------------------------
if [ "${SKIP_KERNEL}" -eq 1 ]; then
    echo "Skipping guest kernel fetch (--skip-kernel)."
elif [ "${BUILD_KERNEL}" -eq 1 ]; then
    if [ "${FORCE_KERNEL}" -eq 1 ]; then
        FORCE_BUILD=1 KERNEL_CACHE_DIR="${KERNEL_CACHE_DIR}" sh "${REPO_ROOT}/scripts/build-kernel.sh" "${ASSET_DIR}"
    else
        KERNEL_CACHE_DIR="${KERNEL_CACHE_DIR}" sh "${REPO_ROOT}/scripts/build-kernel.sh" "${ASSET_DIR}"
    fi
elif [ "${FORCE_KERNEL}" -eq 1 ]; then
    FORCE_FETCH=1 sh "${REPO_ROOT}/scripts/fetch-kernel.sh" "${ASSET_DIR}"
else
    existing_bundle_guest="${APP_DIR}/Dokar.app/Contents/Resources/guest"
    expected_cfg_hash="$(expected_kernel_cfg_hash || true)"
    mono_src=""
    mono_stale=0
    if [ -n "${expected_cfg_hash}" ]; then
        for cand in "${KERNEL_CACHE_DIR}" "${ASSET_DIR}" "${existing_bundle_guest}" "${DATA_DIR}" "${REPO_ROOT}/.cache"; do
            if is_matching_monolithic_kernel_dir "${cand}" "${expected_cfg_hash}"; then
                mono_src="${cand}"
                break
            fi
        done
    fi
    if [ -z "${mono_src}" ]; then
        for cand in "${KERNEL_CACHE_DIR}" "${ASSET_DIR}" "${existing_bundle_guest}" "${DATA_DIR}" "${REPO_ROOT}/.cache"; do
            if is_monolithic_kernel_dir "${cand}"; then
                mono_src="${cand}"
                mono_stale=1
                break
            fi
        done
    fi

    if [ -n "${mono_src}" ]; then
        if [ "${mono_src}" != "${ASSET_DIR}" ]; then
            cp -p "${mono_src}/Image" "${ASSET_DIR}/Image"
            cp -p "${mono_src}/kernel.version" "${ASSET_DIR}/kernel.version"
        fi
        rm -rf "${ASSET_DIR}/modules"
        echo "Using cached custom monolithic kernel: ${ASSET_DIR}/Image ($(cat "${ASSET_DIR}/kernel.version"), $(wc -c < "${ASSET_DIR}/Image" | tr -d ' ') bytes)"
        if [ "${mono_stale}" -eq 1 ] && [ -n "${expected_cfg_hash}" ]; then
            echo "note: cached monolithic kernel predates current kernel/dokar_arm64.config (${expected_cfg_hash});" >&2
            echo "      run 'sh scripts/install.sh --build-kernel' or 'make kernel-custom' to rebuild with CONFIG_BINFMT_MISC + VirtIO PCI." >&2
        fi
    else
        if [ "${BUILD_APP}" -eq 1 ]; then
            kernel_cache_src=""
            if [ -f "${existing_bundle_guest}/Image" ] && [ -d "${existing_bundle_guest}/modules" ]; then
                kernel_cache_src="${existing_bundle_guest}"
            elif [ -f "${DATA_DIR}/Image" ] && [ -d "${DATA_DIR}/modules" ]; then
                kernel_cache_src="${DATA_DIR}"
            fi
            if [ -n "${kernel_cache_src}" ]; then
                cp -p "${kernel_cache_src}/Image" "${ASSET_DIR}/Image"
                cp -Rp "${kernel_cache_src}/modules" "${ASSET_DIR}/modules"
                if [ -f "${kernel_cache_src}/kernel.version" ]; then
                    cp -p "${kernel_cache_src}/kernel.version" "${ASSET_DIR}/kernel.version"
                fi
            fi
        fi
        sh "${REPO_ROOT}/scripts/fetch-kernel.sh" "${ASSET_DIR}"
    fi
fi

# -----------------------------------------------------------------------------
# 3. Cross-compile pure-Odin static ARM64 Linux /init and pack initramfs.cpio
# -----------------------------------------------------------------------------
echo "Building pure-Odin static ARM64 Linux guest /init..."
odin build "${REPO_ROOT}/guest" \
    -target:linux_arm64 -build-mode:obj \
    -bedrock -no-crt -no-thread-local -default-to-nil-allocator -no-entry-point -no-rtti \
    -o:size -out:"${TMP_WORK}/init.o"
"${LD_LLD_BIN}" -static -s --gc-sections -e _start "${TMP_WORK}/init.o" -o "${TMP_WORK}/init"

echo "Packing initramfs.cpio..."
if is_monolithic_kernel_dir "${ASSET_DIR}"; then
    rm -rf "${ASSET_DIR}/modules"
    "${WORK_CLI}" pack-initrd --init "${TMP_WORK}/init" --out "${TMP_WORK}/initramfs.cpio"
elif [ -d "${ASSET_DIR}/modules" ]; then
    "${WORK_CLI}" pack-initrd --init "${TMP_WORK}/init" --modules-dir "${ASSET_DIR}/modules" --out "${TMP_WORK}/initramfs.cpio"
else
    "${WORK_CLI}" pack-initrd --init "${TMP_WORK}/init" --out "${TMP_WORK}/initramfs.cpio"
fi

INITRD_STAGE="$(mktemp "${ASSET_DIR}/.initramfs.cpio.tmp.XXXXXX")"
cp "${TMP_WORK}/initramfs.cpio" "${INITRD_STAGE}"
chmod 644 "${INITRD_STAGE}"
mv -f "${INITRD_STAGE}" "${ASSET_DIR}/initramfs.cpio"
INITRD_STAGE=""

# -----------------------------------------------------------------------------
# 4. Optional: Fetch & build local Alpine Linux ARM64 ext2 rootfs (--with-alpine)
# -----------------------------------------------------------------------------
if [ "${WITH_ALPINE}" -eq 1 ]; then
    if [ "${FORCE_ROOTFS}" -eq 1 ]; then
        FORCE_FETCH=1 sh "${REPO_ROOT}/scripts/fetch-rootfs.sh" "${ASSET_DIR}" "${WORK_CLI}"
    else
        sh "${REPO_ROOT}/scripts/fetch-rootfs.sh" "${ASSET_DIR}" "${WORK_CLI}"
    fi
fi

# -----------------------------------------------------------------------------
# 5. Build and bundle self-contained Dokar.app out-of-tree (default)
# -----------------------------------------------------------------------------
build_app_bundle() {
    app_identifier="dev.dokar.desktop"
    app_version="$(sed -n 's/^DOKAR_VERSION[[:space:]]*::[[:space:]]*"\([^"]*\)".*/\1/p' "${REPO_ROOT}/src/docker_cli.odin" "${REPO_ROOT}/src/main.odin" 2>/dev/null | head -n 1)"
    if [ -z "${app_version}" ]; then
        echo "error: could not determine DOKAR_VERSION from src/docker_cli.odin" >&2
        exit 1
    fi
    app_build="${DOKAR_BUILD_NUMBER:-}"
    if [ -z "${app_build}" ]; then
        app_build="$(git -C "${REPO_ROOT}" rev-list --count HEAD 2>/dev/null || true)"
    fi
    if [ -z "${app_build}" ]; then
        app_build="1"
    fi
    app_built_on="$(date -u +%Y-%m-%d)"

    echo "Building Dokar.app desktop GUI..."
    GOCACHE="${TMP_WORK}/go-build-cache" \
        go -C "${REPO_ROOT}/desktop" build -trimpath \
        -ldflags="-s -w -X main.dokarRelease=${app_version} -X main.dokarBuiltOn=${app_built_on}" \
        -o "${TMP_WORK}/dokar-gui" ./cmd/dokar-desktop

    app_stage="${TMP_WORK}/Dokar.app"
    mkdir -p "${app_stage}/Contents/MacOS" "${app_stage}/Contents/Helpers" "${app_stage}/Contents/Resources/guest"

    cp "${TMP_WORK}/dokar-gui" "${app_stage}/Contents/MacOS/Dokar"
    chmod 755 "${app_stage}/Contents/MacOS/Dokar"

    # Bundle the Hypervisor + Virtualization entitled Odin dokar CLI inside Contents/Helpers/dokar
    # (kept outside Contents/MacOS/ because macOS APFS is case-insensitive and would collide with Dokar).
    cp "${TMP_WORK}/dokar-cli" "${app_stage}/Contents/Helpers/dokar"
    chmod 755 "${app_stage}/Contents/Helpers/dokar"

    # Bundle SHA-256-verified libghostty-vt into Contents/Resources/ so embedded Terminal works offline
    terminal_plugin="$(cd "${REPO_ROOT}/desktop" && go list -f '{{.Dir}}' github.com/egoist/mygo/plugins/terminal)"
    terminal_meta="$(python3 -I -c 'import json, sys
files = [l["files"]["darwin-arm64"] for l in json.load(open(sys.argv[1]))["libraries"] if l["name"] == "libghostty-vt"]
if len(files) != 1:
    sys.exit("the terminal plugin names %d darwin-arm64 builds of libghostty-vt" % len(files))
print(files[0]["name"], files[0]["sha256"], files[0]["url"])' "${terminal_plugin}/mygo-plugin.json")"
    set -- ${terminal_meta}
    terminal_name="$1"
    terminal_sha="$2"
    terminal_url="$3"
    terminal_cache="${HOME}/Library/Caches/mygo/natives/${terminal_sha}"
    terminal_library="${terminal_cache}/${terminal_name}"
    if [ ! -f "${terminal_library}" ] || [ "$(shasum -a 256 "${terminal_library}" | cut -d' ' -f1)" != "${terminal_sha}" ]; then
        echo "Fetching ${terminal_name} (SHA-256 verified)..."
        mkdir -p "${terminal_cache}"
        TERMINAL_STAGE="$(mktemp "${terminal_cache}/.${terminal_name}.tmp.XXXXXX")"
        curl --fail --silent --show-error --location --output "${TERMINAL_STAGE}" "${terminal_url}"
        if [ "$(shasum -a 256 "${TERMINAL_STAGE}" | cut -d' ' -f1)" != "${terminal_sha}" ]; then
            rm -f -- "${TERMINAL_STAGE}"
            TERMINAL_STAGE=""
            echo "error: ${terminal_url} does not match expected SHA-256 ${terminal_sha}" >&2
            exit 1
        fi
        mv -f -- "${TERMINAL_STAGE}" "${terminal_library}"
        TERMINAL_STAGE=""
    fi
    cp "${terminal_library}" "${app_stage}/Contents/Resources/${terminal_name}"
    chmod 755 "${app_stage}/Contents/Resources/${terminal_name}"
    if [ "$(shasum -a 256 "${app_stage}/Contents/Resources/${terminal_name}" | cut -d' ' -f1)" != "${terminal_sha}" ]; then
        echo "error: bundled ${terminal_name} failed SHA-256 verification" >&2
        exit 1
    fi

    # Dynamically compute LSMinimumSystemVersion from LC_BUILD_VERSION minos across all Mach-O binaries
    app_min_os=""
    for macho in "${app_stage}/Contents/MacOS/Dokar" "${app_stage}/Contents/Helpers/dokar" "${app_stage}/Contents/Resources/${terminal_name}"; do
        needs="$(otool -l "${macho}" | awk '/cmd LC_BUILD_VERSION/ { found = 1 } found && $1 == "minos" { print $2; exit }')"
        if [ -z "${needs}" ]; then
            echo "error: ${macho} names no minimum macOS version (LC_BUILD_VERSION)" >&2
            exit 1
        fi
        app_min_os="$(printf '%s\n%s\n' "${app_min_os}" "${needs}" | sed '/^$/d' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
    done

    # Bundle required guest runtime assets inside Contents/Resources/guest
    # (container images pull on demand via OCI; alpine.img is included only with --with-alpine)
    bundle_assets="Image initramfs.cpio kernel.version"
    if [ "${WITH_ALPINE}" -eq 1 ]; then
        bundle_assets="${bundle_assets} alpine.img rootfs.version"
    fi
    for asset in ${bundle_assets}; do
        if [ -f "${ASSET_DIR}/${asset}" ]; then
            cp "${ASSET_DIR}/${asset}" "${app_stage}/Contents/Resources/guest/${asset}"
            chmod 644 "${app_stage}/Contents/Resources/guest/${asset}"
        fi
    done
    if [ -d "${ASSET_DIR}/modules" ]; then
        cp -Rp "${ASSET_DIR}/modules" "${app_stage}/Contents/Resources/guest/modules"
    fi

    # Generate macOS AppIcon.icns out-of-tree from the compiled binary
    icon_png="${TMP_WORK}/icon-1024.png"
    if "${app_stage}/Contents/MacOS/Dokar" --render-icon "${icon_png}" 2>/dev/null && \
       command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
        iconset="${TMP_WORK}/AppIcon.iconset"
        mkdir -p "${iconset}"
        sips -z 16 16     "${icon_png}" --out "${iconset}/icon_16x16.png"      >/dev/null
        sips -z 32 32     "${icon_png}" --out "${iconset}/icon_16x16@2x.png"   >/dev/null
        sips -z 32 32     "${icon_png}" --out "${iconset}/icon_32x32.png"      >/dev/null
        sips -z 64 64     "${icon_png}" --out "${iconset}/icon_32x32@2x.png"   >/dev/null
        sips -z 128 128   "${icon_png}" --out "${iconset}/icon_128x128.png"    >/dev/null
        sips -z 256 256   "${icon_png}" --out "${iconset}/icon_128x128@2x.png" >/dev/null
        sips -z 256 256   "${icon_png}" --out "${iconset}/icon_256x256.png"    >/dev/null
        sips -z 512 512   "${icon_png}" --out "${iconset}/icon_256x256@2x.png" >/dev/null
        sips -z 512 512   "${icon_png}" --out "${iconset}/icon_512x512.png"    >/dev/null
        cp "${icon_png}" "${iconset}/icon_512x512@2x.png"
        iconutil -c icns "${iconset}" -o "${app_stage}/Contents/Resources/AppIcon.icns"
    fi

    printf 'APPL????' > "${app_stage}/Contents/PkgInfo"
    cat > "${app_stage}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Dokar</string>
    <key>CFBundleExecutable</key>
    <string>Dokar</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${app_identifier}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Dokar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${app_version}</string>
    <key>CFBundleVersion</key>
    <string>${app_build}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key>
    <string>${app_min_os}</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
PLIST
    plutil -lint -s "${app_stage}/Contents/Info.plist"

    # Sign inner-to-outer without --deep so dokar keeps its Hypervisor + Virtualization entitlements.
    codesign --force -s - "${app_stage}/Contents/Resources/${terminal_name}"
    codesign --entitlements "${REPO_ROOT}/packaging/entitlements.plist" --force --identifier "${app_identifier}.cli" -s - "${app_stage}/Contents/Helpers/dokar"
    codesign --force -s - "${app_stage}/Contents/MacOS/Dokar"
    codesign --force -s - "${app_stage}"
    codesign --verify "${app_stage}/Contents/Helpers/dokar"
    verify_dokar_entitlements "${app_stage}/Contents/Helpers/dokar"
    codesign --verify --strict --deep "${app_stage}"

    mkdir -p "${APP_DIR}"
    APP_DIR="$(CDPATH= cd -- "${APP_DIR}" && pwd)"
    validate_target_dir "--app-dir" "${APP_DIR}"
    app_dest="${APP_DIR}/Dokar.app"
    assert_dokar_app_path "${app_dest}"
    APP_STAGE_DIR="$(mktemp -d "${APP_DIR}/.Dokar.app.stage.XXXXXX")"
    app_tmp="${APP_STAGE_DIR}/Dokar.app"
    cp -Rp -- "${app_stage}" "${app_tmp}"
    codesign --verify "${app_tmp}/Contents/Helpers/dokar"
    verify_dokar_entitlements "${app_tmp}/Contents/Helpers/dokar"
    codesign --verify "${app_tmp}"
    rm -rf -- "${app_dest:?}"
    mv -- "${app_tmp}" "${app_dest}"
    rm -rf -- "${APP_STAGE_DIR}"
    APP_STAGE_DIR=""

    # Single source of truth: symlink ${BIN_DIR}/dokar -> Dokar.app/Contents/Helpers/dokar
    mkdir -p "${BIN_DIR}"
    LINK_STAGE_DIR="$(mktemp -d "${BIN_DIR}/.dokar.link.stage.XXXXXX")"
    ln -s -- "${app_dest}/Contents/Helpers/dokar" "${LINK_STAGE_DIR}/dokar"
    mv -f -- "${LINK_STAGE_DIR}/dokar" "${BIN_DIR}/dokar"
    rmdir -- "${LINK_STAGE_DIR}"
    LINK_STAGE_DIR=""

    # Remove stale legacy guest runtime copies from ${DATA_DIR} for every asset
    # now bundled inside Dokar.app/Contents/Resources/guest so upgrades never
    # leave older files shadowing the newly bundled runtime (preserving container
    # state, OCI images, volumes, networks, snapshots, and preferences untouched).
    if [ "${DATA_DIR}" != "${app_dest}/Contents/Resources/guest" ]; then
        for stale_file in Image initramfs.cpio kernel.version; do
            if [ -f "${app_dest}/Contents/Resources/guest/${stale_file}" ] && \
               { [ -e "${DATA_DIR}/${stale_file}" ] || [ -L "${DATA_DIR}/${stale_file}" ]; }; then
                rm -f "${DATA_DIR}/${stale_file}"
                echo "Removed stale guest asset: ${DATA_DIR}/${stale_file} (now bundled in Dokar.app)"
            fi
        done
        if { [ -d "${app_dest}/Contents/Resources/guest/modules" ] || is_monolithic_kernel_dir "${app_dest}/Contents/Resources/guest"; } && \
           { [ -d "${DATA_DIR}/modules" ] || [ -L "${DATA_DIR}/modules" ]; }; then
            rm -rf "${DATA_DIR}/modules"
            echo "Removed stale guest asset: ${DATA_DIR}/modules (now bundled in Dokar.app)"
        fi
        if [ "${WITH_ALPINE}" -eq 1 ]; then
            for stale_rootfs in alpine.img rootfs.version; do
                if [ -f "${app_dest}/Contents/Resources/guest/${stale_rootfs}" ] && \
                   { [ -e "${DATA_DIR}/${stale_rootfs}" ] || [ -L "${DATA_DIR}/${stale_rootfs}" ]; }; then
                    rm -f "${DATA_DIR}/${stale_rootfs}"
                    echo "Removed stale guest asset: ${DATA_DIR}/${stale_rootfs} (now bundled in Dokar.app)"
                fi
            done
        fi
    fi
}

if [ "${BUILD_APP}" -eq 1 ]; then
    build_app_bundle
fi

# -----------------------------------------------------------------------------
# 6. Optional: Install docker CLI shim (${BIN_DIR}/docker -> dokar)
# -----------------------------------------------------------------------------
if [ "${DOCKER_SHIM}" -eq 1 ]; then
    shim_path="${BIN_DIR}/docker"
    SHIM_STAGE_DIR="$(mktemp -d "${BIN_DIR}/.docker.shim.stage.XXXXXX")"
    ln -s dokar "${SHIM_STAGE_DIR}/docker"
    mv -f -- "${SHIM_STAGE_DIR}/docker" "${shim_path}"
    rmdir -- "${SHIM_STAGE_DIR}"
    SHIM_STAGE_DIR=""
    echo "Installed docker shim: ${shim_path} -> dokar"
fi

# -----------------------------------------------------------------------------
# Summary & PATH check
# -----------------------------------------------------------------------------
format_size() {
    bytes="$(wc -c < "$1" | tr -d ' ')"
    awk -v b="${bytes}" 'BEGIN {
        if (b >= 1048576) {
            printf "%.1f MiB, %d bytes", b / 1048576.0, b
        } else if (b >= 1024) {
            printf "%.1f KiB, %d bytes", b / 1024.0, b
        } else {
            printf "%d bytes", b
        }
    }'
}

is_in_path() {
    target="$1"
    rest="${PATH:-}"
    while [ -n "${rest}" ]; do
        case "${rest}" in
            *:*)
                entry="${rest%%:*}"
                rest="${rest#*:}"
                ;;
            *)
                entry="${rest}"
                rest=""
                ;;
        esac
        entry="$(strip_trailing_slashes "${entry}")"
        if [ "${entry}" = "${target}" ]; then
            return 0
        fi
    done
    return 1
}

echo ""
echo "dokar installed:"
if [ "${BUILD_APP}" -eq 1 ] && [ -d "${APP_DIR}/Dokar.app" ]; then
    summary_guest="${APP_DIR}/Dokar.app/Contents/Resources/guest"
    printf '  app:       %s\n' "${APP_DIR}/Dokar.app"
    printf '  cli:       %s -> %s (%s)\n' "${BIN_DIR}/dokar" "$(readlink "${BIN_DIR}/dokar")" "$(format_size "${APP_DIR}/Dokar.app/Contents/Helpers/dokar")"
    if [ -f "${APP_DIR}/Dokar.app/Contents/Resources/libghostty-vt.dylib" ]; then
        printf '  terminal:  %s (%s)\n' "${APP_DIR}/Dokar.app/Contents/Resources/libghostty-vt.dylib" "$(format_size "${APP_DIR}/Dokar.app/Contents/Resources/libghostty-vt.dylib")"
    fi
else
    summary_guest="${DATA_DIR}"
    printf '  binary:    %s (%s)\n' "${BIN_DIR}/dokar" "$(format_size "${BIN_DIR}/dokar")"
fi
if is_dokar_docker_shim "${BIN_DIR}/docker"; then
    printf '  shim:      %s -> dokar\n' "${BIN_DIR}/docker"
fi
if [ -f "${summary_guest}/initramfs.cpio" ]; then
    printf '  initramfs: %s (%s)\n' "${summary_guest}/initramfs.cpio" "$(format_size "${summary_guest}/initramfs.cpio")"
fi
if [ -f "${summary_guest}/Image" ]; then
    if [ -f "${summary_guest}/kernel.version" ]; then
        printf '  kernel:    %s (%s; %s)\n' "${summary_guest}/Image" "$(format_size "${summary_guest}/Image")" "$(cat "${summary_guest}/kernel.version")"
    else
        printf '  kernel:    %s (%s)\n' "${summary_guest}/Image" "$(format_size "${summary_guest}/Image")"
    fi
else
    printf '  kernel:    not installed (skipped)\n'
fi
if [ -f "${summary_guest}/alpine.img" ]; then
    printf '  rootfs:    %s (%s)\n' "${summary_guest}/alpine.img" "$(format_size "${summary_guest}/alpine.img")"
fi
if [ "${BUILD_APP}" -eq 1 ]; then
    printf '  state:     %s (containers, logs, OCI images)\n' "${DATA_DIR}"
fi

BIN_DIR_REAL="$(CDPATH= cd -- "${BIN_DIR}" && pwd)"
if ! is_in_path "${BIN_DIR}" && ! is_in_path "${BIN_DIR_REAL}"; then
    echo ""
    echo "Note: ${BIN_DIR} is not in your PATH. Add it with:"
    printf '  export PATH="%s:$PATH"\n' "${BIN_DIR}"
fi
