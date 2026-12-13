#!/bin/bash
# Installs CodexStatus: Python hook script, global Codex hooks (~/.codex/hooks.json),
# and the macOS menu bar app.
#
# Safety guarantees:
#   - Validates hooks.json BEFORE copying anything (aborts cleanly if invalid).
#   - Never overwrites user hooks; merges only CodexStatus entries cleanly.
#   - Creates timestamped backups and writes atomically.
#   - Idempotent: re-running never duplicates entries.
#
# Usage:
#   ./install.sh                 install (scripts + hooks + app)
#   ./install.sh --autostart     same, plus /Applications + LaunchAgent on login
#   ./install.sh --scripts-only  install scripts + hooks (skip app build/open)
#   ./install.sh --dry-run       preview changes without writing anything
#   ./install.sh --uninstall     remove only CodexStatus entries and files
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

CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
STATE_DIR="$CODEX_DIR/codex-bar"
HOOKS_FILE="$CODEX_DIR/hooks.json"
AGENT="$HOME/Library/LaunchAgents/local.codexbar.plist"
APP="CodexBarLocal.app"
INSTALLED_APP="/Applications/$APP"
LABEL="local.codexbar"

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
import copy, json, os, shutil, sys, time

path, mode, dry = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
MARK = "codex-bar/hook.py"
CMD = "python3 ~/.codex/codex-bar/hook.py"

DESIRED_EVENTS = {
    "SessionStart": {
        "hooks": [{"type": "command", "command": CMD, "timeout": 10}],
    },
    "UserPromptSubmit": {
        "hooks": [{"type": "command", "command": CMD, "timeout": 10}],
    },
    "PreToolUse": {
        "matcher": "*",
        "hooks": [{"type": "command", "command": CMD, "timeout": 10}],
    },
    "PermissionRequest": {
        "matcher": "*",
        "hooks": [{"type": "command", "command": CMD, "timeout": 10}],
    },
    "PostToolUse": {
        "matcher": "*",
        "hooks": [{"type": "command", "command": CMD, "timeout": 10}],
    },
    "Stop": {
        "hooks": [{"type": "command", "command": CMD, "timeout": 10}],
    },
    "SessionEnd": {
        "hooks": [{"type": "command", "command": CMD, "timeout": 3}],
    },
}


def is_our_handler(handler):
    return isinstance(handler, dict) and MARK in str(handler.get("command", ""))


def entry_has_ours(entry):
    if not isinstance(entry, dict):
        return False
    handlers = entry.get("hooks")
    if isinstance(handlers, list):
        return any(is_our_handler(h) for h in handlers)
    return is_our_handler(entry)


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
hooks_map = root.get("hooks")
if hooks_map is None:
    hooks_map = {}
elif not isinstance(hooks_map, dict):
    sys.stderr.write("ERROR: %s 'hooks' field must be a JSON object. Nothing changed.\n" % path)
    sys.exit(1)

if mode == "install":
    added = 0
    updated = 0
    for event_name, desired_entry in DESIRED_EVENTS.items():
        entries = hooks_map.get(event_name)
        if entries is None:
            entries = []
        elif not isinstance(entries, list):
            sys.stderr.write(
                "ERROR: %s hooks.%s must be a JSON array. Nothing changed.\n" % (path, event_name)
            )
            sys.exit(1)

        found_idx = None
        for idx, item in enumerate(entries):
            if entry_has_ours(item):
                found_idx = idx
                break

        if found_idx is None:
            entries.append(copy.deepcopy(desired_entry))
            added += 1
        elif entries[found_idx] != desired_entry:
            # If user bundled other handlers inside the same matcher block, strip only ours
            # and keep theirs intact.
            existing_handlers = entries[found_idx].get("hooks")
            if isinstance(existing_handlers, list):
                others = [h for h in existing_handlers if not is_our_handler(h)]
                if others:
                    entries[found_idx]["hooks"] = others
                    entries.append(copy.deepcopy(desired_entry))
                else:
                    entries[found_idx] = copy.deepcopy(desired_entry)
            else:
                entries[found_idx] = copy.deepcopy(desired_entry)
            updated += 1
        hooks_map[event_name] = entries

    root["hooks"] = hooks_map
    if added == 0 and updated == 0:
        print("  hooks.json: codex-status already configured")
    else:
        print("  hooks.json: codex-status configured (%d added, %d updated; 7 global events)" % (added, updated))
else:
    removed = 0
    for event_name in list(hooks_map.keys()):
        entries = hooks_map.get(event_name)
        if not isinstance(entries, list):
            continue
        kept = []
        for item in entries:
            if not entry_has_ours(item):
                kept.append(item)
                continue
            removed += 1
            handlers = item.get("hooks") if isinstance(item, dict) else None
            if isinstance(handlers, list):
                others = [h for h in handlers if not is_our_handler(h)]
                if others:
                    cleaned = dict(item)
                    cleaned["hooks"] = others
                    kept.append(cleaned)
        if kept:
            hooks_map[event_name] = kept
        else:
            del hooks_map[event_name]

    if "hooks" in root:
        if hooks_map:
            root["hooks"] = hooks_map
        else:
            del root["hooks"]

    if removed > 0:
        print("  hooks.json: codex-status removed (%d event entries; other hooks preserved)" % removed)
    else:
        print("  hooks.json: codex-status was not registered")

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

# ------------------------------------------------------------------ uninstall

if [ "$UNINSTALL" = "1" ]; then
  say "Uninstalling CodexStatus."
  [ "$DRY_RUN" = "1" ] && warn "dry-run mode: nothing will be modified."

  step "1/4  $HOOKS_FILE"
  merge_hooks_json uninstall

  step "2/4  LaunchAgent"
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

  step "3/4  App"
  if [ "$SCRIPTS_ONLY" = "1" ]; then
    say "  skipped (--scripts-only)"
  elif [ "$DRY_RUN" = "1" ]; then
    say "  [dry-run] would stop app and remove $INSTALLED_APP"
  else
    pkill -f "$APP/Contents/MacOS/CodexBarLocal" 2>/dev/null || true
    rm -rf "$INSTALLED_APP"
    say "  stopped; $INSTALLED_APP removed (local bundle in repo kept)"
  fi

  step "4/4  Local state"
  if [ "$DRY_RUN" = "1" ]; then
    say "  [dry-run] would remove $STATE_DIR"
  else
    rm -rf "$STATE_DIR"
    say "  $STATE_DIR removed"
  fi

  say ""
  say "Done. Restart open Codex sessions so hooks unload completely."
  exit 0
fi

# -------------------------------------------------------------------- install

say "Installing CodexStatus."
[ "$DRY_RUN" = "1" ] && warn "dry-run mode: nothing will be modified."

step "1/5  Prerequisites"

MACOS="$(sw_vers -productVersion)"
if [ "${MACOS%%.*}" -lt 13 ]; then
  die "macOS $MACOS detected. CodexStatus requires macOS 13.0 or newer."
fi
say "  macOS $MACOS  ok"

command -v swiftc >/dev/null || die "swiftc not found. Run: xcode-select --install"
say "  swiftc        ok"

command -v python3 >/dev/null || die "python3 not found. Run: xcode-select --install"
say "  python3       ok"

if command -v codex >/dev/null; then
  say "  codex         ok"
else
  warn "  codex         NOT found in PATH — install OpenAI Codex CLI for live quota polling"
fi

for f in scripts/hook.py build.sh select-sdk.sh local.codexbar.plist; do
  [ -f "$f" ] || die "$f not found. Run ./install.sh from the repository root."
done

python3 -c "import ast
ast.parse(open('scripts/hook.py', encoding='utf-8').read(), 'scripts/hook.py')" \
  || die "Python script syntax check failed. Nothing installed."
say "  scripts       syntax ok"

validate_json_file "$HOOKS_FILE" 2>/dev/null \
  || die "  hooks.json is NOT valid JSON: $HOOKS_FILE — fix it before installing."
say "  hooks.json    ok"

step "2/5  Scripts -> $STATE_DIR"
if [ "$DRY_RUN" = "1" ]; then
  say "  [dry-run] would copy scripts/hook.py to $STATE_DIR"
else
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  cp scripts/hook.py "$STATE_DIR/"
  chmod 700 "$STATE_DIR/hook.py"
  say "  copied (directory 0700, script 0700)"
fi

step "3/5  $HOOKS_FILE"
merge_hooks_json install

step "4/5  App"
if [ "$SCRIPTS_ONLY" = "1" ]; then
  say "  skipped (--scripts-only)"
elif [ "$DRY_RUN" = "1" ]; then
  say "  [dry-run] would run ./build.sh"
else
  ./build.sh >/dev/null || die "build failed. Run ./build.sh directly to inspect the error."
  say "  compiled: $(pwd)/$APP"
  pkill -f "$APP/Contents/MacOS/CodexBarLocal" 2>/dev/null || true
fi

step "5/5  Auto-start"
if [ "$SCRIPTS_ONLY" = "1" ]; then
  say "  skipped (--scripts-only)"
elif [ "$AUTOSTART" = "1" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    say "  [dry-run] would install $INSTALLED_APP and bootstrap LaunchAgent"
  else
    rm -rf "$INSTALLED_APP"
    cp -R "$APP" /Applications/
    mkdir -p "$(dirname "$AGENT")"
    cp local.codexbar.plist "$AGENT"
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
say "Done! Look for the Codex cloud icon in your macOS menu bar."
say "Trust the hooks once inside Codex CLI with: /hooks"
say "Uninstall anytime with:                     ./install.sh --uninstall"
