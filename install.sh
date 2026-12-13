#!/bin/bash
# Installs agentbarOS, the menu bar app for Claude Code, Gemini (Antigravity),
# Codex and Cursor. The app's first-run window then sets up each tool you use
# (its hooks and statusLine), through Providers/<Name>/setup.py.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

  (no option)        build, install /Applications/agentbarOS.app and open it
  --autostart        also start agentbarOS on login (LaunchAgent
                     io.github.mbcfranco.aistatus)
  --uninstall        remove the app and its LaunchAgent, and remove the
                     agentbarOS hooks/statusLine from every tool
  --keep-hooks       with --uninstall: leave the tools' hooks in place
  --migrate-legacy   turn off the LaunchAgents of the older standalone apps
                     (local.aistatus, local.claudebar, local.geminibar,
                     local.codexbar): bootout + launchctl disable, files kept
  --dry-run          print what would be done, change nothing
  -h, --help         show this help

Session data of the tools (~/.claude/claude-bar, ~/.gemini/gemini-bar,
~/.codex/codex-bar, ~/.cursor/cursor-bar) is never deleted by this script.
EOF
}

AUTOSTART=0
UNINSTALL=0
KEEP_HOOKS=0
MIGRATE=0
DRY_RUN=0

for arg in "$@"; do
  case "$arg" in
    --autostart)      AUTOSTART=1 ;;
    --uninstall)      UNINSTALL=1 ;;
    --keep-hooks)     KEEP_HOOKS=1 ;;
    --migrate-legacy) MIGRATE=1 ;;
    --dry-run)        DRY_RUN=1 ;;
    -h|--help)        usage; exit 0 ;;
    *) echo "unknown option: $arg (see ./install.sh --help)" >&2; exit 1 ;;
  esac
done

if [ "$KEEP_HOOKS" = "1" ] && [ "$UNINSTALL" = "0" ]; then
  echo "--keep-hooks only applies to --uninstall" >&2
  exit 1
fi
if [ "$AUTOSTART" = "1" ] && [ "$UNINSTALL" = "1" ]; then
  echo "--autostart and --uninstall cannot be combined" >&2
  exit 1
fi

cd "$(dirname "$0")"

APP="agentbarOS.app"
INSTALLED="/Applications/$APP"
# The app was called AIStatus before: its copy goes away on install/uninstall.
OLD_APP="AIStatus.app"
OLD_INSTALLED="/Applications/$OLD_APP"
LABEL="io.github.mbcfranco.aistatus"
AGENTS="$HOME/Library/LaunchAgents"
AGENT="$AGENTS/$LABEL.plist"
DOMAIN="gui/$(id -u)"
LEGACY_LABELS=(local.aistatus local.claudebar local.geminibar local.codexbar)

# A run with a temporary HOME (how this script is tested) must not reach what
# lives outside that HOME: /Applications, launchd, running processes.
REAL_HOME="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
SANDBOXED=0
if [ -z "$REAL_HOME" ] || [ "$HOME" != "$REAL_HOME" ]; then
  SANDBOXED=1
fi

if [ -x /usr/bin/python3 ]; then
  PY=/usr/bin/python3
else
  PY="$(command -v python3 || true)"
fi

say()  { printf '%s\n' "$*"; }
# done_say: report an action that was carried out (silent in a dry run, where
# run/sys_run already printed it).
done_say() { if [ "$DRY_RUN" = "0" ]; then say "$@"; fi; }
sys_done_say() { if [ "$DRY_RUN" = "0" ] && [ "$SANDBOXED" = "0" ]; then say "$@"; fi; }
step() { printf '\n%s\n' "$*"; }
die()  { printf '%s\n' "$*" >&2; exit 1; }

# run: an action inside HOME. sys_run: an action outside it (or on launchd /
# running processes), skipped when HOME is not the real home.
run() {
  if [ "$DRY_RUN" = "1" ]; then say "  [dry-run] $*"; return 0; fi
  "$@"
}
sys_run() {
  if [ "$DRY_RUN" = "1" ]; then say "  [dry-run] $*"; return 0; fi
  if [ "$SANDBOXED" = "1" ]; then say "  [skipped, HOME is not the real home] $*"; return 0; fi
  "$@"
}

legacy_found() {
  local label
  for label in "${LEGACY_LABELS[@]}"; do
    if [ -f "$AGENTS/$label.plist" ]; then printf '%s\n' "$label"; fi
  done
}

legacy_step() {
  local found=() label
  while IFS= read -r label; do found+=("$label"); done < <(legacy_found)
  if [ "${#found[@]}" -eq 0 ]; then
    say "  none found"
    return 0
  fi
  if [ "$MIGRATE" = "0" ]; then
    say "  found LaunchAgents of the older standalone apps: ${found[*]}"
    say "  they may still run next to agentbarOS. Turn them off (files are kept) with:"
    say "    ./install.sh --migrate-legacy"
    return 0
  fi
  for label in "${found[@]}"; do
    sys_run launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
    sys_run launchctl disable "$DOMAIN/$label"
    sys_done_say "  $label: stopped and disabled ($AGENTS/$label.plist kept;"
    sys_done_say "    undo with: launchctl enable $DOMAIN/$label)"
  done
}

provider_uninstall() {
  local setup name out summary
  [ -n "$PY" ] || die "python3 not found: cannot remove the tools' hooks (use --keep-hooks to skip)"
  for setup in Providers/*/setup.py; do
    [ -f "$setup" ] || continue
    name="$(basename "$(dirname "$setup")")"
    if [ "$DRY_RUN" = "1" ]; then
      say "  [dry-run] $PY $setup uninstall"
      continue
    fi
    if out="$("$PY" "$setup" uninstall)"; then
      summary="$(printf '%s' "$out" | "$PY" -c 'import json, sys
d = json.load(sys.stdin)
print("%d change(s), %d backup(s)" % (len(d.get("changes", [])), len(d.get("backups", []))))' 2>/dev/null || echo "done")"
      say "  $name: $summary"
    else
      summary="$(printf '%s' "$out" | "$PY" -c 'import json, sys
print(json.load(sys.stdin).get("error", "failed"))' 2>/dev/null || echo "failed")"
      say "  $name: NOT changed: $summary"
    fi
  done
}

if [ "$DRY_RUN" = "1" ]; then say "Dry run: nothing will be changed."; fi
if [ "$SANDBOXED" = "1" ]; then
  say "HOME is not the real home: /Applications, launchctl and running apps are left alone."
fi

# ------------------------------------------------------------------ uninstall

if [ "$UNINSTALL" = "1" ]; then
  say "Removing agentbarOS."

  step "1/3  LaunchAgent $LABEL"
  if [ -f "$AGENT" ]; then
    sys_run launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    run rm -f "$AGENT"
    done_say "  removed"
  else
    say "  not installed"
  fi

  step "2/3  App"
  sys_run pkill -f "$APP/Contents/MacOS/agentbarOS" 2>/dev/null || true
  sys_run pkill -f "$OLD_APP/Contents/MacOS/AIStatus" 2>/dev/null || true
  [ -d "$OLD_INSTALLED" ] && sys_run rm -rf "$OLD_INSTALLED"
  if [ -d "$INSTALLED" ]; then
    sys_run rm -rf "$INSTALLED"
    sys_done_say "  $INSTALLED removed"
  else
    say "  $INSTALLED not found"
  fi

  step "3/3  Hooks and statusLine of each tool"
  if [ "$KEEP_HOOKS" = "1" ]; then
    say "  kept (--keep-hooks)"
  else
    provider_uninstall
    say "  session data kept; restart open sessions so the hooks unload"
  fi

  if [ "$MIGRATE" = "1" ]; then
    step "Legacy LaunchAgents"
    legacy_step
  fi
  say ""
  say "Done."
  exit 0
fi

# -------------------------------------------------------------------- install

say "Installing agentbarOS."

step "1/5  Prerequisites"
MACOS="$(sw_vers -productVersion)"
[ "${MACOS%%.*}" -ge 13 ] || die "macOS $MACOS: agentbarOS needs macOS 13 or newer."
say "  macOS $MACOS"
command -v swiftc >/dev/null || die "swiftc not found. Run: xcode-select --install"
say "  swiftc"
[ -n "$PY" ] || die "python3 not found. Run: xcode-select --install"
say "  python3 ($PY)"
if [ ! -f build.sh ] || [ ! -f "$LABEL.plist" ]; then
  die "Run ./install.sh from the agentbarOS repository."
fi

step "2/5  Older standalone apps"
legacy_step

step "3/5  Build"
if [ "$DRY_RUN" = "1" ]; then
  say "  [dry-run] ./build.sh"
else
  ./build.sh >/dev/null || die "Build failed. Run ./build.sh to see why."
  say "  built $APP"
fi

step "4/5  Install to /Applications"
sys_run pkill -f "$APP/Contents/MacOS/agentbarOS" 2>/dev/null || true
sys_run pkill -f "$OLD_APP/Contents/MacOS/AIStatus" 2>/dev/null || true
if [ -d "$OLD_INSTALLED" ]; then
  sys_run rm -rf "$OLD_INSTALLED"
  sys_done_say "  removed the old $OLD_INSTALLED"
fi
sys_run rm -rf "$INSTALLED"
sys_run cp -R "$APP" /Applications/
sys_done_say "  $INSTALLED"

step "5/5  Start on login"
if [ "$AUTOSTART" = "1" ]; then
  run mkdir -p "$AGENTS"
  run cp "$LABEL.plist" "$AGENT"
  sys_run launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  sys_run launchctl enable "$DOMAIN/$LABEL"
  sys_run launchctl bootstrap "$DOMAIN" "$AGENT"
  sys_done_say "  LaunchAgent $LABEL loaded (starts agentbarOS now and on login)"
elif [ -f "$AGENT" ]; then
  say "  LaunchAgent $LABEL already installed: left as is"
  sys_run open "$INSTALLED"
else
  say "  skipped (use --autostart to start on login)"
  sys_run open "$INSTALLED"
fi

say ""
say "Done. agentbarOS is in the menu bar (no Dock icon); its first-run window sets"
say "up the tools you use. Undo with: ./install.sh --uninstall"
