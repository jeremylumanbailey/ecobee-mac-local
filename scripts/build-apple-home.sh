#!/bin/bash
# A real HomeKit-enabled provisioning profile is required for live Home access.
set -euo pipefail
PROJECT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
BUILD="${ECOBEE_APPLE_HOME_BUILD_ROOT:-$PROJECT/.build-app/apple-home.noindex}"
CONFIGURATION="${ECOBEE_APPLE_HOME_CONFIGURATION:-Debug}"
SIGNING=()
case "${1:-}" in
    --compile-only)
        SIGNING=(CODE_SIGNING_ALLOWED=NO)
        ;;
    '')
        if [[ -z "${ECOBEE_APPLE_TEAM:-}" ]]; then
            echo 'Set ECOBEE_APPLE_TEAM to your paid Apple Developer team ID, or use --compile-only for build verification without Home access.' >&2
            exit 1
        fi
        SIGNING=("DEVELOPMENT_TEAM=$ECOBEE_APPLE_TEAM" CODE_SIGN_IDENTITY="Apple Development")
        ;;
    *) echo 'Usage: build-apple-home.sh [--compile-only]' >&2; exit 1 ;;
esac
mkdir -p "$BUILD"
xcodebuild -project "$PROJECT/EcobeeAppleHome.xcodeproj" -scheme EcobeeAppleHome \
    -configuration "$CONFIGURATION" -destination 'generic/platform=macOS,variant=Mac Catalyst' \
    -derivedDataPath "$BUILD" \
    "PRODUCT_BUNDLE_IDENTIFIER=${ECOBEE_APPLE_HOME_BUNDLE_ID:-us.endash.ecobee-local.apple-home}" \
    "${SIGNING[@]}" build
APP="$BUILD/Build/Products/$CONFIGURATION-maccatalyst/Ecobee Apple Home.app"
if [[ "${1:-}" == --compile-only ]]; then
    printf 'Compile-only output (NOT provisioned for Apple Home access): %s\n' "$APP"
else
    codesign --verify --deep --strict "$APP"
    [[ -f "$APP/Contents/embedded.provisionprofile" ]] || { echo 'Missing HomeKit provisioning profile; do not distribute or test Home access with this output.' >&2; exit 1; }
    printf 'Development build (registered Macs only): %s\n' "$APP"
fi
