#!/bin/bash
# Compiles the Cursor provider sources with the Swift unit tests, runs them,
# then checks the Python -> Swift contract: hook.py writes session files in a
# temporary HOME and the Swift reader must understand them.
set -euo pipefail

cd "$(dirname "$0")/.."

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR:-}"' EXIT

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos13.0"
SWIFTC_ARGS=(-parse-as-library)
# Same SDK choice as build.sh (see select-sdk.sh).
# shellcheck source=../../select-sdk.sh
source ../../select-sdk.sh
select_sdk "$TARGET" || exit 1
SWIFTC_ARGS+=("${SDK_FLAGS[@]}")

if [ -n "${SWIFT_MODULE_CACHE:-}" ]; then
  SWIFTC_ARGS+=(-module-cache-path "$SWIFT_MODULE_CACHE")
fi

BIN="$WORK_DIR/swift_tests"

# 1. The module itself, exactly as build.sh compiles it.
swiftc -O -parse-as-library -D EMBEDDED "${SDK_FLAGS[@]}" -target "$TARGET" \
  -emit-library -static -module-name CursorCore \
  -emit-module -emit-module-path "$WORK_DIR/CursorCore.swiftmodule" \
  -o "$WORK_DIR/libCursorCore.a" \
  Sources/*.swift

# 2. Unit tests, compiled with the sources (HubEmbedding.swift is EMBEDDED-only).
swiftc "${SWIFTC_ARGS[@]}" \
  -target "$TARGET" \
  -framework SwiftUI -framework AppKit -lsqlite3 \
  -o "$BIN" \
  Sources/Constants.swift \
  Sources/GrokQuota.swift \
  Sources/Models.swift \
  Sources/Store.swift \
  Sources/Usage.swift \
  Sources/UsageView.swift \
  Sources/MenuIcon.swift \
  Sources/Reveal.swift \
  Sources/PanelView.swift \
  tests/test_swift.swift

"$BIN"

# 3. Python -> Swift contract in an isolated temporary HOME.
CONTRACT_HOME="$WORK_DIR/contract-home"
mkdir -p "$CONTRACT_HOME"
hook() { # $1 = event, stdin = payload
  HOME="$CONTRACT_HOME" PYTHONDONTWRITEBYTECODE=1 python3 scripts/hook.py "$1" >/dev/null
}
echo '{"hook_event_name":"beforeSubmitPrompt","conversation_id":"contract-working","generation_id":"g1","workspace_roots":["/tmp/demo-contract"],"prompt":"hello"}' \
  | hook beforeSubmitPrompt
echo '{"hook_event_name":"beforeSubmitPrompt","conversation_id":"contract-done","generation_id":"g2","workspace_roots":["/tmp/demo-contract"]}' \
  | hook beforeSubmitPrompt
echo '{"hook_event_name":"stop","conversation_id":"contract-done","generation_id":"g2","status":"completed","loop_count":0}' \
  | hook stop
echo '{"hook_event_name":"stop","conversation_id":"contract-error","generation_id":"g3","status":"error","workspace_roots":["/tmp/demo-contract"]}' \
  | hook stop

"$BIN" --verify-contract "$CONTRACT_HOME/.cursor/cursor-bar/sessions"
