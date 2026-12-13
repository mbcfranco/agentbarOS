#!/bin/bash
# Compiles and runs the app-level unit tests (no provider modules needed):
#   test_priority.swift   bar slots and the tab the panel opens on
#   test_app_logic.swift  enabled providers, panel mode, preference migration,
#                         setup.py JSON contract and runner
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:-}"' EXIT
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos13.0"
# shellcheck source=../select-sdk.sh
source ./select-sdk.sh
select_sdk "$TARGET" || exit 1

PURE=(App/Providers.swift App/Priority.swift)

swiftc -parse-as-library "${SDK_FLAGS[@]}" -target "$TARGET" \
  -o "$WORK/test_priority" "${PURE[@]}" tests/test_priority.swift
swiftc -parse-as-library "${SDK_FLAGS[@]}" -target "$TARGET" \
  -o "$WORK/test_app_logic" "${PURE[@]}" App/Migration.swift App/SetupRunner.swift \
  tests/test_app_logic.swift

"$WORK/test_priority"
"$WORK/test_app_logic"
