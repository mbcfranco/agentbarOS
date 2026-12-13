#!/bin/bash
# Installs GeminiStatus: Python scripts, global Antigravity hooks, CLI statusLine,
# and the macOS menu bar app.
#
# Safety guarantees:
#   - Validates JSON files BEFORE copying anything (aborts cleanly if invalid).
#   - Never overwrites user hooks or an existing custom statusLine.
#   - Creates timestamped backups and writes atomically.
#   - Idempotent: re-running never duplicates entries.
#
# Usage:
#   ./install.sh                 install (scripts + hooks + statusLine + app)
#   ./install.sh --autostart     same, plus /Applications + LaunchAgent on login
#   ./install.sh --scripts-only  install scripts + hooks + statusLine (skip app build/open)
#   ./install.sh --dry-run       preview changes without writing anything
#   ./install.sh --uninstall     remove only GeminiStatus entries and files
set -euo pipefail

cd "$(dirname "$0")"

AUTOSTART=0
DRY_RUN=0
UNINSTALL=0
SCRIPTS_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --autostart)    AUTOSTART=1 ;;
    --dry-run)      DRY_RUN=1 ;;
    --uninstall)    UNINSTALL=1 ;;
    --scripts-only) SCRIPTS_ONLY=1 ;;
    -h|--help)
      sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      echo "unknown argument: $arg (use --help)" >&2
      exit 1 ;;
  esac
done

STATE_DIR="$HOME/.gemini/gemini-bar"
HOOKS_FILE="$HOME/.gemini/config/hooks.json"
CLI_SETTINGS="$HOME/.gemini/antigravity-cli/settings.json"
AGENT="$HOME/Library/LaunchAgents/local.geminibar.plist"
APP="GeminiBarLocal.app"
INSTALLED_APP="/Applications/$APP"
LABEL="local.geminibar"

say()  { printf '%s\n' "$*"; }
step() { printf '\n\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

validate_json_file() {
  local path="$1"
  if [ -f "$path" ]; then
    python3 - "$path" <<'PY'
import json, sys
p = sys.argv[1]
text = open(p, encoding="utf-8").read()
if text.strip():
    obj = json.loads(text)
    if not isinstance(obj, dict):
        raise SystemExit("root is not a JSON object")
PY
  fi
}

merge_hooks_json() { # $1 = install|uninstall
  python3 - "$HOOKS_FILE" "$1" "$DRY_RUN" <<'PY'
import json, os, shutil, sys, time

path, mode, dry = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
HOOK_KEY = "gemini-status"
CMD = "python3 ~/.gemini/gemini-bar/hook.py"

DESIRED = {
    "enabled": True,
    "SessionStart": [{"type": "command", "command": CMD, "timeout": 10}],
    "PreInvocation": [{"type": "command", "command": CMD, "timeout": 10}],
    "PostInvocation": [{"type": "command", "command": CMD, "timeout": 10}],
    "PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": CMD, "timeout": 10}]}],
    "PostToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": CMD, "timeout": 10}]}],
    "Stop": [{"type": "command", "command": CMD, "timeout": 10}],
}

original = ""
root = {}
if os.path.exists(path):
    with open(path, encoding="utf-8") as fh:
        original = fh.read()
    if original.strip():
        try:
            root = json.loads(original)
        except ValueError as e:
            sys.stderr.write("ERROR: %s is not valid JSON (%s). Nothing changed.\n" % (path, e))
            sys.exit(1)
        if not isinstance(root, dict):
            sys.stderr.write("ERROR: %s root must be a JSON object. Nothing changed.\n" % path)
            sys.exit(1)

before = json.dumps(root, sort_keys=True)
if mode == "install":
    if HOOK_KEY in root:
        if root[HOOK_KEY] == DESIRED:
            print("  hooks.json: gemini-status already configured")
        else:
            root[HOOK_KEY] = DESIRED
            print("  hooks.json: gemini-status updated")
    else:
        root[HOOK_KEY] = DESIRED
        print("  hooks.json: gemini-status added (6 global events: CLI + IDE + App)")
else:
    if HOOK_KEY in root:
        del root[HOOK_KEY]
        print("  hooks.json: gemini-status removed (other hooks preserved)")
    else:
        print("  hooks.json: gemini-status was not registered")

after = json.dumps(root, sort_keys=True)
if after == before:
    print("  (hooks.json unchanged — not rewritten)")
    sys.exit(0)
if dry:
    print("  [dry-run] hooks.json NOT written")
    sys.exit(0)

if original:
    backup = "%s.bak.%s" % (path, time.strftime("%Y%m%d-%H%M%S"))
    shutil.copy2(path, backup)
    print("  backup: %s" % backup)

os.makedirs(os.path.dirname(path), exist_ok=True)
mode_bits = os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o600
tmp = "%s.tmp.%d.%s" % (path, os.getpid(), os.urandom(6).hex())
flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(tmp, flags, mode_bits)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(root, fh, indent=2, ensure_ascii=False)
        fh.write("\n")
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
os.replace(tmp, path)
print("  hooks.json: written")
PY
}

merge_cli_settings() { # $1 = install|uninstall
  python3 - "$CLI_SETTINGS" "$1" "$DRY_RUN" <<'PY'
import json, os, shutil, sys, time

path, mode, dry = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
MARK = "gemini-bar/statusline.py"
DESIRED = {
    "type": "command",
    "command": "python3 ~/.gemini/gemini-bar/statusline.py",
    "enabled": True,
    "stack_with_default": True,
}

original = ""
root = {}
if os.path.exists(path):
    with open(path, encoding="utf-8") as fh:
        original = fh.read()
    if original.strip():
        try:
            root = json.loads(original)
        except ValueError as e:
            sys.stderr.write("ERROR: %s is not valid JSON (%s). Nothing changed.\n" % (path, e))
            sys.exit(1)
        if not isinstance(root, dict):
            sys.stderr.write("ERROR: %s root must be a JSON object. Nothing changed.\n" % path)
            sys.exit(1)

before = json.dumps(root, sort_keys=True)
current = root.get("statusLine")

if mode == "install":
    if current is None:
        root["statusLine"] = DESIRED
        print("  statusLine: installed (stack_with_default: true)")
    elif isinstance(current, dict) and MARK in str(current.get("command", "")):
        print("  statusLine: already configured by GeminiStatus (preserved with your tweaks)")
    else:
        print(
            "  statusLine: EXISTING CUSTOM STATUSLINE DETECTED — preserved untouched.\n"
            "              current: %s\n"
            "              GeminiStatus will still work via agy CLI + hooks + IDE/App state."
            % (current.get("command", "?") if isinstance(current, dict) else current)
        )
else:
    if isinstance(current, dict) and MARK in str(current.get("command", "")):
        del root["statusLine"]
        print("  statusLine: removed")
    elif current is not None:
        print("  statusLine: belongs to another tool — preserved")
    else:
        print("  statusLine: not set")

after = json.dumps(root, sort_keys=True)
if after == before:
    print("  (settings.json unchanged — not rewritten)")
    sys.exit(0)
if dry:
    print("  [dry-run] settings.json NOT written")
    sys.exit(0)

if original:
    backup = "%s.bak.%s" % (path, time.strftime("%Y%m%d-%H%M%S"))
    shutil.copy2(path, backup)
    print("  backup: %s" % backup)

os.makedirs(os.path.dirname(path), exist_ok=True)
mode_bits = os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o600
tmp = "%s.tmp.%d.%s" % (path, os.getpid(), os.urandom(6).hex())
flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(tmp, flags, mode_bits)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(root, fh, indent=2, ensure_ascii=False)
        fh.write("\n")
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
os.replace(tmp, path)
print("  settings.json: written")
PY
}

# ------------------------------------------------------------------ uninstall

if [ "$UNINSTALL" = "1" ]; then
  say "Uninstalling GeminiStatus."
  [ "$DRY_RUN" = "1" ] && warn "dry-run mode: nothing will be modified."

  step "1/5  ~/.gemini/config/hooks.json"
  merge_hooks_json uninstall

  step "2/5  ~/.gemini/antigravity-cli/settings.json"
  merge_cli_settings uninstall

  step "3/5  LaunchAgent"
  if [ "$SCRIPTS_ONLY" = "1" ]; then
    say "  skipped (--scripts-only)"
  elif [ -f "$AGENT" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      say "  [dry-run] would unload and remove $AGENT"
    else
      launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
      rm -f "$AGENT"
      say "  removed"
    fi
  else
    say "  no LaunchAgent installed"
  fi

  step "4/5  App"
  if [ "$SCRIPTS_ONLY" = "1" ]; then
    say "  skipped (--scripts-only)"
  elif [ "$DRY_RUN" = "1" ]; then
    say "  [dry-run] would stop app and remove $INSTALLED_APP"
  else
    pkill -f "$APP/Contents/MacOS/GeminiBarLocal" 2>/dev/null || true
    rm -rf "$INSTALLED_APP"
    say "  stopped; $INSTALLED_APP removed (local bundle in repo kept)"
  fi

  step "5/5  Local state"
  if [ "$DRY_RUN" = "1" ]; then
    say "  [dry-run] would remove $STATE_DIR"
  else
    rm -rf "$STATE_DIR"
    say "  $STATE_DIR removed"
  fi

  say ""
  say "Done. Restart open Antigravity sessions so hooks unload completely."
  exit 0
fi

# -------------------------------------------------------------------- install

say "Installing GeminiStatus."
[ "$DRY_RUN" = "1" ] && warn "dry-run mode: nothing will be modified."

step "1/6  Prerequisites"

MACOS="$(sw_vers -productVersion)"
if [ "${MACOS%%.*}" -lt 13 ]; then
  die "macOS $MACOS detected. GeminiStatus requires macOS 13.0 or newer."
fi
say "  macOS $MACOS  ok"

command -v swiftc >/dev/null || die "swiftc not found. Run: xcode-select --install"
say "  swiftc        ok"

command -v python3 >/dev/null || die "python3 not found. Run: xcode-select --install"
say "  python3       ok"

if command -v agy >/dev/null; then
  say "  agy           ok"
else
  warn "  agy           NOT found in PATH — install Antigravity CLI for live quota polling"
fi

for f in scripts/hook.py scripts/statusline.py build.sh select-sdk.sh local.geminibar.plist; do
  [ -f "$f" ] || die "$f not found. Run ./install.sh from the repository root."
done

python3 -c "import ast
for f in ('scripts/hook.py', 'scripts/statusline.py'):
    ast.parse(open(f, encoding='utf-8').read(), f)" || die "Python script syntax check failed. Nothing installed."
say "  scripts       syntax ok"

validate_json_file "$HOOKS_FILE" 2>/dev/null \
  || die "  hooks.json is NOT valid JSON: $HOOKS_FILE — fix it before installing."
say "  hooks.json    ok"

validate_json_file "$CLI_SETTINGS" 2>/dev/null \
  || die "  settings.json is NOT valid JSON: $CLI_SETTINGS — fix it before installing."
say "  settings.json ok"

step "2/6  Scripts -> $STATE_DIR"
if [ "$DRY_RUN" = "1" ]; then
  say "  [dry-run] would copy scripts/hook.py and scripts/statusline.py to $STATE_DIR"
else
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  cp scripts/hook.py scripts/statusline.py "$STATE_DIR/"
  chmod 700 "$STATE_DIR/hook.py" "$STATE_DIR/statusline.py"
  say "  copied (directory 0700, scripts 0700)"
fi

step "3/6  ~/.gemini/config/hooks.json"
merge_hooks_json install

step "4/6  ~/.gemini/antigravity-cli/settings.json"
merge_cli_settings install

step "5/6  App"
if [ "$SCRIPTS_ONLY" = "1" ]; then
  say "  skipped (--scripts-only)"
elif [ "$DRY_RUN" = "1" ]; then
  say "  [dry-run] would run ./build.sh"
else
  ./build.sh >/dev/null || die "build failed. Run ./build.sh directly to inspect the error."
  say "  compiled: $(pwd)/$APP"
  pkill -f "$APP/Contents/MacOS/GeminiBarLocal" 2>/dev/null || true
fi

step "6/6  Auto-start"
if [ "$SCRIPTS_ONLY" = "1" ]; then
  say "  skipped (--scripts-only)"
elif [ "$AUTOSTART" = "1" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    say "  [dry-run] would install $INSTALLED_APP and bootstrap LaunchAgent"
  else
    rm -rf "$INSTALLED_APP"
    cp -R "$APP" /Applications/
    mkdir -p "$(dirname "$AGENT")"
    cp local.geminibar.plist "$AGENT"
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$AGENT"
    say "  $INSTALLED_APP + LaunchAgent loaded (starts on login)"
  fi
else
  say "  skipped (use --autostart to launch automatically on login)"
fi

if [ "$DRY_RUN" = "1" ]; then
  say ""
  say "Dry-run complete. Re-run without --dry-run to apply."
  exit 0
fi

if [ "$SCRIPTS_ONLY" != "1" ] && [ "$AUTOSTART" != "1" ]; then
  open "$APP"
fi

say ""
say "Done! Look for the Antigravity arch icon in your macOS menu bar."
say "Verify hooks inside agy CLI with: /hooks"
say "Uninstall anytime with:           ./install.sh --uninstall"
