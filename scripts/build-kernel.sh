#!/bin/sh
set -eu

# Reproducible out-of-tree builder for dokar's Phase 4 stripped monolithic
# ARM64 Linux kernel (Image).
#
# Dogfoods `dokar` itself inside a disposable ARM64 Alpine container (zero
# macOS Linux cross-toolchain required; also supports DOCKER_BIN=docker).
# All downloads, extraction, and compilation happen strictly out-of-tree
# (in ${KERNEL_CACHE_DIR} and /tmp) so the repository working tree stays clean.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)"

strip_trailing_slashes() {
    p="$1"
    while [ "${#p}" -gt 1 ] && [ "${p%/}" != "${p}" ]; do
        p="${p%/}"
    done
    printf '%s' "${p}"
}

KERNEL_VERSION="${KERNEL_VERSION:-6.12.123}"
DEFAULT_KERNEL_VERSION="6.12.123"
DEFAULT_KERNEL_SHA256="392e4f76ff9c70efabf4dc6d35ed340934b8b8c58e1c02fe8e19c53d842d37d5"
if [ -z "${KERNEL_SHA256:-}" ] && [ "${KERNEL_VERSION}" = "${DEFAULT_KERNEL_VERSION}" ]; then
    KERNEL_SHA256="${DEFAULT_KERNEL_SHA256}"
fi

KERNEL_CONFIG="${KERNEL_CONFIG:-${REPO_ROOT}/kernel/dokar_arm64.config}"
BUILD_IMAGE="${BUILD_IMAGE:-alpine:3.21}"
BUILD_MEM="${BUILD_MEM:-5632m}"
BUILD_TMPFS_SIZE="${BUILD_TMPFS_SIZE:-3584m}"
FORCE_BUILD="${FORCE_BUILD:-0}"

if [ -n "${KERNEL_CACHE_DIR:-}" ]; then
    KERNEL_CACHE_DIR="$(strip_trailing_slashes "${KERNEL_CACHE_DIR}")"
elif [ -n "${DOKAR_KERNEL_CACHE:-}" ]; then
    KERNEL_CACHE_DIR="$(strip_trailing_slashes "${DOKAR_KERNEL_CACHE}")"
elif [ -n "${XDG_CACHE_HOME:-}" ]; then
    KERNEL_CACHE_DIR="$(strip_trailing_slashes "${XDG_CACHE_HOME}")/dokar/kernel"
else
    KERNEL_CACHE_DIR="${HOME}/.cache/dokar/kernel"
fi

OUT_DIR="${1:-${KERNEL_CACHE_DIR}}"
OUT_DIR="$(strip_trailing_slashes "${OUT_DIR}")"

if [ ! -f "${KERNEL_CONFIG}" ]; then
    echo "error: kernel config not found: ${KERNEL_CONFIG}" >&2
    exit 1
fi

if [ -z "${BUILD_CPUS:-}" ]; then
    HOST_CPUS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
    if [ "${HOST_CPUS}" -gt 8 ]; then
        BUILD_CPUS=8
    elif [ "${HOST_CPUS}" -lt 1 ]; then
        BUILD_CPUS=2
    else
        BUILD_CPUS="${HOST_CPUS}"
    fi
fi

CFG_HASH="$(shasum -a 256 "${KERNEL_CONFIG}" | awk '{print substr($1, 1, 8)}')"
MONOLITHIC_VER="dokar-monolithic-${KERNEL_VERSION}-${CFG_HASH}"

mkdir -p "${KERNEL_CACHE_DIR}" "${OUT_DIR}"

install_monolithic_output() {
    src_img="$1"
    src_ver="$2"
    dst_dir="$3"

    mkdir -p "${dst_dir}"
    if [ "${src_img}" != "${dst_dir}/Image" ]; then
        tmp_img="$(mktemp "${dst_dir}/.Image.tmp.XXXXXX")"
        cp "${src_img}" "${tmp_img}"
        chmod 644 "${tmp_img}"
        mv -f "${tmp_img}" "${dst_dir}/Image"
    fi
    tmp_ver="$(mktemp "${dst_dir}/.kernel.version.tmp.XXXXXX")"
    printf '%s\n' "${src_ver}" > "${tmp_ver}"
    chmod 644 "${tmp_ver}"
    mv -f "${tmp_ver}" "${dst_dir}/kernel.version"

    # Monolithic kernel compiles all drivers built-in (=y); remove any stale
    # Alpine .ko modules so pack-initrd never packs unused modules.
    if [ -d "${dst_dir}/modules" ]; then
        rm -rf "${dst_dir}/modules"
    fi
}

# Fast path: reuse cached custom monolithic kernel matching version + config hash
if [ "${FORCE_BUILD}" != "1" ] && \
   [ -f "${KERNEL_CACHE_DIR}/Image" ] && \
   [ -f "${KERNEL_CACHE_DIR}/kernel.version" ] && \
   [ "$(cat "${KERNEL_CACHE_DIR}/kernel.version" 2>/dev/null || true)" = "${MONOLITHIC_VER}" ]; then
    install_monolithic_output "${KERNEL_CACHE_DIR}/Image" "${MONOLITHIC_VER}" "${OUT_DIR}"
    echo "Using cached custom monolithic kernel: ${OUT_DIR}/Image (${MONOLITHIC_VER}, $(wc -c < "${OUT_DIR}/Image" | tr -d ' ') bytes)"
    exit 0
fi

# Locate container runtime (prefer dokar dogfooding; allow DOCKER_BIN override)
resolve_runtime() {
    if [ -n "${DOCKER_BIN:-}" ]; then
        printf '%s' "${DOCKER_BIN}"
        return 0
    fi
    if command -v dokar >/dev/null 2>&1; then
        command -v dokar
        return 0
    fi
    for cand in \
        "${HOME}/.local/bin/dokar" \
        "${HOME}/Applications/Dokar.app/Contents/Helpers/dokar"
    do
        if [ -x "${cand}" ]; then
            printf '%s' "${cand}"
            return 0
        fi
    done
    if command -v docker >/dev/null 2>&1; then
        command -v docker
        return 0
    fi
    return 1
}

RUNTIME_BIN="$(resolve_runtime || true)"
if [ -z "${RUNTIME_BIN}" ]; then
    echo "error: neither 'dokar' nor 'docker' was found to run the ARM64 kernel build container" >&2
    echo "  hint: run 'sh scripts/install.sh' first (or set DOCKER_BIN=/path/to/dokar)" >&2
    exit 1
fi

is_dokar_runtime() {
    case "$(basename "$1")" in
        dokar*) return 0 ;;
    esac
    if "$1" --version 2>/dev/null | grep -qi "dokar"; then
        return 0
    fi
    return 1
}

# Download and verify Linux LTS source tarball out-of-tree
MAJOR_VER="${KERNEL_VERSION%%.*}"
TARBALL_NAME="linux-${KERNEL_VERSION}.tar.xz"
TARBALL_URL="https://cdn.kernel.org/pub/linux/kernel/v${MAJOR_VER}.x/${TARBALL_NAME}"
SRC_CACHE_DIR="${KERNEL_CACHE_DIR}/src"
TARBALL_PATH="${SRC_CACHE_DIR}/${TARBALL_NAME}"
mkdir -p "${SRC_CACHE_DIR}"

verify_sha256() {
    file="$1"
    expected="$2"
    actual="$(shasum -a 256 "${file}" | awk '{print $1}')"
    if [ "${actual}" != "${expected}" ]; then
        echo "error: SHA-256 mismatch for ${file}" >&2
        echo "  expected: ${expected}" >&2
        echo "  actual:   ${actual}" >&2
        return 1
    fi
    return 0
}

if [ ! -f "${TARBALL_PATH}" ]; then
    echo "Downloading ${TARBALL_URL}..."
    tmp_dl="$(mktemp "${SRC_CACHE_DIR}/.${TARBALL_NAME}.tmp.XXXXXX")"
    if ! curl -fSL --progress-bar "${TARBALL_URL}" -o "${tmp_dl}"; then
        rm -f "${tmp_dl}"
        exit 1
    fi
    if [ -n "${KERNEL_SHA256:-}" ]; then
        if ! verify_sha256 "${tmp_dl}" "${KERNEL_SHA256}"; then
            rm -f "${tmp_dl}"
            exit 1
        fi
    fi
    mv -f "${tmp_dl}" "${TARBALL_PATH}"
else
    if [ -n "${KERNEL_SHA256:-}" ]; then
        verify_sha256 "${TARBALL_PATH}" "${KERNEL_SHA256}"
    fi
    echo "Using cached kernel source: ${TARBALL_PATH}"
fi

TMP_WORK="$(mktemp -d "$(strip_trailing_slashes "${TMPDIR:-/tmp}")/dokar-kbuild.XXXXXX")"
trap 'rm -rf "${TMP_WORK}"' EXIT INT TERM

mkdir -p "${TMP_WORK}/cfg" "${TMP_WORK}/out"
cp "${KERNEL_CONFIG}" "${TMP_WORK}/cfg/dokar_arm64.config"

cat > "${TMP_WORK}/cfg/build.sh" <<'EOF'
#!/bin/sh
set -eu

KERNEL_VERSION="$1"
JOBS="$2"
IN_CHROOT="${3:-}"
TARBALL="/src/linux-${KERNEL_VERSION}.tar.xz"

if [ ! -f "${TARBALL}" ]; then
    echo "error: missing kernel tarball ${TARBALL}" >&2
    exit 1
fi

# Alpine OCI rootfs images in dokar are sized tightly (~32 MiB ext2).
# When / has <1 GiB free, stage an ephemeral sysroot on the tmpfs /work
# mount so toolchain packages install cleanly in RAM with zero disk I/O.
if [ "${IN_CHROOT}" != "--in-chroot" ]; then
    ROOT_FREE_KB="$(df -k / | awk 'NR==2 {print $4}')"
    if [ "${ROOT_FREE_KB:-0}" -lt 1048576 ]; then
        echo "[kbuild] Staging ephemeral build sysroot in tmpfs /work/root..."
        mkdir -p /work/root /work/build
        for d in bin etc lib lib64 sbin usr var; do
            if [ -d "/${d}" ]; then
                cp -a "/${d}" "/work/root/${d}"
            fi
        done
        mkdir -p /work/root/dev /work/root/proc /work/root/sys /work/root/tmp /work/root/root \
                 /work/root/work /work/root/src /work/root/cfg /work/root/out
        chmod 1777 /work/root/tmp
        mount -o bind /dev /work/root/dev
        mount -o bind /proc /work/root/proc
        mount -o bind /sys /work/root/sys
        mount -o bind /src /work/root/src
        mount -o bind /cfg /work/root/cfg
        mount -o bind /out /work/root/out
        mount -o bind /work/build /work/root/work
        exec chroot /work/root /bin/sh /cfg/build.sh "${KERNEL_VERSION}" "${JOBS}" --in-chroot
    fi
fi

echo "[kbuild] Installing build toolchain inside ARM64 container..."
if command -v apk >/dev/null 2>&1; then
    apk add --no-cache \
        build-base linux-headers coreutils gzip bc bison flex perl bash diffutils findutils xz tar grep sed gawk >/dev/null
elif command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq --no-install-recommends \
        build-essential bc bison flex perl bash diffutils findutils xz-utils tar grep sed gawk >/dev/null
else
    echo "error: unsupported container package manager (expected apk or apt-get)" >&2
    exit 1
fi

mkdir -p /work/src /work/obj
echo "[kbuild] Extracting linux-${KERNEL_VERSION}.tar.xz into tmpfs /work/src..."
tar -xJf "${TARBALL}" -C /work/src

SRC_DIR="/work/src/linux-${KERNEL_VERSION}"
cd "${SRC_DIR}"

echo "[kbuild] Generating minimal monolithic ARM64 .config (allnoconfig + dokar_arm64.config)..."
make O=/work/obj ARCH=arm64 allnoconfig >/dev/null
bash ./scripts/kconfig/merge_config.sh -m -O /work/obj /work/obj/.config /cfg/dokar_arm64.config >/dev/null
make O=/work/obj ARCH=arm64 olddefconfig >/dev/null

echo "[kbuild] Verifying critical Kconfig invariants..."
REQUIRED_LINES='
CONFIG_ARM64_4K_PAGES=y
CONFIG_SMP=y
CONFIG_ARM_PSCI_FW=y
CONFIG_ARM_GIC_V3=y
CONFIG_ARM_ARCH_TIMER=y
CONFIG_SERIAL_AMBA_PL011=y
CONFIG_SERIAL_AMBA_PL011_CONSOLE=y
CONFIG_BLK_DEV_INITRD=y
CONFIG_DEVTMPFS=y
CONFIG_DEVTMPFS_MOUNT=y
CONFIG_VIRTIO_MMIO=y
CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y
CONFIG_VIRTIO_BLK=y
CONFIG_VIRTIO_NET=y
CONFIG_FUSE_FS=y
CONFIG_VIRTIO_FS=y
CONFIG_VIRTIO_BALLOON=y
CONFIG_MEMORY_BALLOON=y
CONFIG_PAGE_REPORTING=y
CONFIG_VIRTIO_CONSOLE=y
CONFIG_HW_RANDOM_VIRTIO=y
CONFIG_EXT4_FS=y
CONFIG_EXT4_USE_FOR_EXT2=y
CONFIG_OVERLAY_FS=y
CONFIG_TMPFS=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_TMPFS_XATTR=y
CONFIG_UNIX98_PTYS=y
CONFIG_NET=y
CONFIG_INET=y
CONFIG_IPV6=y
CONFIG_UNIX=y
CONFIG_PACKET=y
CONFIG_SYSVIPC=y
CONFIG_POSIX_MQUEUE=y
CONFIG_IO_URING=y
CONFIG_INOTIFY_USER=y
CONFIG_FANOTIFY=y
CONFIG_MEMFD_CREATE=y
CONFIG_SECCOMP=y
CONFIG_SECCOMP_FILTER=y
CONFIG_NAMESPACES=y
CONFIG_CGROUPS=y
CONFIG_MEMCG=y
CONFIG_CGROUP_PIDS=y
CONFIG_CGROUP_CPUACCT=y
CONFIG_IKCONFIG_PROC=y
# CONFIG_MODULES is not set
# CONFIG_PCI is not set
'

missing=0
IFS='
'
for line in ${REQUIRED_LINES}; do
    [ -z "${line}" ] && continue
    if ! grep -Fxq "${line}" /work/obj/.config; then
        echo "error: required Kconfig line missing after olddefconfig: ${line}" >&2
        missing=1
    fi
done
unset IFS
if [ "${missing}" -ne 0 ]; then
    exit 1
fi

echo "[kbuild] Compiling ARM64 Image (-j${JOBS})..."
KBUILD_BUILD_TIMESTAMP="Thu Jan 1 00:00:00 UTC 1970" \
KBUILD_BUILD_USER="dokar" \
KBUILD_BUILD_HOST="dokar-build" \
make O=/work/obj ARCH=arm64 -j"${JOBS}" Image

cp /work/obj/arch/arm64/boot/Image /out/Image
cp /work/obj/.config /out/kernel.config
if [ -f /work/obj/include/config/kernel.release ]; then
    cp /work/obj/include/config/kernel.release /out/kernel.release
fi
echo "[kbuild] Done: $(wc -c < /out/Image | tr -d ' ') bytes"
EOF
chmod 755 "${TMP_WORK}/cfg/build.sh"

echo "Building custom monolithic ARM64 Linux ${KERNEL_VERSION} via ${RUNTIME_BIN} (image=${BUILD_IMAGE}, cpus=${BUILD_CPUS}, mem=${BUILD_MEM})..."
if is_dokar_runtime "${RUNTIME_BIN}"; then
    "${RUNTIME_BIN}" run --rm \
        --cpus "${BUILD_CPUS}" \
        -m "${BUILD_MEM}" \
        --tmpfs "/work:rw,size=${BUILD_TMPFS_SIZE}" \
        -v "${SRC_CACHE_DIR}:/src:ro" \
        -v "${TMP_WORK}/cfg:/cfg:ro" \
        -v "${TMP_WORK}/out:/out" \
        "${BUILD_IMAGE}" \
        sh /cfg/build.sh "${KERNEL_VERSION}" "${BUILD_CPUS}"
else
    "${RUNTIME_BIN}" run --rm \
        --platform linux/arm64 \
        --cpus "${BUILD_CPUS}" \
        -m "${BUILD_MEM}" \
        --tmpfs "/work:rw,exec,size=${BUILD_TMPFS_SIZE}" \
        -v "${SRC_CACHE_DIR}:/src:ro" \
        -v "${TMP_WORK}/cfg:/cfg:ro" \
        -v "${TMP_WORK}/out:/out" \
        "${BUILD_IMAGE}" \
        sh /cfg/build.sh "${KERNEL_VERSION}" "${BUILD_CPUS}"
fi

BUILT_IMAGE="${TMP_WORK}/out/Image"
if [ ! -f "${BUILT_IMAGE}" ]; then
    echo "error: kernel build finished without producing /out/Image" >&2
    exit 1
fi

# Validate ARM64 Image header magic (0x644d5241) and 4 KiB page-size flag
FINAL_MAGIC="$(dd if="${BUILT_IMAGE}" bs=1 skip=56 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')"
if [ "${FINAL_MAGIC}" != "41524d64" ]; then
    echo "error: built Image missing ARM64 magic 0x644d5241 (got ${FINAL_MAGIC})" >&2
    exit 1
fi

FLAGS_LOW="$(od -An -j24 -N4 -tu4 "${BUILT_IMAGE}" | tr -d ' \n')"
PAGE_SIZE_FIELD="$(( (FLAGS_LOW >> 1) & 3 ))"
if [ "${PAGE_SIZE_FIELD}" -ne 1 ]; then
    echo "error: built ARM64 Image does not advertise 4 KiB pages (flags page_size=${PAGE_SIZE_FIELD}, expected 1)" >&2
    exit 1
fi

install_monolithic_output "${BUILT_IMAGE}" "${MONOLITHIC_VER}" "${KERNEL_CACHE_DIR}"
if [ -f "${TMP_WORK}/out/kernel.config" ]; then
    cp "${TMP_WORK}/out/kernel.config" "${KERNEL_CACHE_DIR}/kernel.config"
    chmod 644 "${KERNEL_CACHE_DIR}/kernel.config"
fi
if [ -f "${TMP_WORK}/out/kernel.release" ]; then
    cp "${TMP_WORK}/out/kernel.release" "${KERNEL_CACHE_DIR}/kernel.release"
    chmod 644 "${KERNEL_CACHE_DIR}/kernel.release"
fi

if [ "${OUT_DIR}" != "${KERNEL_CACHE_DIR}" ]; then
    install_monolithic_output "${KERNEL_CACHE_DIR}/Image" "${MONOLITHIC_VER}" "${OUT_DIR}"
fi

SIZE_BYTES="$(wc -c < "${OUT_DIR}/Image" | tr -d ' ')"
echo "Ready: ${OUT_DIR}/Image (${MONOLITHIC_VER}, 4 KiB pages, ${SIZE_BYTES} bytes)"
echo "Cached: ${KERNEL_CACHE_DIR}/Image"
