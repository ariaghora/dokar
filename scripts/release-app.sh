#!/bin/bash
set -euo pipefail

# Out-of-tree macOS release packaging pipeline for Dokar.app.
# Builds a self-contained Apple Silicon Dokar.app bundle (Go GUI, Odin CLI with
# Hypervisor.framework entitlement, SHA-256-verified libghostty-vt.dylib, custom
# monolithic 6.12.123-dokar kernel Image, and 0-module pure-Odin initramfs.cpio),
# signs inner-to-outer with Developer ID Application + Hardened Runtime,
# notarizes and staples Dokar.app, packages a signed/notarized/stapled DMG, and
# writes SHA256SUMS — leaving the repository working tree untouched.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)"

strip_trailing_slashes() {
    local p="$1"
    while [ "${#p}" -gt 1 ] && [ "${p%/}" != "${p}" ]; do
        p="${p%/}"
    done
    printf '%s' "${p}"
}

print_help() {
    cat <<'EOF'
Usage: scripts/release-app.sh [options]

Build, Hardened-Runtime sign, notarize, staple, and DMG-package a self-contained
Apple Silicon release of Dokar.app strictly out-of-tree.

Options:
  --build-kernel             Build (or reuse cached) custom monolithic ARM64 Linux kernel
                             via scripts/build-kernel.sh before packaging
  --force-kernel             Force rebuild of the custom monolithic kernel (implies --build-kernel)
  --kernel-cache-dir <dir>   Custom monolithic kernel cache directory
                             (default: ${DOKAR_KERNEL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/dokar/kernel})
  --credentials <file>       Apple signing & notarization credentials file
                             (default: ${DOKAR_APPLE_CREDENTIALS:-${XDG_CONFIG_HOME:-$HOME/.config}/dokar/apple-credentials})
  --output-dir <dir>         Base release output directory
                             (default: ${DOKAR_RELEASE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/dokar/releases})
  -h, --help                 Show this help message

Credentials file format (0600 permissions recommended):
  APPLE_SIGNING_IDENTITY=Developer ID Application: <Name> (<TEAM_ID>)
  APPLE_TEAM_ID=<TEAM_ID>
  APP_STORE_CONNECT_API_KEY_ID=<KEY_ID>
  APP_STORE_CONNECT_API_ISSUER_ID=<ISSUER_UUID>
  # Optional (defaults to $HOME/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8):
  # APP_STORE_CONNECT_API_KEY_PATH=/path/to/AuthKey_<KEY_ID>.p8
EOF
}

credentials="${DOKAR_APPLE_CREDENTIALS:-${XDG_CONFIG_HOME:-$HOME/.config}/dokar/apple-credentials}"
if [ -n "${DOKAR_KERNEL_CACHE:-}" ]; then
    kernel_cache_dir="${DOKAR_KERNEL_CACHE}"
elif [ -n "${XDG_CACHE_HOME:-}" ]; then
    kernel_cache_dir="$(strip_trailing_slashes "${XDG_CACHE_HOME}")/dokar/kernel"
else
    kernel_cache_dir="${HOME}/.cache/dokar/kernel"
fi
if [ -n "${DOKAR_RELEASE_DIR:-}" ]; then
    releases="${DOKAR_RELEASE_DIR}"
elif [ -n "${XDG_CACHE_HOME:-}" ]; then
    releases="$(strip_trailing_slashes "${XDG_CACHE_HOME}")/dokar/releases"
else
    releases="${HOME}/.cache/dokar/releases"
fi

build_kernel=0
force_kernel=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --build-kernel)
            build_kernel=1
            shift
            ;;
        --force-kernel)
            build_kernel=1
            force_kernel=1
            shift
            ;;
        --kernel-cache-dir)
            if [ "$#" -lt 2 ]; then
                echo "release-app.sh: --kernel-cache-dir requires a directory path" >&2
                exit 2
            fi
            kernel_cache_dir="$2"
            shift 2
            ;;
        --kernel-cache-dir=*)
            kernel_cache_dir="${1#--kernel-cache-dir=}"
            shift
            ;;
        --credentials)
            if [ "$#" -lt 2 ]; then
                echo "release-app.sh: --credentials requires a file path" >&2
                exit 2
            fi
            credentials="$2"
            shift 2
            ;;
        --credentials=*)
            credentials="${1#--credentials=}"
            shift
            ;;
        --output-dir)
            if [ "$#" -lt 2 ]; then
                echo "release-app.sh: --output-dir requires a directory path" >&2
                exit 2
            fi
            releases="$2"
            shift 2
            ;;
        --output-dir=*)
            releases="${1#--output-dir=}"
            shift
            ;;
        -h|--help)
            print_help
            exit 0
            ;;
        *)
            echo "release-app.sh: unknown option '$1'" >&2
            echo "Run '$0 --help' for usage." >&2
            exit 2
            ;;
    esac
done

kernel_cache_dir="$(strip_trailing_slashes "${kernel_cache_dir}")"
releases="$(strip_trailing_slashes "${releases}")"

# -----------------------------------------------------------------------------
# 1. Load & validate Apple Developer ID / App Store Connect credentials
#    (never print or log secret values, keys, or credential file contents)
# -----------------------------------------------------------------------------
if [ ! -f "$credentials" ]; then
    echo "release-app.sh: $credentials is missing. It holds the Developer ID identity and App Store Connect API credentials that sign and notarize Dokar.app." >&2
    exit 1
fi

trim_cred_value() {
    local v="$1"
    v="${v%$'\r'}"
    case "$v" in
        \"*\") v="${v#\"}" ; v="${v%\"}" ;;
        \'*\') v="${v#\'}" ; v="${v%\'}" ;;
    esac
    printf '%s' "$v"
}

identity=""
team=""
key_id=""
issuer=""
cred_key_path=""

while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    line="${raw_line%$'\r'}"
    case "$line" in
        ""|\#*) continue ;;
    esac
    line="${line#export }"
    case "$line" in
        *=*)
            name="${line%%=*}"
            value="$(trim_cred_value "${line#*=}")"
            case "$name" in
                APPLE_SIGNING_IDENTITY) identity="$value" ;;
                APPLE_TEAM_ID) team="$value" ;;
                APP_STORE_CONNECT_API_KEY_ID) key_id="$value" ;;
                APP_STORE_CONNECT_API_ISSUER_ID) issuer="$value" ;;
                APP_STORE_CONNECT_API_KEY_PATH) cred_key_path="$value" ;;
                *) ;;
            esac
            ;;
    esac
done < "$credentials"

missing=""
for var_name in APPLE_SIGNING_IDENTITY APPLE_TEAM_ID APP_STORE_CONNECT_API_KEY_ID APP_STORE_CONNECT_API_ISSUER_ID; do
    case "$var_name" in
        APPLE_SIGNING_IDENTITY) val="$identity" ;;
        APPLE_TEAM_ID) val="$team" ;;
        APP_STORE_CONNECT_API_KEY_ID) val="$key_id" ;;
        APP_STORE_CONNECT_API_ISSUER_ID) val="$issuer" ;;
    esac
    if [ -z "$val" ]; then
        missing="$missing $var_name"
    fi
done
if [ -n "$missing" ]; then
    echo "release-app.sh: $credentials names no value for:$missing" >&2
    exit 1
fi

case "$identity" in
    "Developer ID Application: "*"($team)") ;;
    *)
        echo "release-app.sh: APPLE_SIGNING_IDENTITY must match 'Developer ID Application: <Name> (<APPLE_TEAM_ID>)' for Apple notarization." >&2
        exit 1
        ;;
esac

if [ -n "${APP_STORE_CONNECT_API_KEY_PATH:-}" ]; then
    key="${APP_STORE_CONNECT_API_KEY_PATH}"
elif [ -n "$cred_key_path" ]; then
    key="$cred_key_path"
else
    key="$HOME/.appstoreconnect/private_keys/AuthKey_${key_id}.p8"
fi

if [ ! -f "$key" ]; then
    echo "release-app.sh: the App Store Connect API private key (.p8) does not exist at the configured path." >&2
    exit 1
fi

if ! security find-identity -v -p codesigning | grep -qF "\"$identity\""; then
    echo "release-app.sh: the keychain holds no valid signing identity matching APPLE_SIGNING_IDENTITY." >&2
    exit 1
fi

# -----------------------------------------------------------------------------
# 2. Validate required build, packaging, and notarization tools
# -----------------------------------------------------------------------------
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

missing_tools=0
for tool in odin go python3 curl shasum otool plutil sips iconutil xattr codesign ditto xcrun spctl hdiutil security; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "release-app.sh: required tool '$tool' not found in PATH" >&2
        missing_tools=1
    fi
done
ld_lld_bin="$(find_ld_lld || true)"
if [ -z "$ld_lld_bin" ]; then
    echo "release-app.sh: required tool 'ld.lld' not found in PATH or Homebrew lld paths (brew install lld)" >&2
    missing_tools=1
fi
if [ "$missing_tools" -ne 0 ]; then
    exit 1
fi

# -----------------------------------------------------------------------------
# 3. Verify custom monolithic ARM64 Linux kernel (never ship stock linux-virt!)
# -----------------------------------------------------------------------------
is_monolithic_kernel_dir() {
    local kdir="$1"
    [ -f "${kdir}/Image" ] && [ -f "${kdir}/kernel.version" ] || return 1
    case "$(cat "${kdir}/kernel.version" 2>/dev/null || true)" in
        dokar-monolithic-*) return 0 ;;
    esac
    return 1
}

if [ "$build_kernel" -eq 1 ]; then
    echo "release-app.sh: building custom monolithic ARM64 Linux kernel into ${kernel_cache_dir}" >&2
    if [ "$force_kernel" -eq 1 ]; then
        FORCE_BUILD=1 KERNEL_CACHE_DIR="${kernel_cache_dir}" sh "${REPO_ROOT}/scripts/build-kernel.sh" "${kernel_cache_dir}" >&2
    else
        KERNEL_CACHE_DIR="${kernel_cache_dir}" sh "${REPO_ROOT}/scripts/build-kernel.sh" "${kernel_cache_dir}" >&2
    fi
fi

if ! is_monolithic_kernel_dir "${kernel_cache_dir}"; then
    echo "release-app.sh: custom monolithic kernel not found in ${kernel_cache_dir}." >&2
    echo "release-app.sh: release builds require the stripped monolithic 6.12.123-dokar kernel (never stock Alpine linux-virt)." >&2
    echo "release-app.sh: run 'make kernel-custom' once, or pass '--build-kernel' to build it now." >&2
    exit 1
fi
kernel_ver="$(cat "${kernel_cache_dir}/kernel.version")"
echo "release-app.sh: using custom monolithic kernel ${kernel_ver} (${kernel_cache_dir}/Image)" >&2

# -----------------------------------------------------------------------------
# 4. Compute bundle version, build number, and prepare out-of-tree workspace
# -----------------------------------------------------------------------------
identifier="dev.dokar.desktop"
version="$(sed -n 's/^DOKAR_VERSION[[:space:]]*::[[:space:]]*"\([^"]*\)".*/\1/p' "${REPO_ROOT}/src/docker_cli.odin" "${REPO_ROOT}/src/main.odin" 2>/dev/null | head -n 1)"
if [ -z "$version" ]; then
    echo "release-app.sh: could not determine DOKAR_VERSION from src/docker_cli.odin" >&2
    exit 1
fi

build="${DOKAR_BUILD_NUMBER:-}"
if [ -z "$build" ]; then
    build="$(git -C "${REPO_ROOT}" rev-list --count HEAD 2>/dev/null || true)"
fi
if [ -z "$build" ]; then
    build="1"
fi
built_on="$(date -u +%Y-%m-%d)"
min_macos="${DOKAR_MIN_MACOS:-15.0}"

work="${releases}/.work.$$"
rm -rf "${work:?}"
mkdir -p "${work}"
trap 'rm -rf "${work:?}"' EXIT INT TERM

# -----------------------------------------------------------------------------
# 5. Build Odin CLI, static ARM64 Linux /init (0-module initramfs), and Go GUI
# -----------------------------------------------------------------------------
echo "release-app.sh: building Odin dokar CLI (-o:speed, minimum macOS ${min_macos})..." >&2
odin build "${REPO_ROOT}/src" -out:"${work}/dokar-cli" -o:speed -minimum-os-version:"${min_macos}" >&2
chmod 755 "${work}/dokar-cli"
codesign --force --sign - "${work}/dokar-cli" >&2

echo "release-app.sh: building freestanding pure-Odin static ARM64 Linux /init..." >&2
odin build "${REPO_ROOT}/guest" \
    -target:linux_arm64 -build-mode:obj \
    -bedrock -no-crt -no-thread-local -default-to-nil-allocator -no-entry-point -no-rtti \
    -o:size -out:"${work}/init.o" >&2
"${ld_lld_bin}" -static -s --gc-sections -e _start "${work}/init.o" -o "${work}/init" >&2

echo "release-app.sh: packing 0-module initramfs.cpio..." >&2
"${work}/dokar-cli" pack-initrd --init "${work}/init" --out "${work}/initramfs.cpio" >&2

echo "release-app.sh: building release Dokar.app Go GUI (${version}, build ${build})..." >&2
go -C "${REPO_ROOT}/desktop" build -trimpath \
    -ldflags "-s -w -X main.dokarRelease=${version} -X main.dokarBuiltOn=${built_on}" \
    -o "${work}/dokar-gui" ./cmd/dokar-desktop >&2
chmod 755 "${work}/dokar-gui"

# -----------------------------------------------------------------------------
# 6. Assemble self-contained Dokar.app bundle
# -----------------------------------------------------------------------------
app="${work}/Dokar.app"
mkdir -p "${app}/Contents/MacOS" "${app}/Contents/Helpers" "${app}/Contents/Resources/guest"

cp "${work}/dokar-gui" "${app}/Contents/MacOS/Dokar"
chmod 755 "${app}/Contents/MacOS/Dokar"

cp "${work}/dokar-cli" "${app}/Contents/Helpers/dokar"
chmod 755 "${app}/Contents/Helpers/dokar"

cp "${kernel_cache_dir}/Image" "${app}/Contents/Resources/guest/Image"
cp "${work}/initramfs.cpio" "${app}/Contents/Resources/guest/initramfs.cpio"
cp "${kernel_cache_dir}/kernel.version" "${app}/Contents/Resources/guest/kernel.version"
chmod 644 \
    "${app}/Contents/Resources/guest/Image" \
    "${app}/Contents/Resources/guest/initramfs.cpio" \
    "${app}/Contents/Resources/guest/kernel.version"

# Bundle SHA-256-verified libghostty-vt from mygo/plugins/terminal
terminal_plugin="$(cd "${REPO_ROOT}/desktop" && go list -f '{{.Dir}}' github.com/egoist/mygo/plugins/terminal)"
read -r terminal_name terminal_sha terminal_url < <(python3 -I -c 'import json, sys
files = [l["files"]["darwin-arm64"] for l in json.load(open(sys.argv[1]))["libraries"] if l["name"] == "libghostty-vt"]
if len(files) != 1:
    sys.exit("the terminal plugin names %d darwin-arm64 builds of libghostty-vt" % len(files))
print(files[0]["name"], files[0]["sha256"], files[0]["url"])' "${terminal_plugin}/mygo-plugin.json")

terminal_cache="${HOME}/Library/Caches/mygo/natives/${terminal_sha}"
terminal_library="${terminal_cache}/${terminal_name}"
holds_terminal_library() { [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "${terminal_sha}" ]; }

if ! holds_terminal_library "${terminal_library}"; then
    echo "release-app.sh: downloading ${terminal_name} (SHA-256 verified)..." >&2
    mkdir -p "${terminal_cache}"
    curl --fail --silent --show-error --location --output "${terminal_library}.$$" "${terminal_url}" >&2
    if ! holds_terminal_library "${terminal_library}.$$"; then
        rm -f "${terminal_library}.$$"
        echo "release-app.sh: ${terminal_url} does not hold the SHA-256 ${terminal_sha} that mygo-plugin.json names" >&2
        exit 1
    fi
    mv "${terminal_library}.$$" "${terminal_library}"
fi

cp "${terminal_library}" "${app}/Contents/Resources/${terminal_name}"
chmod 755 "${app}/Contents/Resources/${terminal_name}"
if ! holds_terminal_library "${app}/Contents/Resources/${terminal_name}"; then
    echo "release-app.sh: bundled ${terminal_name} does not hold expected SHA-256 ${terminal_sha}" >&2
    exit 1
fi

# Generate macOS AppIcon.icns
echo "release-app.sh: generating AppIcon.icns..." >&2
icon_png="${work}/icon-1024.png"
"${work}/dokar-gui" --render-icon "${icon_png}" >&2
iconset="${work}/AppIcon.iconset"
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
iconutil -c icns "${iconset}" -o "${app}/Contents/Resources/AppIcon.icns" >&2

# Compute LSMinimumSystemVersion from LC_BUILD_VERSION minos across all Mach-O binaries
minimum=""
for binary in \
    "${app}/Contents/MacOS/Dokar" \
    "${app}/Contents/Helpers/dokar" \
    "${app}/Contents/Resources/${terminal_name}"
do
    needs="$(otool -l "$binary" | awk '/cmd LC_BUILD_VERSION/ { found = 1 } found && $1 == "minos" { print $2; exit }')"
    if [ -z "$needs" ]; then
        echo "release-app.sh: $binary names no minimum macOS version (LC_BUILD_VERSION)" >&2
        exit 1
    fi
    minimum="$(printf '%s\n%s\n' "$minimum" "$needs" | sed '/^$/d' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
done

printf 'APPL????' > "${app}/Contents/PkgInfo"
cat > "${app}/Contents/Info.plist" <<EOF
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
	<string>${identifier}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Dokar</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${version}</string>
	<key>CFBundleVersion</key>
	<string>${build}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key>
	<string>${minimum}</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
</dict>
</plist>
EOF
plutil -lint -s "${app}/Contents/Info.plist"

# -----------------------------------------------------------------------------
# 7. Strip extended attributes & Hardened Runtime sign (inner-to-outer)
# -----------------------------------------------------------------------------
echo "release-app.sh: signing Dokar.app with Developer ID Application + Hardened Runtime..." >&2
xattr -cr "${app}"

shopt -s nullglob
dylibs=("${app}/Contents/Resources/"*.dylib)
shopt -u nullglob
if [ "${#dylibs[@]}" -eq 0 ]; then
    echo "release-app.sh: no .dylib found in ${app}/Contents/Resources" >&2
    exit 1
fi
for library in "${dylibs[@]}"; do
    codesign --force --options runtime --timestamp --sign "$identity" "$library" >&2
done

codesign --force --options runtime --timestamp \
    --entitlements "${REPO_ROOT}/packaging/entitlements.plist" \
    --identifier "${identifier}.cli" \
    --sign "$identity" "${app}/Contents/Helpers/dokar" >&2

codesign --force --options runtime --timestamp --sign "$identity" "${app}/Contents/MacOS/Dokar" >&2
codesign --force --options runtime --timestamp --sign "$identity" "${app}" >&2

codesign --verify --strict --deep --verbose=2 "${app}" >&2

entitlements_xml="$(codesign -d --entitlements :- "${app}/Contents/Helpers/dokar" 2>/dev/null)"
if ! grep -q "com.apple.security.hypervisor" <<< "${entitlements_xml}"; then
    echo "release-app.sh: com.apple.security.hypervisor entitlement was not preserved on signed Contents/Helpers/dokar" >&2
    exit 1
fi

# Verify bundled libghostty-vt loads cleanly under Hardened Runtime before notarizing
loaded_lib="$("${app}/Contents/MacOS/Dokar" --check-terminal)"
expected_res_dir="$(cd "${app}/Contents/Resources" && pwd -P)"
loaded_lib_dir="$(cd "$(dirname "${loaded_lib}")" && pwd -P)"
if [ "${loaded_lib_dir}" != "${expected_res_dir}" ]; then
    echo "release-app.sh: expected bundled libghostty-vt from ${expected_res_dir}, got ${loaded_lib}" >&2
    exit 1
fi
echo "release-app.sh: verified Hardened Runtime libghostty-vt load (${loaded_lib})" >&2

# -----------------------------------------------------------------------------
# 8. Notarize & staple Dokar.app
# -----------------------------------------------------------------------------
notarize() {
    local file="$1" result submission status
    echo "release-app.sh: sending $(basename "$file") to Apple's notary service and waiting for its verdict..." >&2
    result="$(xcrun notarytool submit "$file" --key "$key" --key-id "$key_id" --issuer "$issuer" --wait --output-format json)" || {
        echo "release-app.sh: notarytool failed for $file: $result" >&2
        exit 1
    }
    read -r submission status < <(python3 -I -c 'import json, sys; r = json.load(sys.stdin); print(r["id"], r["status"])' <<< "$result")
    if [ "$status" != "Accepted" ]; then
        echo "release-app.sh: Apple's notary service answered '$status' for $file (submission $submission). Its log:" >&2
        xcrun notarytool log "$submission" --key "$key" --key-id "$key_id" --issuer "$issuer" >&2
        exit 1
    fi
    echo "release-app.sh: Apple accepted $(basename "$file") (submission $submission)" >&2
}

upload="${work}/Dokar-upload.zip"
ditto -c -k --keepParent "${app}" "${upload}"
notarize "${upload}"
xcrun stapler staple "${app}" >&2
xcrun stapler validate "${app}" >&2
spctl --assess --type execute --verbose=4 "${app}" >&2

# -----------------------------------------------------------------------------
# 9. Package, sign, notarize & staple DMG + SHA256SUMS
# -----------------------------------------------------------------------------
name="Dokar-${version}-${build}"
dmg_name="${name}-arm64.dmg"
disk="${work}/disk"
mkdir -p "${disk}"
ditto "${app}" "${disk}/Dokar.app"
ln -s /Applications "${disk}/Applications"

image="${work}/${dmg_name}"
hdiutil create -volname Dokar -srcfolder "${disk}" -fs HFS+ -format UDZO "${image}" >&2
codesign --force --timestamp --sign "$identity" "${image}" >&2
notarize "${image}"
xcrun stapler staple "${image}" >&2
xcrun stapler validate "${image}" >&2
spctl --assess --type open --context context:primary-signature --verbose=4 "${image}" >&2

release="${releases}/${name}"
rm -rf "${release:?}"
mkdir -p "${release}"
mv "${app}" "${release}/Dokar.app"
mv "${image}" "${release}/${dmg_name}"
(cd "${release}" && shasum -a 256 "${dmg_name}" > SHA256SUMS)

echo "release-app.sh: ${release}/${dmg_name} holds the signed, notarized, and stapled Dokar.app for macOS $(plutil -extract LSMinimumSystemVersion raw -o - "${release}/Dokar.app/Contents/Info.plist") or later on Apple silicon." >&2
echo "${release}/${dmg_name}"
