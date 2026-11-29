#!/bin/bash
set -euo pipefail
PROJECT="$(cd "$(dirname "$0")/../.." && pwd)"
PYTHON="${ECOBEE_TEST_PYTHON:-$PROJECT/.build-app/venv/bin/python}"
[[ -x "$PYTHON" ]] || { echo 'Set ECOBEE_TEST_PYTHON to the existing app helper environment Python.' >&2; exit 1; }
[[ $# == 0 || ( $# == 1 && "$1" == --cleanup ) ]] || { echo 'Usage: run.sh [--cleanup]' >&2; exit 1; }
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
SDK="${ECOBEE_SDK:-$DEVELOPER_DIR/SDKs/MacOSX26.5.sdk}"
[[ -d "$SDK" ]] || SDK="$(xcrun --show-sdk-path)"
mkdir -p "$PROJECT/.build-app/second-controller-clang"
export CLANG_MODULE_CACHE_PATH="$PROJECT/.build-app/second-controller-clang"
swiftc -sdk "$SDK" "$PROJECT/tools/second-controller/KeychainProbe.swift" -o "$PROJECT/.build-app/KeychainProbe"
codesign --force --sign - --identifier local.ecobee.second-controller-probe "$PROJECT/.build-app/KeychainProbe"
exec "$PROJECT/.build-app/KeychainProbe" "$PYTHON" "$PROJECT/tools/second-controller/probe.py" "$@"
