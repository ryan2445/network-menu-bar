#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "Running Network Menu Bar test suite..."

TMP_BIN="$(mktemp -t network-menu-bar-tests.XXXXXX)"
trap 'rm -f "$TMP_BIN"' EXIT

swiftc -parse-as-library "$ROOT_DIR/NetworkRateMonitor.swift" "$ROOT_DIR/UpdateManager.swift" "$SCRIPT_DIR/test.swift" -o "$TMP_BIN"
"$TMP_BIN"
