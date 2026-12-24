#!/bin/bash
# Seal a signed, provisioned companion into a built direct app without re-signing it.
set -euo pipefail
[[ $# == 2 ]] || { echo 'Usage: embed-apple-home.sh PARENT.app COMPANION.app' >&2; exit 1; }
PARENT="$1"
COMPANION="$2"
DESTINATION="$PARENT/Contents/Helpers/Ecobee Apple Home.app"
[[ -f "$PARENT/Contents/Info.plist" && -f "$COMPANION/Contents/Info.plist" ]] || { echo 'Both app bundles must exist.' >&2; exit 1; }
[[ ! -e "$DESTINATION" ]] || { echo 'The destination companion already exists; use a fresh parent build.' >&2; exit 1; }
[[ -f "$COMPANION/Contents/embedded.provisionprofile" ]] || { echo 'Apple Home requires provisioning. Compile-only/ad-hoc companions cannot be embedded.' >&2; exit 1; }
codesign --verify --deep --strict "$COMPANION"
CHECK=$(mktemp -d)
trap 'rm -rf "$CHECK"' EXIT
codesign -d --entitlements :- "$COMPANION" > "$CHECK/entitlements.plist" 2> "$CHECK/signature.txt"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.homekit' "$CHECK/entitlements.plist")" == true ]] || { echo 'Companion lacks its signed HomeKit entitlement.' >&2; exit 1; }
mkdir -p "$PARENT/Contents/Helpers"
ditto "$COMPANION" "$DESTINATION"
# No --deep here: the companion's Apple Development signature must survive.
codesign --force --sign - "$PARENT"
codesign --verify --deep --strict "$PARENT"
codesign --verify --strict "$DESTINATION"
