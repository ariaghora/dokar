#!/bin/sh
set -eu

# Downloads official Alpine aarch64 minirootfs into a temp directory and builds
# a clean ext2 rootfs image using dokar's built-in pure-Odin ext2 builder.
# Writes nothing inside the repository directory.

DATA_DIR="${1:-${DOKAR_HOME:-${HOME}/.local/share/dokar}}"
DOKAR_BIN="${2:-dokar}"
SIZE_MIB="${3:-64}"
OUT_IMG="${DATA_DIR}/alpine.img"
DEFAULT_ALPINE_BRANCH="v3.25"
DEFAULT_ALPINE_ROOTFS_FILE="alpine-minirootfs-3.25.1-aarch64.tar.gz"
DEFAULT_ALPINE_ROOTFS_SHA256="ec3045bc27d4fdb0a6f4405f7f8a71058477832225c03f853f062e949d442964"
ALPINE_BRANCH="${ALPINE_BRANCH:-${DEFAULT_ALPINE_BRANCH}}"
ALPINE_RELEASES="${ALPINE_RELEASES:-https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/releases/aarch64}"
ALLOW_UNVERIFIED_ROOTFS="${ALLOW_UNVERIFIED_ROOTFS:-0}"
ALPINE_ROOTFS_SHA256="${ALPINE_ROOTFS_SHA256:-}"

mkdir -p "${DATA_DIR}"

if [ -f "${OUT_IMG}" ] && [ "${FORCE_FETCH:-0}" != "1" ]; then
    echo "Using cached Alpine rootfs: ${OUT_IMG} ($(wc -c < "${OUT_IMG}" | tr -d ' ') bytes)"
    exit 0
fi

normalize_sha256() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

validate_sha256_format() {
    sha="$(normalize_sha256 "$1")"
    if ! printf '%s' "${sha}" | grep -Eq '^[0-9a-f]{64}$'; then
        echo "error: invalid SHA-256 hex digest: $1" >&2
        return 1
    fi
    printf '%s' "${sha}"
}

verify_sha256() {
    file="$1"
    expected="$(validate_sha256_format "$2")" || return 1
    actual="$(shasum -a 256 "${file}" | awk '{print $1}')"
    if [ "${actual}" != "${expected}" ]; then
        echo "error: SHA-256 mismatch for ${file}" >&2
        echo "  expected: ${expected}" >&2
        echo "  actual:   ${actual}" >&2
        return 1
    fi
    return 0
}

validate_safe_tar_name() {
    case "$1" in
        ""|-*|*/*|*..*|*[[:space:]]*)
            echo "error: invalid Alpine rootfs archive filename: $1" >&2
            exit 1
            ;;
    esac
}

extract_yaml_sha256() {
    yaml_file="$1"
    target_file="$2"
    awk -v target="${target_file}" '
        /^-[[:space:]]*$/ { matched = 0; next }
        $1 == "file:" && $2 == target { matched = 1; next }
        matched && $1 == "sha256:" { print $2; exit }
    ' "${yaml_file}"
}

TMPDIR_WORK="$(mktemp -d)"
STAGE_IMG=""
STAGE_VER=""
cleanup() {
    if [ -n "${TMPDIR_WORK}" ] && [ -d "${TMPDIR_WORK}" ]; then
        rm -rf -- "${TMPDIR_WORK}"
    fi
    if [ -n "${STAGE_IMG}" ] && [ -e "${STAGE_IMG}" ]; then
        rm -f -- "${STAGE_IMG}"
    fi
    if [ -n "${STAGE_VER}" ] && [ -e "${STAGE_VER}" ]; then
        rm -f -- "${STAGE_VER}"
    fi
}
trap cleanup EXIT INT TERM

YAML_PATH="${TMPDIR_WORK}/latest-releases.yaml"
YAML_SHA256=""
IS_DEFAULT_FILE=0

if [ -z "${ALPINE_ROOTFS_FILE:-}" ]; then
    TAR_NAME="${DEFAULT_ALPINE_ROOTFS_FILE}"
    IS_DEFAULT_FILE=1
    if curl -fsSL "${ALPINE_RELEASES}/latest-releases.yaml" -o "${YAML_PATH}" 2>/dev/null; then
        YAML_SHA256="$(extract_yaml_sha256 "${YAML_PATH}" "${TAR_NAME}")"
    fi
elif [ "${ALPINE_ROOTFS_FILE}" = "latest" ]; then
    echo "Discovering latest Alpine aarch64 minirootfs..."
    curl -fsSL "${ALPINE_RELEASES}/latest-releases.yaml" -o "${YAML_PATH}"
    TAR_NAME="$(awk '/^-[[:space:]]*$/ { next } $1 == "file:" && $2 ~ /^alpine-minirootfs-/ { print $2; exit }' "${YAML_PATH}")"
    if [ -z "${TAR_NAME}" ]; then
        echo "error: failed to locate alpine-minirootfs in latest-releases.yaml" >&2
        exit 1
    fi
    validate_safe_tar_name "${TAR_NAME}"
    YAML_SHA256="$(extract_yaml_sha256 "${YAML_PATH}" "${TAR_NAME}")"
    if [ -z "${YAML_SHA256}" ]; then
        echo "error: failed to locate sha256 for ${TAR_NAME} in latest-releases.yaml" >&2
        exit 1
    fi
    if [ "${TAR_NAME}" = "${DEFAULT_ALPINE_ROOTFS_FILE}" ]; then
        IS_DEFAULT_FILE=1
    fi
else
    TAR_NAME="${ALPINE_ROOTFS_FILE}"
    validate_safe_tar_name "${TAR_NAME}"
    if [ "${TAR_NAME}" = "${DEFAULT_ALPINE_ROOTFS_FILE}" ]; then
        IS_DEFAULT_FILE=1
    fi
    if curl -fsSL "${ALPINE_RELEASES}/latest-releases.yaml" -o "${YAML_PATH}" 2>/dev/null; then
        YAML_SHA256="$(extract_yaml_sha256 "${YAML_PATH}" "${TAR_NAME}")"
    fi
fi

if [ "${IS_DEFAULT_FILE}" -eq 1 ]; then
    if [ -z "${ALPINE_ROOTFS_SHA256}" ]; then
        ALPINE_ROOTFS_SHA256="${DEFAULT_ALPINE_ROOTFS_SHA256}"
    fi
elif [ -z "${ALPINE_ROOTFS_SHA256}" ]; then
    if [ "${ALLOW_UNVERIFIED_ROOTFS}" = "1" ]; then
        echo "warning: skipping pinned SHA-256 verification for custom ALPINE_ROOTFS_FILE=${TAR_NAME} (ALLOW_UNVERIFIED_ROOTFS=1)" >&2
    else
        echo "error: ALPINE_ROOTFS_SHA256 is required when overriding ALPINE_ROOTFS_FILE (${TAR_NAME})" >&2
        echo "  hint: set ALPINE_ROOTFS_SHA256=<sha256> or explicitly opt out with ALLOW_UNVERIFIED_ROOTFS=1" >&2
        exit 1
    fi
fi

if [ -n "${YAML_SHA256}" ] && [ -n "${ALPINE_ROOTFS_SHA256}" ]; then
    norm_yaml="$(validate_sha256_format "${YAML_SHA256}")"
    norm_expected="$(validate_sha256_format "${ALPINE_ROOTFS_SHA256}")"
    if [ "${norm_yaml}" != "${norm_expected}" ]; then
        echo "error: latest-releases.yaml sha256 disagrees with expected SHA-256 for ${TAR_NAME}" >&2
        echo "  expected:             ${norm_expected}" >&2
        echo "  latest-releases.yaml: ${norm_yaml}" >&2
        exit 1
    fi
fi

echo "Downloading ${ALPINE_RELEASES}/${TAR_NAME}..."
curl -fsSL "${ALPINE_RELEASES}/${TAR_NAME}" -o "${TMPDIR_WORK}/${TAR_NAME}"

if [ -n "${YAML_SHA256}" ]; then
    verify_sha256 "${TMPDIR_WORK}/${TAR_NAME}" "${YAML_SHA256}"
fi
if [ -n "${ALPINE_ROOTFS_SHA256}" ]; then
    verify_sha256 "${TMPDIR_WORK}/${TAR_NAME}" "${ALPINE_ROOTFS_SHA256}"
fi

echo "Building ${SIZE_MIB} MiB ext2 rootfs image via dokar mkrootfs..."
STAGE_IMG="$(mktemp "${DATA_DIR}/.alpine.img.tmp.XXXXXX")"
"${DOKAR_BIN}" mkrootfs --tar "${TMPDIR_WORK}/${TAR_NAME}" --out "${STAGE_IMG}" --size "${SIZE_MIB}"
chmod 644 "${STAGE_IMG}"
mv -f -- "${STAGE_IMG}" "${OUT_IMG}"
STAGE_IMG=""

STAGE_VER="$(mktemp "${DATA_DIR}/.rootfs.version.tmp.XXXXXX")"
printf '%s\n' "${TAR_NAME}" > "${STAGE_VER}"
chmod 644 "${STAGE_VER}"
mv -f -- "${STAGE_VER}" "${DATA_DIR}/rootfs.version"
STAGE_VER=""
echo "Ready: ${OUT_IMG} (${TAR_NAME}, $(wc -c < "${OUT_IMG}" | tr -d ' ') bytes)"
