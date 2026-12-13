#!/bin/bash
# Compiles and executes the zero-dependency Swift unit tests and the
# cross-language Python <-> Swift contract verification.
set -euo pipefail

cd "$(dirname "$0")/.."

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR:-}"' EXIT

ARCH="$(uname -m)"
SWIFTC_ARGS=(-parse-as-library)
# Same SDK choice as build.sh (see select-sdk.sh).
# shellcheck source=select-sdk.sh
source ../../select-sdk.sh
select_sdk "${ARCH}-apple-macos13.0" || exit 1
SWIFTC_ARGS+=("${SDK_FLAGS[@]}")

if [ -n "${SWIFT_MODULE_CACHE:-}" ]; then
  SWIFTC_ARGS+=(-module-cache-path "$SWIFT_MODULE_CACHE")
fi

BIN="$WORK_DIR/swift_tests"

swiftc "${SWIFTC_ARGS[@]}" \
  -target "${ARCH}-apple-macos13.0" \
  -framework SwiftUI -framework AppKit -framework CryptoKit \
  -lsqlite3 \
  -o "$BIN" \
  Sources/Constants.swift \
  Sources/Models.swift \
  Sources/DataSources.swift \
  Sources/CostScanner.swift \
  Sources/Reveal.swift \
  Sources/Store.swift \
  Sources/Localization.swift \
  Sources/MenuIcon.swift \
  tests/test_swift.swift

# 1. Run pure Swift unit tests
"$BIN"

# 2. Run cross-language Python -> Swift contract verification in an isolated temp HOME
CONTRACT_HOME="$WORK_DIR/contract-home"
mkdir -p "$CONTRACT_HOME/.gemini"
cat > "$CONTRACT_HOME/.gemini/google_accounts.json" <<'JSON'
{"active": "alice@example.com", "old": ["bob@example.com"]}
JSON

HOME="$CONTRACT_HOME" python3 scripts/statusline.py >/dev/null <<'JSON'
{
  "conversation_id": "conv-cli-1",
  "conversation_title": "Contract Check",
  "cwd": "/tmp/demo-contract",
  "workspace": {"current_dir": "/tmp/demo-contract"},
  "model": {"id": "gemini-3-pro", "display_name": "Gemini 3 Pro"},
  "context_window": {"used_percentage": 24.6},
  "email": "alice@example.com",
  "plan_tier": "Pro",
  "agent_state": "working",
  "cost": {"total_usd": 0.42},
  "quota": {
    "gemini-5h": {"remaining_fraction": 0.75, "reset_time": "2099-01-01T00:00:00Z"},
    "gemini-weekly": {"remaining_fraction": 0.40, "reset_time": "2099-01-08T00:00:00Z"},
    "3p-5h": {"remaining_fraction": 0.90, "reset_time": "2099-01-01T00:00:00Z"}
  }
}
JSON

HOME="$CONTRACT_HOME" python3 scripts/hook.py >/dev/null <<JSON
{
  "hookEventName": "PreToolUse",
  "conversationId": "conv-hook-sub",
  "rootConversationId": "conv-hook-root",
  "cwd": "/tmp/demo-hook",
  "transcriptPath": "$CONTRACT_HOME/.gemini/antigravity-cli/brain/conv-hook-sub/.system_generated/logs/transcript.jsonl",
  "toolCall": {"id": "t1", "name": "ask_question", "args": {"questions": []}}
}
JSON

"$BIN" --verify-contract "$CONTRACT_HOME"
