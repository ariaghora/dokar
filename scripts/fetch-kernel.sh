#!/bin/sh
set -eu

CACHE_DIR="${1:-.cache}"
OUT_IMAGE="${CACHE_DIR}/Image"
MOD_DIR="${CACHE_DIR}/modules"
ALPINE_REPO="${ALPINE_REPO:-https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64}"

mkdir -p "${CACHE_DIR}"

# Preserve an already-cached custom monolithic kernel unless FORCE_FETCH=1.
if [ -f "${OUT_IMAGE}" ] && [ -f "${CACHE_DIR}/kernel.version" ] && [ "${FORCE_FETCH:-0}" != "1" ]; then
    case "$(cat "${CACHE_DIR}/kernel.version" 2>/dev/null || true)" in
        dokar-monolithic-*)
            echo "Using cached custom monolithic kernel: ${OUT_IMAGE} ($(cat "${CACHE_DIR}/kernel.version"), $(wc -c < "${OUT_IMAGE}" | tr -d ' ') bytes)"
            exit 0
            ;;
    esac
fi

REQUIRED_MODS="virtio_mmio.ko virtio_blk.ko virtio_balloon.ko failover.ko net_failover.ko virtio_net.ko fuse.ko virtiofs.ko crc16.ko mbcache.ko jbd2.ko ext4.ko overlay.ko"
have_all_mods=1
for m in ${REQUIRED_MODS}; do
    if [ ! -f "${MOD_DIR}/${m}" ]; then
        have_all_mods=0
        break
    fi
done

if [ -f "${OUT_IMAGE}" ] && [ "${have_all_mods}" -eq 1 ] && [ "${FORCE_FETCH:-0}" != "1" ]; then
    echo "Using cached kernel & modules: ${OUT_IMAGE} ($(wc -c < "${OUT_IMAGE}" | tr -d ' ') bytes)"
    exit 0
fi

TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_WORK}"' EXIT

if [ -n "${ALPINE_KERNEL_VER:-}" ]; then
    VER="${ALPINE_KERNEL_VER}"
else
    echo "Discovering latest Alpine aarch64 linux-virt version..."
    curl -fsSL "${ALPINE_REPO}/APKINDEX.tar.gz" -o "${TMPDIR_WORK}/APKINDEX.tar.gz"
    tar -xzf "${TMPDIR_WORK}/APKINDEX.tar.gz" -C "${TMPDIR_WORK}" APKINDEX
    VER="$(awk '/^P:linux-virt$/{f=1} f && /^V:/{sub(/^V:/,""); print; exit}' "${TMPDIR_WORK}/APKINDEX")"
    if [ -z "${VER}" ]; then
        echo "error: failed to locate linux-virt in APKINDEX" >&2
        exit 1
    fi
fi

APK_NAME="linux-virt-${VER}.apk"
echo "Downloading ${ALPINE_REPO}/${APK_NAME}..."
curl -fsSL "${ALPINE_REPO}/${APK_NAME}" -o "${TMPDIR_WORK}/${APK_NAME}"

echo "Extracting boot/vmlinuz-virt..."
tar -xzf "${TMPDIR_WORK}/${APK_NAME}" -C "${TMPDIR_WORK}" boot/vmlinuz-virt
VMLINUZ="${TMPDIR_WORK}/boot/vmlinuz-virt"

# Inspect header to handle raw ARM64 Image, Linux EFI zboot (zimg), or raw gzip.
MAGIC_ZIMG="$(dd if="${VMLINUZ}" bs=1 skip=4 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')"
MAGIC_GZIP="$(dd if="${VMLINUZ}" bs=1 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')"
MAGIC_ARM64="$(dd if="${VMLINUZ}" bs=1 skip=56 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')"

if [ "${MAGIC_ARM64}" = "41524d64" ]; then
    echo "Detected uncompressed ARM64 Image."
    cp "${VMLINUZ}" "${TMPDIR_WORK}/Image"
elif [ "${MAGIC_ZIMG}" = "7a696d67" ]; then
    # Linux EFI zboot header:
    #   offset 0x08: u32le payload_offset
    #   offset 0x0c: u32le payload_size
    #   offset 0x18: compression algorithm string (e.g. "gzip")
    COMP="$(dd if="${VMLINUZ}" bs=1 skip=24 count=8 2>/dev/null | tr -d '\0')"
    PAYLOAD_OFF="$(od -An -j8 -N4 -tu4 "${VMLINUZ}" | tr -d ' \n')"
    PAYLOAD_LEN="$(od -An -j12 -N4 -tu4 "${VMLINUZ}" | tr -d ' \n')"
    echo "Detected Linux EFI zboot (compression=${COMP}, offset=${PAYLOAD_OFF}, size=${PAYLOAD_LEN})."
    if [ "${COMP}" != "gzip" ]; then
        echo "error: unsupported zboot compression '${COMP}'" >&2
        exit 1
    fi
    # Extract gzip payload and decompress.
    tail -c +"$((PAYLOAD_OFF + 1))" "${VMLINUZ}" | head -c "${PAYLOAD_LEN}" | gzip -dc > "${TMPDIR_WORK}/Image"
elif [ "${MAGIC_GZIP}" = "1f8b" ]; then
    echo "Detected gzip-compressed kernel."
    gzip -dc "${VMLINUZ}" > "${TMPDIR_WORK}/Image"
else
    echo "error: unrecognized kernel format (zimg=${MAGIC_ZIMG}, gzip=${MAGIC_GZIP}, arm64=${MAGIC_ARM64})" >&2
    exit 1
fi

FINAL_MAGIC="$(dd if="${TMPDIR_WORK}/Image" bs=1 skip=56 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')"
if [ "${FINAL_MAGIC}" != "41524d64" ]; then
    echo "error: decompressed image missing ARM64 magic 0x644d5241 (got ${FINAL_MAGIC})" >&2
    exit 1
fi

mv "${TMPDIR_WORK}/Image" "${OUT_IMAGE}"

# Extract only the minimal required .ko.gz modules and decompress to .ko (out-of-tree).
echo "Extracting minimal virtio, net, virtiofs & ext4 kernel modules..."
mkdir -p "${TMPDIR_WORK}/mods_out"
MOD_PATHS="$(tar -tzf "${TMPDIR_WORK}/${APK_NAME}" | grep -E '/(virtio_mmio|virtio_blk|virtio_balloon|failover|net_failover|virtio_net|fuse|virtiofs|crc16|mbcache|jbd2|ext4|overlay)\.ko(\.gz)?$' || true)"
if [ -n "${MOD_PATHS}" ]; then
    # shellcheck disable=SC2086
    tar -xzf "${TMPDIR_WORK}/${APK_NAME}" -C "${TMPDIR_WORK}" ${MOD_PATHS}
    for p in ${MOD_PATHS}; do
        src="${TMPDIR_WORK}/${p}"
        base="$(basename "${p}")"
        case "${base}" in
            *.ko.gz)
                out_name="${base%.gz}"
                gzip -dc "${src}" > "${TMPDIR_WORK}/mods_out/${out_name}"
                ;;
            *.ko)
                cp "${src}" "${TMPDIR_WORK}/mods_out/${base}"
                ;;
        esac
    done
fi

mkdir -p "${MOD_DIR}"
for f in "${TMPDIR_WORK}/mods_out"/*.ko; do
    if [ -f "${f}" ]; then
        chmod 644 "${f}"
        mv -f "${f}" "${MOD_DIR}/$(basename "${f}")"
    fi
done

printf '%s\n' "${VER}" > "${CACHE_DIR}/kernel.version"
echo "Ready: ${OUT_IMAGE} + modules in ${MOD_DIR} (Alpine linux-virt ${VER}, $(wc -c < "${OUT_IMAGE}" | tr -d ' ') bytes)"
