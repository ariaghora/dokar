#!/bin/sh
set -eu

# Downloads official Alpine aarch64 minirootfs into a temp directory and builds
# a clean ext2 rootfs image using dokar's built-in pure-Odin ext2 builder.
# Writes nothing inside the repository directory.

DATA_DIR="${1:-${DOKAR_HOME:-${HOME}/.local/share/dokar}}"
DOKAR_BIN="${2:-dokar}"
SIZE_MIB="${3:-64}"
OUT_IMG="${DATA_DIR}/alpine.img"
ALPINE_RELEASES="${ALPINE_RELEASES:-https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64}"

mkdir -p "${DATA_DIR}"

if [ -f "${OUT_IMG}" ] && [ "${FORCE_FETCH:-0}" != "1" ]; then
    echo "Using cached Alpine rootfs: ${OUT_IMG} ($(wc -c < "${OUT_IMG}" | tr -d ' ') bytes)"
    exit 0
fi

TMPDIR_WORK="$(mktemp -d)"
STAGE_IMG=""
cleanup() {
    if [ -n "${TMPDIR_WORK}" ] && [ -d "${TMPDIR_WORK}" ]; then
        rm -rf "${TMPDIR_WORK}"
    fi
    if [ -n "${STAGE_IMG}" ] && [ -e "${STAGE_IMG}" ]; then
        rm -f "${STAGE_IMG}"
    fi
}
trap cleanup EXIT INT TERM

if [ -n "${ALPINE_ROOTFS_FILE:-}" ]; then
    TAR_NAME="${ALPINE_ROOTFS_FILE}"
else
    echo "Discovering latest Alpine aarch64 minirootfs..."
    curl -fsSL "${ALPINE_RELEASES}/latest-releases.yaml" -o "${TMPDIR_WORK}/latest-releases.yaml"
    TAR_NAME="$(awk '/file: alpine-minirootfs-/{print $2; exit}' "${TMPDIR_WORK}/latest-releases.yaml")"
    if [ -z "${TAR_NAME}" ]; then
        echo "error: failed to locate alpine-minirootfs in latest-releases.yaml" >&2
        exit 1
    fi
fi

echo "Downloading ${ALPINE_RELEASES}/${TAR_NAME}..."
curl -fsSL "${ALPINE_RELEASES}/${TAR_NAME}" -o "${TMPDIR_WORK}/${TAR_NAME}"

echo "Building ${SIZE_MIB} MiB ext2 rootfs image via dokar mkrootfs..."
STAGE_IMG="$(mktemp "${DATA_DIR}/.alpine.img.tmp.XXXXXX")"
"${DOKAR_BIN}" mkrootfs --tar "${TMPDIR_WORK}/${TAR_NAME}" --out "${STAGE_IMG}" --size "${SIZE_MIB}"
chmod 644 "${STAGE_IMG}"
mv -f "${STAGE_IMG}" "${OUT_IMG}"
STAGE_IMG=""

printf '%s\n' "${TAR_NAME}" > "${DATA_DIR}/rootfs.version"
echo "Ready: ${OUT_IMG} (${TAR_NAME}, $(wc -c < "${OUT_IMG}" | tr -d ' ') bytes)"
