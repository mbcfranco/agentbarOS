#!/bin/bash
# Compiles and executes the zero-dependency Swift unit tests and the
# cross-language Python <-> Swift contract verification.
set -euo pipefail

cd "$(dirname "$0")/.."

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR:-}"' EXIT

ARCH="$(uname -m)"
SWIFTC_ARGS=(-parse-as-library)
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

# 2. Run cross-language Python -> Swift contract verification in an isolated temp CODEX_HOME
CONTRACT_CODEX="$WORK_DIR/contract-codex"
mkdir -p "$CONTRACT_CODEX/codex-bar"
cat > "$CONTRACT_CODEX/codex-bar/account-ids.json" <<'JSON'
{"acct-contract": "alice@example.com"}
JSON

python3 - "$CONTRACT_CODEX/state_5.sqlite" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, source TEXT, creator_account_id TEXT, name TEXT, title TEXT)")
conn.execute("INSERT INTO threads VALUES ('sess-contract-1', 'cli', 'acct-contract', '', 'Contract Check')")
conn.commit()
conn.close()
PY

CODEX_HOME="$CONTRACT_CODEX" python3 scripts/hook.py >/dev/null <<'JSON'
{
  "hook_event_name": "PermissionRequest",
  "session_id": "sess-contract-1",
  "cwd": "/tmp/demo-contract",
  "model": "gpt-5.3-codex",
  "tool_name": "Bash"
}
JSON

"$BIN" --verify-contract "$CONTRACT_CODEX"
