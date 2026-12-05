#!/usr/bin/env bash
set -euo pipefail

APP_NAME="VelaShot"
BUNDLE_ID="app.velacloud.velashot"
RESOURCE_BUNDLE_NAME="VelaShot_VelaShot.bundle"
MAX_APP_SIZE_KB=$((10 * 1024)) # 10.00 MB budget per AGENTS.md

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ARCH="arm64"
SKIP_DMG=0
NOTARIZE=0
SIGN_IDENTITY="${VELASHOT_SIGN_IDENTITY:-}"
NOTARY_PROFILE="${VELASHOT_NOTARY_PROFILE:-}"

TMP_WORK_DIR=""
STAGE_DIR=""
BACKUP_APP_DIR=""
APP_DIR=""

cleanup() {
    if [[ -n "${BACKUP_APP_DIR:-}" && -e "${BACKUP_APP_DIR}" && -n "${APP_DIR:-}" && ! -e "${APP_DIR}" ]]; then
        mv "${BACKUP_APP_DIR}" "${APP_DIR}" || true
    fi
    if [[ -n "${BACKUP_APP_DIR:-}" && -e "${BACKUP_APP_DIR}" ]]; then
        rm -rf "${BACKUP_APP_DIR}"
    fi
    if [[ -n "${TMP_WORK_DIR:-}" && -d "${TMP_WORK_DIR}" ]]; then
        rm -rf "${TMP_WORK_DIR}"
    fi
    if [[ -n "${STAGE_DIR:-}" && -d "${STAGE_DIR}" ]]; then
        rm -rf "${STAGE_DIR}"
    fi
}

on_signal() {
    cleanup
    exit 130
}

trap cleanup EXIT
trap on_signal INT TERM

usage() {
    cat <<'EOF'
Usage: scripts/package-app.sh [options]

Build a release VelaShot.app bundle, strip debug symbols, codesign, enforce the
10.00 MB bundle size budget, optionally notarize via Apple notarytool, and
package a compressed DMG with SHA-256 checksum.

Options:
  --arch <arm64|x86_64|universal>  Target architecture (default: arm64)
  --skip-dmg                       Build and sign dist/VelaShot.app only
  --notarize                       Submit to Apple notarytool and staple ticket
  --sign-identity <id>             Developer ID Application identity (or "-" for ad-hoc)
  --notary-profile <profile>       Keychain profile for `xcrun notarytool`
  -h, --help                       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --arch requires a value." >&2
                exit 1
            fi
            ARCH="$2"
            shift 2
            ;;
        --arch=*)
            ARCH="${1#*=}"
            shift
            ;;
        --skip-dmg)
            SKIP_DMG=1
            shift
            ;;
        --notarize)
            NOTARIZE=1
            shift
            ;;
        --sign-identity)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --sign-identity requires a value." >&2
                exit 1
            fi
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        --sign-identity=*)
            SIGN_IDENTITY="${1#*=}"
            shift
            ;;
        --notary-profile)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --notary-profile requires a value." >&2
                exit 1
            fi
            NOTARY_PROFILE="$2"
            shift 2
            ;;
        --notary-profile=*)
            NOTARY_PROFILE="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

case "${ARCH}" in
    arm64|x86_64|universal) ;;
    *) echo "ERROR: Unsupported --arch '${ARCH}'." >&2; exit 1 ;;
esac

USE_DEVELOPER_SIGN=0
if [[ -n "${SIGN_IDENTITY}" && "${SIGN_IDENTITY}" != "-" ]]; then
    USE_DEVELOPER_SIGN=1
fi

if [[ "${NOTARIZE}" -eq 1 && ( "${USE_DEVELOPER_SIGN}" -ne 1 || -z "${NOTARY_PROFILE}" ) ]]; then
    echo "ERROR: --notarize requires both Developer ID --sign-identity and --notary-profile." >&2
    exit 1
fi

check_app_size_budget() {
    local target_bundle="$1"
    local stage_label="$2"
    local size_kb size_mb max_mb
    size_kb="$(du -sk "${target_bundle}" | awk '{print $1}')"
    size_mb="$(awk -v kb="${size_kb}" 'BEGIN { printf "%.2f", kb / 1024.0 }')"
    max_mb="$(awk -v kb="${MAX_APP_SIZE_KB}" 'BEGIN { printf "%.2f", kb / 1024.0 }')"
    echo "==> ${APP_NAME}.app size (${stage_label}): ${size_mb} MB (budget: ${max_mb} MB)"
    if (( size_kb > MAX_APP_SIZE_KB )); then
        echo "ERROR: ${APP_NAME}.app size (${size_mb} MB) exceeds the ${max_mb} MB budget (${stage_label})!" >&2
        exit 1
    fi
}

cd "${REPO_ROOT}"

VERSION_FILE="${REPO_ROOT}/version.json"
INFO_PLIST_SRC="${REPO_ROOT}/Info.plist"
RESOURCES_SRC="${REPO_ROOT}/Sources/VelaShot/Resources"
ICNS_SRC="${RESOURCES_SRC}/VelaShot.icns"
MARK_SRC="${RESOURCES_SRC}/VelaShotMark.png"
TRAY_SRC="${RESOURCES_SRC}/VelaShotTray.png"

APP_VERSION="$(/usr/bin/python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["version"])' "${VERSION_FILE}")"
APP_BUILD="$(/usr/bin/python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["build"])' "${VERSION_FILE}")"

if [[ ! -f "${ICNS_SRC}" || ! -f "${MARK_SRC}" || ! -f "${TRAY_SRC}" ]]; then
    echo "==> Generating brand icons via branding/generate.swift..."
    swift "${REPO_ROOT}/branding/generate.swift"
fi

DIST_DIR="${REPO_ROOT}/dist"
APP_DIR="${DIST_DIR}/${APP_NAME}.app"
mkdir -p "${DIST_DIR}"

echo "==> Building ${APP_NAME} release (${ARCH})..."
if [[ "${ARCH}" == "universal" ]]; then
    swift build -c release --arch arm64
    ARM64_BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
    swift build -c release --arch x86_64
    X86_64_BIN_DIR="$(swift build -c release --arch x86_64 --show-bin-path)"
    RESOURCE_BUNDLE_SRC="${ARM64_BIN_DIR}/${RESOURCE_BUNDLE_NAME}"
else
    swift build -c release --arch "${ARCH}"
    BIN_DIR="$(swift build -c release --arch "${ARCH}" --show-bin-path)"
    SINGLE_BIN="${BIN_DIR}/${APP_NAME}"
    RESOURCE_BUNDLE_SRC="${BIN_DIR}/${RESOURCE_BUNDLE_NAME}"
fi

STAGE_DIR="$(mktemp -d "${DIST_DIR}/.${APP_NAME}.stage.XXXXXX")"
STAGED_APP_DIR="${STAGE_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${STAGED_APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
APP_PLIST="${CONTENTS_DIR}/Info.plist"
APP_BINARY="${MACOS_DIR}/${APP_NAME}"

mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

if [[ "${ARCH}" == "universal" ]]; then
    /usr/bin/lipo -create "${ARM64_BIN_DIR}/${APP_NAME}" "${X86_64_BIN_DIR}/${APP_NAME}" -output "${APP_BINARY}"
else
    cp "${SINGLE_BIN}" "${APP_BINARY}"
fi

chmod +x "${APP_BINARY}"
/usr/bin/strip -x "${APP_BINARY}"

cp "${INFO_PLIST_SRC}" "${APP_PLIST}"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${APP_VERSION}" "${APP_PLIST}" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string ${APP_VERSION}" "${APP_PLIST}"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${APP_BUILD}" "${APP_PLIST}" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string ${APP_BUILD}" "${APP_PLIST}"
/usr/bin/plutil -lint "${APP_PLIST}" >/dev/null

cp "${ICNS_SRC}" "${RESOURCES_DIR}/VelaShot.icns"
ditto "${RESOURCE_BUNDLE_SRC}" "${RESOURCES_DIR}/${RESOURCE_BUNDLE_NAME}"
rm -rf "${RESOURCES_DIR}/${RESOURCE_BUNDLE_NAME}/Contents/_CodeSignature" \
    "${RESOURCES_DIR}/${RESOURCE_BUNDLE_NAME}/_CodeSignature"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

find "${STAGED_APP_DIR}" -name '.DS_Store' -delete
/usr/bin/xattr -cr "${STAGED_APP_DIR}" 2>/dev/null || true

if [[ "${USE_DEVELOPER_SIGN}" -eq 1 ]]; then
    /usr/bin/codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${STAGED_APP_DIR}"
else
    /usr/bin/codesign --force --sign - --identifier "${BUNDLE_ID}" "${STAGED_APP_DIR}"
fi
/usr/bin/codesign --verify --strict --verbose=2 "${STAGED_APP_DIR}"

# Enforce bundle size budget on staged bundle BEFORE replacing dist/VelaShot.app or notarizing.
check_app_size_budget "${STAGED_APP_DIR}" "staged"

TMP_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/velashot-package.XXXXXX")"

if [[ "${NOTARIZE}" -eq 1 ]]; then
    APP_NOTARY_ZIP="${TMP_WORK_DIR}/${APP_NAME}_${APP_VERSION}_${ARCH}.zip"
    ditto -c -k --keepParent "${STAGED_APP_DIR}" "${APP_NOTARY_ZIP}"
    xcrun notarytool submit "${APP_NOTARY_ZIP}" --keychain-profile "${NOTARY_PROFILE}" --wait
    xcrun stapler staple "${STAGED_APP_DIR}"
    xcrun stapler validate "${STAGED_APP_DIR}"
    check_app_size_budget "${STAGED_APP_DIR}" "post-stapling"
fi

touch "${STAGED_APP_DIR}"
if [[ -e "${APP_DIR}" ]]; then
    BACKUP_APP_DIR="${DIST_DIR}/.${APP_NAME}.backup.$$"
    rm -rf "${BACKUP_APP_DIR}"
    mv "${APP_DIR}" "${BACKUP_APP_DIR}"
fi
if ! mv "${STAGED_APP_DIR}" "${APP_DIR}"; then
    if [[ -n "${BACKUP_APP_DIR}" && -e "${BACKUP_APP_DIR}" ]]; then
        mv "${BACKUP_APP_DIR}" "${APP_DIR}" || true
    fi
    echo "ERROR: Failed to swap staged ${APP_NAME}.app into ${APP_DIR}." >&2
    exit 1
fi
if [[ -n "${BACKUP_APP_DIR}" && -e "${BACKUP_APP_DIR}" ]]; then
    rm -rf "${BACKUP_APP_DIR}"
    BACKUP_APP_DIR=""
fi

touch "${APP_DIR}"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "${APP_DIR}" >/dev/null 2>&1 || true

if [[ "${SKIP_DMG}" -eq 0 ]]; then
    DMG_NAME="${APP_NAME}_${APP_VERSION}_${ARCH}.dmg"
    DMG_PATH="${DIST_DIR}/${DMG_NAME}"
    STAGED_DMG_PATH="${TMP_WORK_DIR}/${DMG_NAME}"
    DMG_STAGE_DIR="${TMP_WORK_DIR}/dmg-stage"
    mkdir -p "${DMG_STAGE_DIR}"
    ditto "${APP_DIR}" "${DMG_STAGE_DIR}/${APP_NAME}.app"
    ln -s /Applications "${DMG_STAGE_DIR}/Applications"

    /usr/bin/hdiutil create \
        -volname "${APP_NAME} ${APP_VERSION}" \
        -srcfolder "${DMG_STAGE_DIR}" \
        -ov \
        -format UDZO \
        -imagekey zlib-level=9 \
        "${STAGED_DMG_PATH}"

    if [[ "${USE_DEVELOPER_SIGN}" -eq 1 ]]; then
        /usr/bin/codesign --force --timestamp --sign "${SIGN_IDENTITY}" "${STAGED_DMG_PATH}"
    fi
    if [[ "${NOTARIZE}" -eq 1 ]]; then
        xcrun notarytool submit "${STAGED_DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait
        xcrun stapler staple "${STAGED_DMG_PATH}"
        xcrun stapler validate "${STAGED_DMG_PATH}"
    fi

    mv -f "${STAGED_DMG_PATH}" "${DMG_PATH}"
    (cd "${DIST_DIR}" && /usr/bin/shasum -a 256 "${DMG_NAME}" > "${DMG_NAME}.sha256")
    echo "==> DMG ready: ${DMG_PATH}"
    echo "==> SHA-256:   ${DMG_PATH}.sha256"
fi
