#!/usr/bin/env bash
set -euo pipefail

APP_NAME="VelaShot"
BUNDLE_ID="app.velacloud.velashot"
RESOURCE_BUNDLE_NAME="VelaShot_VelaShot.bundle"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BUILD_CONFIG="debug"
NO_LAUNCH=0
SIGN_IDENTITY="${VELASHOT_SIGN_IDENTITY:-}"
SIGN_IDENTITY_EXPLICIT=0
if [[ -n "${SIGN_IDENTITY}" ]]; then
    SIGN_IDENTITY_EXPLICIT=1
fi

STAGE_DIR=""
BACKUP_APP_DIR=""
APP_DIR=""

cleanup_stage() {
    if [[ -n "${BACKUP_APP_DIR:-}" && -e "${BACKUP_APP_DIR}" && -n "${APP_DIR:-}" && ! -e "${APP_DIR}" ]]; then
        mv "${BACKUP_APP_DIR}" "${APP_DIR}" || true
    fi
    if [[ -n "${BACKUP_APP_DIR:-}" && -e "${BACKUP_APP_DIR}" ]]; then
        rm -rf "${BACKUP_APP_DIR}"
    fi
    if [[ -n "${STAGE_DIR:-}" && -d "${STAGE_DIR}" ]]; then
        rm -rf "${STAGE_DIR}"
    fi
}

on_signal() {
    cleanup_stage
    exit 130
}

trap cleanup_stage EXIT
trap on_signal INT TERM

usage() {
    cat <<'EOF'
Usage: scripts/run-dev.sh [options]

Build VelaShot via SwiftPM, assemble dist/VelaShot.app with stable code signing
(preserving macOS Screen Recording TCC grants across rebuilds), and optionally launch it.

Options:
  --release                  Build with `swift build -c release` (default: debug)
  --no-launch                Assemble and sign without launching dist/VelaShot.app
  --sign-identity <id>       Codesign identity (name, SHA-1 hash, or "-" for ad-hoc)
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --release)
            BUILD_CONFIG="release"
            shift
            ;;
        --no-launch)
            NO_LAUNCH=1
            shift
            ;;
        --sign-identity)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --sign-identity requires a value." >&2
                exit 1
            fi
            SIGN_IDENTITY="$2"
            SIGN_IDENTITY_EXPLICIT=1
            shift 2
            ;;
        --sign-identity=*)
            SIGN_IDENTITY="${1#*=}"
            SIGN_IDENTITY_EXPLICIT=1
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

cd "${REPO_ROOT}"

VERSION_FILE="${REPO_ROOT}/version.json"
INFO_PLIST_SRC="${REPO_ROOT}/Info.plist"
RESOURCES_SRC="${REPO_ROOT}/Sources/VelaShot/Resources"
ICNS_SRC="${RESOURCES_SRC}/VelaShot.icns"
MARK_SRC="${RESOURCES_SRC}/VelaShotMark.png"
TRAY_SRC="${RESOURCES_SRC}/VelaShotTray.png"
BRANDING_SCRIPT="${REPO_ROOT}/branding/generate.swift"

APP_VERSION="$(/usr/bin/python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["version"])' "${VERSION_FILE}")"
APP_BUILD="$(/usr/bin/python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["build"])' "${VERSION_FILE}")"

if [[ ! -f "${ICNS_SRC}" || ! -f "${MARK_SRC}" || ! -f "${TRAY_SRC}" ]]; then
    echo "==> Generating brand icons via branding/generate.swift..."
    swift "${BRANDING_SCRIPT}"
fi

echo "==> Building ${APP_NAME} (${BUILD_CONFIG})..."
if [[ "${BUILD_CONFIG}" == "release" ]]; then
    swift build -c release
    BIN_DIR="$(swift build -c release --show-bin-path)"
else
    swift build
    BIN_DIR="$(swift build --show-bin-path)"
fi

EXECUTABLE_SRC="${BIN_DIR}/${APP_NAME}"
RESOURCE_BUNDLE_SRC="${BIN_DIR}/${RESOURCE_BUNDLE_NAME}"

DIST_DIR="${REPO_ROOT}/dist"
APP_DIR="${DIST_DIR}/${APP_NAME}.app"
mkdir -p "${DIST_DIR}"

STAGE_DIR="$(mktemp -d "${DIST_DIR}/.${APP_NAME}.stage.XXXXXX")"
STAGED_APP_DIR="${STAGE_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${STAGED_APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
APP_PLIST="${CONTENTS_DIR}/Info.plist"

echo "==> Assembling ${APP_DIR} (v${APP_VERSION} build ${APP_BUILD})..."
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${EXECUTABLE_SRC}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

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

sign_adhoc() {
    /usr/bin/codesign --force --sign - --identifier "${BUNDLE_ID}" "${STAGED_APP_DIR}"
}

warn_adhoc_tcc() {
    echo "WARNING: Using ad-hoc code signature; macOS TCC Screen Recording permission may reset across rebuilds." >&2
    echo "         Create a local 'VelaShot Dev' / 'VelaCloud Dev' / 'Apple Development' certificate or pass --sign-identity to keep TCC grants stable." >&2
}

detect_local_identity() {
    local identities match
    identities="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null || true)"
    match="$(printf '%s\n' "${identities}" | awk -F'"' '/VelaShot Dev|VelaCloud Dev|Apple Development:|Developer ID Application:/ {
        hash = $1
        gsub(/^[[:space:]]*[0-9]+\)[[:space:]]+/, "", hash)
        gsub(/[[:space:]]+$/, "", hash)
        if (hash != "") { print hash "|" $2; exit }
    }')"
    printf '%s' "${match}"
}

SIGN_SUMMARY=""
if [[ "${SIGN_IDENTITY_EXPLICIT}" -eq 1 ]]; then
    if [[ "${SIGN_IDENTITY}" == "-" ]]; then
        sign_adhoc
        SIGN_SUMMARY="ad-hoc (${BUNDLE_ID})"
        warn_adhoc_tcc
    else
        /usr/bin/codesign --force --sign "${SIGN_IDENTITY}" "${STAGED_APP_DIR}"
        SIGN_SUMMARY="${SIGN_IDENTITY}"
    fi
else
    AUTO_MATCH="$(detect_local_identity)"
    if [[ -n "${AUTO_MATCH}" ]]; then
        AUTO_HASH="${AUTO_MATCH%%|*}"
        AUTO_LABEL="${AUTO_MATCH#*|}"
        if /usr/bin/codesign --force --sign "${AUTO_HASH}" "${STAGED_APP_DIR}"; then
            SIGN_SUMMARY="${AUTO_LABEL}"
        else
            sign_adhoc
            SIGN_SUMMARY="ad-hoc fallback (${BUNDLE_ID})"
            warn_adhoc_tcc
        fi
    else
        sign_adhoc
        SIGN_SUMMARY="ad-hoc (${BUNDLE_ID})"
        warn_adhoc_tcc
    fi
fi

/usr/bin/codesign --verify --strict --verbose=2 "${STAGED_APP_DIR}"

stop_running_dev_instance() {
    local target_exec="${APP_DIR}/Contents/MacOS/${APP_NAME}"
    local pids pid alive attempt
    pids="$(/bin/ps -axo pid=,command= | awk -v target="${target_exec}" '{
        pid = $1
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
        if ($0 == target || index($0, target " ") == 1) {
            print pid
        }
    }')"
    if [[ -z "${pids}" ]]; then
        return 0
    fi

    echo "==> Stopping running dev instance at ${target_exec}..."
    for pid in ${pids}; do
        kill -TERM "${pid}" 2>/dev/null || true
    done

    for attempt in $(seq 1 50); do
        alive=0
        for pid in ${pids}; do
            if kill -0 "${pid}" 2>/dev/null; then
                alive=1
                break
            fi
        done
        if [[ "${alive}" -eq 0 ]]; then
            return 0
        fi
        sleep 0.1
    done

    echo "WARNING: Dev instance did not exit within 5s after SIGTERM; forcing termination." >&2
    for pid in ${pids}; do
        if kill -0 "${pid}" 2>/dev/null; then
            kill -KILL "${pid}" 2>/dev/null || true
        fi
    done
    sleep 0.2
}

if [[ "${NO_LAUNCH}" -eq 0 ]]; then
    stop_running_dev_instance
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

APP_SIZE_KB="$(du -sk "${APP_DIR}" | awk '{print $1}')"
APP_SIZE_MB="$(awk -v kb="${APP_SIZE_KB}" 'BEGIN { printf "%.2f", kb / 1024.0 }')"

echo ""
echo "Built ${APP_NAME}.app successfully:"
echo "  Path:    ${APP_DIR}"
echo "  Version: ${APP_VERSION} (${APP_BUILD}) [${BUILD_CONFIG}]"
echo "  Size:    ${APP_SIZE_MB} MB"
echo "  Signed:  ${SIGN_SUMMARY}"

if [[ "${NO_LAUNCH}" -eq 0 ]]; then
    echo "==> Launching ${APP_DIR}..."
    open "${APP_DIR}"
else
    echo "==> Skipping launch (--no-launch)."
fi
