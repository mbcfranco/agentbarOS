#!/usr/bin/env python3
"""agentbarOS setup for Codex.

Registers the agentbarOS hook in Codex's global hooks file and copies the hook
script into the provider's state dir. Implements the setup contract in
docs/ARCHITECTURE.md section 2:

    python3 setup.py detect|status|plan|install|uninstall [--purge]

Prints exactly one JSON object on stdout. Exit code 0 on success, 1 on failure.

What install touches:
    ~/.codex/codex-bar/hook.py   copy of scripts/hook.py
    ~/.codex/hooks.json          one agentbarOS handler per event; the user's own
                                 hooks are never changed

Self-contained on purpose (stdlib only, no shared module): the app runs each
provider's setup.py on its own.
"""

import copy
import json
import os
import shutil
import stat
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS_SRC = os.path.join(HERE, "scripts")
SCRIPTS = ("hook.py",)

# Marker: any handler whose command contains this is agentbarOS's (it is also
# what the older standalone CodexStatus app wrote, so its install is ours too).
MARK = "codex-bar/hook.py"
CMD = "python3 ~/.codex/codex-bar/hook.py"


def desired_events():
    def entry(timeout, matcher=None):
        out = {}
        if matcher is not None:
            out["matcher"] = matcher
        out["hooks"] = [{"type": "command", "command": CMD, "timeout": timeout}]
        return out

    return {
        "SessionStart": entry(10),
        "UserPromptSubmit": entry(10),
        "PreToolUse": entry(10, "*"),
        "PermissionRequest": entry(10, "*"),
        "PostToolUse": entry(10, "*"),
        "Stop": entry(10),
        "SessionEnd": entry(3),
    }


class SetupError(Exception):
    pass


# --------------------------------------------------------------------- paths


def home():
    value = os.environ.get("HOME", "").strip()
    if not value or not os.path.isabs(value):
        raise SetupError("HOME is not set to an absolute path")
    return value


def codex_dir():
    return os.path.join(home(), ".codex")


def state_dir():
    return os.path.join(codex_dir(), "codex-bar")


def hooks_file():
    return os.path.join(codex_dir(), "hooks.json")


def tilde(path):
    h = home()
    if path == h:
        return "~"
    if path.startswith(h + os.sep):
        return "~" + path[len(h):]
    return path


# ------------------------------------------------------------- file helpers


def read_json_object(path):
    """Return the JSON object stored at path ({} if absent or empty).

    Raises SetupError for anything that is not a JSON object, so the caller
    aborts before writing anything. Messages never include file contents.
    """
    if not os.path.lexists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
    except (OSError, UnicodeDecodeError) as exc:
        raise SetupError("%s could not be read (%s). Nothing was changed."
                         % (tilde(path), exc.__class__.__name__))
    if not text.strip():
        return {}
    try:
        root = json.loads(text)
    except ValueError as exc:
        where = ""
        if hasattr(exc, "lineno"):
            where = " (line %d, column %d)" % (exc.lineno, exc.colno)
        raise SetupError("%s is not valid JSON%s. Nothing was changed. "
                         "Fix the file and run setup again." % (tilde(path), where))
    if not isinstance(root, dict):
        raise SetupError("%s must contain a JSON object. Nothing was changed." % tilde(path))
    return root


def utc_stamp():
    return time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())


def backup(path):
    base = "%s.aistatus-backup-%s" % (path, utc_stamp())
    dest, n = base, 1
    while os.path.lexists(dest):
        dest = "%s-%d" % (base, n)
        n += 1
    shutil.copy2(path, dest)
    return dest


def atomic_write(path, data, default_mode=0o600):
    """Write bytes via temp file + rename, keeping the existing file's mode.

    A symlinked config (dotfiles) is written through to its target, so the
    link stays a link.
    """
    target = os.path.realpath(path)
    parent = os.path.dirname(target)
    os.makedirs(parent, mode=0o700, exist_ok=True)
    if os.path.exists(target):
        mode = stat.S_IMODE(os.stat(target).st_mode)
    else:
        mode = default_mode
    fd, tmp = tempfile.mkstemp(prefix=".%s." % os.path.basename(target),
                               suffix=".aistatus-tmp", dir=parent)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def json_bytes(root):
    return (json.dumps(root, indent=2, ensure_ascii=False) + "\n").encode("utf-8")


def read_bytes(path):
    try:
        with open(path, "rb") as fh:
            return fh.read()
    except OSError:
        return None


def source_script(name):
    data = read_bytes(os.path.join(SCRIPTS_SRC, name))
    if data is None:
        raise SetupError("scripts/%s is missing next to setup.py" % name)
    return data


def script_state(name):
    installed = read_bytes(os.path.join(state_dir(), name))
    if installed is None:
        return "missing"
    return "ok" if installed == source_script(name) else "outdated"


# ------------------------------------------------------------ hooks.json


def is_our_handler(handler):
    return isinstance(handler, dict) and MARK in str(handler.get("command", ""))


def entry_has_ours(entry):
    if not isinstance(entry, dict):
        return False
    handlers = entry.get("hooks")
    if isinstance(handlers, list):
        return any(is_our_handler(h) for h in handlers)
    return is_our_handler(entry)


def hooks_map_of(root, path):
    hooks_map = root.get("hooks")
    if hooks_map is None:
        return {}
    if not isinstance(hooks_map, dict):
        raise SetupError("%s: 'hooks' must be a JSON object. Nothing was changed." % tilde(path))
    for event, entries in hooks_map.items():
        if not isinstance(entries, list):
            raise SetupError("%s: hooks.%s must be a JSON array. Nothing was changed."
                             % (tilde(path), event))
    return hooks_map


def hooks_state(root, path):
    hooks_map = hooks_map_of(root, path)
    found = 0
    exact = 0
    for event, desired in desired_events().items():
        entries = hooks_map.get(event, [])
        if any(entry_has_ours(e) for e in entries):
            found += 1
        if any(e == desired for e in entries):
            exact += 1
    if found == 0:
        return "missing"
    if exact == len(desired_events()):
        return "ok"
    return "outdated"


def install_hooks(root, path):
    """Return a new root with agentbarOS handlers present and current."""
    root = copy.deepcopy(root)
    hooks_map = hooks_map_of(root, path)
    for event, desired in desired_events().items():
        entries = hooks_map.get(event, [])
        if any(e == desired for e in entries):
            continue
        idx = next((i for i, e in enumerate(entries) if entry_has_ours(e)), None)
        if idx is None:
            entries.append(copy.deepcopy(desired))
        else:
            # The user bundled their own handlers in our block: keep theirs
            # where they are and add a clean agentbarOS entry.
            handlers = entries[idx].get("hooks")
            others = ([h for h in handlers if not is_our_handler(h)]
                      if isinstance(handlers, list) else [])
            if others:
                entries[idx]["hooks"] = others
                entries.append(copy.deepcopy(desired))
            else:
                entries[idx] = copy.deepcopy(desired)
        hooks_map[event] = entries
    root["hooks"] = hooks_map
    return root


def uninstall_hooks(root, path):
    root = copy.deepcopy(root)
    if "hooks" not in root:
        return root
    hooks_map = hooks_map_of(root, path)
    for event in list(hooks_map.keys()):
        kept = []
        for item in hooks_map[event]:
            if not entry_has_ours(item):
                kept.append(item)
                continue
            handlers = item.get("hooks") if isinstance(item, dict) else None
            if isinstance(handlers, list):
                others = [h for h in handlers if not is_our_handler(h)]
                if others:
                    cleaned = dict(item)
                    cleaned["hooks"] = others
                    kept.append(cleaned)
        if kept:
            hooks_map[event] = kept
        else:
            del hooks_map[event]
    if hooks_map:
        root["hooks"] = hooks_map
    else:
        del root["hooks"]
    return root


# ------------------------------------------------------------------ actions
#
# Every command first builds a list of actions from what is on disk (reading
# and validating every file), and only then executes them. A broken config is
# found before anything is written.


def action(op, path, kind, description, data=None):
    """op is internal: script (copy into the state dir), config (JSON merge)
    or remove; kind is the public action: create, update or remove."""
    return {"_op": op, "path": path, "action": kind, "description": description,
            "_data": data}


def public(actions):
    return [{"path": a["path"], "action": a["action"], "description": a["description"]}
            for a in actions]


def plan_install():
    path = hooks_file()
    root = read_json_object(path)
    actions = []
    for name in SCRIPTS:
        state = script_state(name)
        if state != "ok":
            actions.append(action(
                "script", os.path.join(state_dir(), name),
                "create" if state == "missing" else "update",
                "copy the agentbarOS hook script" if state == "missing"
                else "refresh the outdated agentbarOS hook script",
                source_script(name)))
    new_root = install_hooks(root, path)
    if new_root != root:
        exists = os.path.lexists(path)
        actions.append(action(
            "config", path, "update" if exists else "create",
            "register the agentbarOS hook for %d Codex events" % len(desired_events()),
            json_bytes(new_root)))
    return actions, []


def plan_uninstall(purge):
    path = hooks_file()
    actions = []
    if os.path.lexists(path):
        root = read_json_object(path)
        new_root = uninstall_hooks(root, path)
        if new_root != root:
            actions.append(action("config", path, "update", "remove the agentbarOS hook entries",
                                  json_bytes(new_root)))
    sdir = state_dir()
    if purge:
        if os.path.lexists(sdir):
            actions.append(action("remove", sdir, "remove",
                                  "remove the agentbarOS state dir with its session data"))
    else:
        for name in SCRIPTS:
            p = os.path.join(sdir, name)
            if os.path.lexists(p):
                actions.append(action("remove", p, "remove",
                                      "remove the copied agentbarOS hook script"))
    return actions


def execute(actions):
    backups = []
    for a in actions:
        path, op = a["path"], a["_op"]
        if op == "remove":
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            elif os.path.lexists(path):
                os.unlink(path)
            continue
        if op == "script":
            sdir = os.path.dirname(path)
            os.makedirs(sdir, mode=0o700, exist_ok=True)
            os.chmod(sdir, 0o700)
            atomic_write(path, a["_data"], 0o700)
            os.chmod(os.path.realpath(path), 0o700)
            continue
        if os.path.lexists(path):
            backups.append(backup(path))
        atomic_write(path, a["_data"], 0o600)
    return backups


def remove_empty_state_dir():
    sdir = state_dir()
    try:
        if os.path.isdir(sdir) and not os.listdir(sdir):
            os.rmdir(sdir)
    except OSError:
        pass


# ----------------------------------------------------------------- commands


def find_executable(name, extra_dirs):
    dirs = [d for d in os.environ.get("PATH", "").split(os.pathsep) if os.path.isabs(d)]
    for d in dirs + extra_dirs:
        candidate = os.path.join(d, name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def cmd_detect(_args):
    h = home()
    cli = find_executable("codex", [
        os.path.join(h, ".local", "bin"), os.path.join(h, ".cargo", "bin"),
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
    if cli:
        return {"ok": True, "installed": True, "path": cli, "note": "Codex CLI found"}
    for app in ("/Applications/Codex.app", os.path.join(h, "Applications", "Codex.app")):
        if os.path.isdir(app):
            return {"ok": True, "installed": True, "path": app, "note": "Codex app found"}
    if os.path.isdir(codex_dir()):
        return {"ok": True, "installed": True, "path": codex_dir(),
                "note": "Codex config dir found; the codex CLI is not on PATH"}
    return {"ok": True, "installed": False, "path": None, "note": "Codex not found"}


def cmd_status(_args):
    path = hooks_file()
    root = read_json_object(path)
    items = [{"path": os.path.join(state_dir(), name),
              "description": "agentbarOS hook script",
              "state": script_state(name)} for name in SCRIPTS]
    items.append({"path": path, "description": "Codex hooks (%d events)" % len(desired_events()),
                  "state": hooks_state(root, path)})
    configured = all(i["state"] in ("ok", "foreign") for i in items)
    return {"ok": True, "configured": configured, "items": items}


def cmd_plan(_args):
    actions, notes = plan_install()
    return {"ok": True, "changes": public(actions), "notes": notes}


def cmd_install(_args):
    actions, notes = plan_install()
    backups = execute(actions)
    return {"ok": True, "changes": public(actions), "backups": backups, "notes": notes}


def cmd_uninstall(args):
    actions = plan_uninstall("--purge" in args)
    backups = execute(actions)
    remove_empty_state_dir()
    return {"ok": True, "changes": public(actions), "backups": backups}


COMMANDS = {
    "detect": cmd_detect,
    "status": cmd_status,
    "plan": cmd_plan,
    "install": cmd_install,
    "uninstall": cmd_uninstall,
}
OPTIONS = {"uninstall": ("--purge",)}


def main(argv):
    if not argv or argv[0] not in COMMANDS:
        return {"ok": False, "error": "usage: setup.py %s [--purge]" % "|".join(COMMANDS)}, 1
    command, args = argv[0], argv[1:]
    for arg in args:
        if arg not in OPTIONS.get(command, ()):
            return {"ok": False, "error": "unknown option for %s: %s" % (command, arg)}, 1
    try:
        return COMMANDS[command](args), 0
    except SetupError as exc:
        return {"ok": False, "error": str(exc)}, 1
    except OSError as exc:
        where = " (%s)" % tilde(exc.filename) if getattr(exc, "filename", None) else ""
        reason = exc.strerror or exc.__class__.__name__
        return {"ok": False, "error": "%s%s" % (reason, where)}, 1


if __name__ == "__main__":
    result, code = main(sys.argv[1:])
    sys.stdout.write(json.dumps(result) + "\n")
    sys.exit(code)
