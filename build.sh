#!/bin/bash
# Builds agentbarOS.app: ONE menu bar item for the AI coding tools you use
# (Claude Code, Gemini / Antigravity, Codex, Cursor).
#
# Each provider lives in Providers/<Name>/Sources and is compiled as its own
# Swift module (ClaudeCore, GeminiCore, ...); App/ is the menu bar app itself.
#
# Requires only: xcode-select --install
set -euo pipefail

cd "$(dirname "$0")"

APP="agentbarOS.app"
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
mkdir -p "$BUILD/mod" "$BIN_DIR" "$APP/Contents/Resources"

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

echo "Compiling provider modules (${ARCH}, macOS ${MIN_MACOS}+)..."
build_module ClaudeCore Providers/Claude/Sources/*.swift
build_module GeminiCore Providers/Gemini/Sources/*.swift
build_module CodexCore Providers/Codex/Sources/*.swift
build_module CursorCore Providers/Cursor/Sources/*.swift

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>agentbarOS</string>
  <key>CFBundleDisplayName</key><string>agentbarOS</string>
  <key>CFBundleIdentifier</key><string>io.github.mbcfranco.aistatus</string>
  <key>CFBundleExecutable</key><string>agentbarOS</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <!-- LSUIElement: menu bar only, no Dock icon -->
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

# Each provider's setup.py and hook scripts go in the bundle, so the app can
# set a tool up (Settings > Tools, onboarding) without the repo around.
for dir in Providers/*/; do
  name="$(basename "$dir")"
  dest="$APP/Contents/Resources/Providers/$name"
  if [ -f "$dir/setup.py" ]; then
    mkdir -p "$dest"
    cp "$dir/setup.py" "$dest/setup.py"
  fi
  if [ -d "$dir/scripts" ]; then
    mkdir -p "$dest"
    rsync -a --exclude '__pycache__' --exclude '*.pyc' "$dir/scripts/" "$dest/scripts/"
  fi
done

# Build the app icon (.icns) from pure vector geometry if iconutil is available.
if [ -f scripts/make-icon.swift ] && command -v iconutil >/dev/null; then
  swiftc -O "${SDK_FLAGS[@]}" -target "$TARGET" \
    -framework AppKit -o "$BUILD/make-icon" scripts/make-icon.swift
  "$BUILD/make-icon" "$BUILD/AppIcon.iconset"
  iconutil -c icns "$BUILD/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
fi

echo "Compiling agentbarOS..."
swiftc -O -parse-as-library \
  "${SDK_FLAGS[@]}" -target "$TARGET" \
  -I "$BUILD/mod" -L "$BUILD/mod" \
  -lClaudeCore -lGeminiCore -lCodexCore -lCursorCore \
  -framework SwiftUI -framework AppKit -framework CryptoKit -lsqlite3 \
  -o "$BIN_DIR/agentbarOS" \
  App/*.swift

# Clear extended attributes (iCloud Desktop / FinderInfo breaks codesign).
xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign - "$APP" 2>/dev/null \
  || { echo "codesign failed" >&2; exit 1; }
codesign -dv "$APP" 2>&1 | grep -E 'Identifier|Signature' || true

echo ""
echo "Ready:   $(pwd)/$APP"
echo "Install: ./install.sh"
