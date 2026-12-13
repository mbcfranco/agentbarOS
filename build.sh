#!/bin/bash
# Builds AIStatus.app: ONE menu bar item for Claude Code, Gemini (Antigravity)
# and Codex.
#
# Each provider is compiled as a Swift module straight from its own repository
# (claude-status, gemini-status, codex-status), from a committed git ref, so the
# code lives in one place only and a half-edited working tree of another agent
# never leaks into the build.
#
#   CLAUDE_REPO / GEMINI_REPO / CODEX_REPO   where each repo lives
#   CLAUDE_REF  / GEMINI_REF  / CODEX_REF    which ref to build (default: dev)
#
# Requires only: xcode-select --install
set -euo pipefail

cd "$(dirname "$0")"

CLAUDE_REPO="${CLAUDE_REPO:-$HOME/Desktop/ClaudeStatus}"
GEMINI_REPO="${GEMINI_REPO:-../gemini-status}"
CODEX_REPO="${CODEX_REPO:-../codex-status}"
CLAUDE_REF="${CLAUDE_REF:-dev}"
GEMINI_REF="${GEMINI_REF:-dev}"
CODEX_REF="${CODEX_REF:-dev}"

APP="AIStatus.app"
BIN_DIR="$APP/Contents/MacOS"
MIN_MACOS="13.0"
BUILD="build"

command -v swiftc >/dev/null || {
  echo "swiftc not found. Run: xcode-select --install" >&2
  exit 1
}

ARCH="$(uname -m)" # arm64 or x86_64
TARGET="${ARCH}-apple-macos${MIN_MACOS}"
# shellcheck source=select-sdk.sh
source ./select-sdk.sh
select_sdk "$TARGET" || exit 1

rm -rf "$BUILD" "$APP"
mkdir -p "$BUILD/src" "$BUILD/mod" "$BIN_DIR" "$APP/Contents/Resources"

# export <name> <repo> <ref> <paths...>: the committed files only.
export_src() {
  local name="$1" repo="$2" ref="$3"
  shift 3
  git -C "$repo" rev-parse --verify --quiet "$ref^{commit}" >/dev/null \
    || { echo "$repo: ref '$ref' not found" >&2; exit 1; }
  mkdir -p "$BUILD/src/$name"
  git -C "$repo" archive "$ref" -- "$@" | tar -x -C "$BUILD/src/$name"
  echo "  $name  $(git -C "$repo" rev-parse --short "$ref")  ($ref)"
}

echo "Sources:"
export_src claude "$CLAUDE_REPO" "$CLAUDE_REF" ClaudeBarLocal.swift HubEmbedding.swift
export_src gemini "$GEMINI_REPO" "$GEMINI_REF" Sources
export_src codex "$CODEX_REPO" "$CODEX_REF" Sources

# build_module <ModuleName> <files...>
build_module() {
  local module="$1"
  shift
  swiftc -O -parse-as-library -D EMBEDDED \
    "${SDK_FLAGS[@]}" -target "$TARGET" \
    -emit-library -static -module-name "$module" \
    -emit-module -emit-module-path "$BUILD/mod/$module.swiftmodule" \
    -o "$BUILD/mod/lib$module.a" \
    "$@"
}

echo "Compiling modules (${ARCH}, macOS ${MIN_MACOS}+)..."
build_module ClaudeCore "$BUILD/src/claude/ClaudeBarLocal.swift" "$BUILD/src/claude/HubEmbedding.swift"
build_module GeminiCore "$BUILD"/src/gemini/Sources/*.swift
build_module CodexCore "$BUILD"/src/codex/Sources/*.swift

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AIStatus</string>
  <key>CFBundleDisplayName</key><string>AIStatus</string>
  <key>CFBundleIdentifier</key><string>local.aistatus</string>
  <key>CFBundleExecutable</key><string>AIStatus</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <!-- LSUIElement: menu bar only, no Dock icon -->
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

echo "Compiling AIStatus..."
swiftc -O -parse-as-library \
  "${SDK_FLAGS[@]}" -target "$TARGET" \
  -I "$BUILD/mod" -L "$BUILD/mod" \
  -lClaudeCore -lGeminiCore -lCodexCore \
  -framework SwiftUI -framework AppKit -framework CryptoKit -lsqlite3 \
  -o "$BIN_DIR/AIStatus" \
  Sources/*.swift

# Clear extended attributes (iCloud Desktop / FinderInfo breaks codesign).
xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign - "$APP" 2>/dev/null \
  || { echo "codesign failed" >&2; exit 1; }
codesign -dv "$APP" 2>&1 | grep -E 'Identifier|Signature' || true

echo ""
echo "Ready:   $(pwd)/$APP"
echo "Install: ./install.sh"
