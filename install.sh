#!/bin/bash
# Installs AIStatus (one menu bar item for Claude, Gemini and Codex) and turns
# off the three standalone menu bar apps it replaces.
#
#   ./install.sh              build, install to /Applications, start on login
#   ./install.sh --dry-run    show what would change
#   ./install.sh --uninstall  remove AIStatus and turn the three apps back on
#
# Nothing of the standalone apps is deleted: their LaunchAgents are only
# disabled (launchctl disable), their hooks and statusLine scripts keep running
# (AIStatus reads what they write), and --uninstall brings them back.
set -euo pipefail

cd "$(dirname "$0")"

DRY_RUN=0
UNINSTALL=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)   DRY_RUN=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help)   sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg (use --help)" >&2; exit 1 ;;
  esac
done

APP="AIStatus.app"
INSTALLED="/Applications/$APP"
LABEL="local.aistatus"
AGENTS="$HOME/Library/LaunchAgents"
AGENT="$AGENTS/$LABEL.plist"
DOMAIN="gui/$(id -u)"
# label:app bundle of each standalone app this one replaces
OLD=("local.claudebar:ClaudeBarLocal.app" "local.geminibar:GeminiBarLocal.app" "local.codexbar:CodexBarLocal.app")

say() { printf '%s\n' "$*"; }
run() {
  if [ "$DRY_RUN" = "1" ]; then say "  [dry-run] $*"; else "$@"; fi
}

if [ "$UNINSTALL" = "1" ]; then
  say "Removing AIStatus..."
  run launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  run rm -f "$AGENT"
  run pkill -f "$APP/Contents/MacOS/AIStatus" 2>/dev/null || true
  run rm -rf "$INSTALLED"
  say "Turning the standalone apps back on..."
  for entry in "${OLD[@]}"; do
    label="${entry%%:*}"
    run launchctl enable "$DOMAIN/$label"
    if [ -f "$AGENTS/$label.plist" ]; then
      run launchctl bootstrap "$DOMAIN" "$AGENTS/$label.plist" 2>/dev/null || true
      say "  $label on"
    else
      say "  $label: no LaunchAgent found, nothing to start"
    fi
  done
  say "Done."
  exit 0
fi

say "1/3  Build"
if [ "$DRY_RUN" = "1" ]; then
  say "  [dry-run] ./build.sh"
else
  ./build.sh >/dev/null || { echo "build failed: run ./build.sh to see why" >&2; exit 1; }
  say "  built $APP"
fi

say "2/3  Turn off the standalone menu bar apps (disabled, not deleted)"
for entry in "${OLD[@]}"; do
  label="${entry%%:*}"; bundle="${entry#*:}"
  run launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
  run launchctl disable "$DOMAIN/$label"
  run pkill -f "$bundle/Contents/MacOS/" 2>/dev/null || true
  say "  $label off"
done

say "3/3  Install and start AIStatus on login"
run launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
run pkill -f "$APP/Contents/MacOS/AIStatus" 2>/dev/null || true
run rm -rf "$INSTALLED"
run cp -R "$APP" /Applications/
run mkdir -p "$AGENTS"
run cp local.aistatus.plist "$AGENT"
run launchctl enable "$DOMAIN/$LABEL"
run launchctl bootstrap "$DOMAIN" "$AGENT"
say "  $INSTALLED (LaunchAgent $LABEL)"
say ""
say "Done. Undo with: ./install.sh --uninstall"
