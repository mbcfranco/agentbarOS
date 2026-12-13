#!/usr/bin/env python3
"""
setup.py: agentbarOS setup contract for the Cursor provider (docs/ARCHITECTURE.md §2).

    /usr/bin/python3 setup.py detect|status|plan|install|uninstall

Prints exactly one JSON object on stdout; exit 0 on success, 1 on failure
(then the JSON has "ok": false and "error"). HOME comes from the environment.
Stdlib only, self-contained.

What agentbarOS adds for Cursor:
  - ~/.cursor/cursor-bar/hook.py        a copy of scripts/hook.py
  - ~/.cursor/hooks.json                one entry per event below, each running
                                        that copy; the user's own hooks stay

Only informational events are registered. Permission hooks
(beforeShellExecution, beforeMCPExecution, beforeReadFile, preToolUse,
subagentStart) are never touched: an answer Cursor cannot read blocks the
action there, so a status tracker has no business in them.
"""

import datetime
import json
import os
import shlex
import shutil
import sys

EVENTS = (
    "sessionStart",
    "beforeSubmitPrompt",
    "postToolUse",
    "afterShellExecution",
    "afterFileEdit",
    "afterAgentResponse",
    "stop",
    "sessionEnd",
)
HOOK_TIMEOUT_SECONDS = 5
# Any command containing this belongs to agentbarOS (or the older standalone
# app, which used the same state dir): it is ours to update or remove.
MARKER = "cursor-bar/hook.py"

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE_HOOK = os.path.join(HERE, "scripts", "hook.py")


class SetupError(Exception):
    pass


# MARK: - Paths


def home():
    return os.environ.get("HOME") or os.path.expanduser("~")


def cursor_dir():
    return os.path.join(home(), ".cursor")


def hooks_file():
    return os.path.join(cursor_dir(), "hooks.json")


def state_dir():
    return os.path.join(cursor_dir(), "cursor-bar")


def installed_hook():
    return os.path.join(state_dir(), "hook.py")


def hook_command(event):
    return "python3 %s %s" % (shlex.quote(installed_hook()), event)


def our_entry(event):
    return {"command": hook_command(event), "timeout": HOOK_TIMEOUT_SECONDS}


def is_ours(entry):
    return isinstance(entry, dict) and MARKER in str(entry.get("command") or "")


# MARK: - Reading and validating


def load_hooks_config():
    """Return (config dict or None if the file is absent). Raises SetupError if invalid."""
    path = hooks_file()
    if not os.path.lexists(path):
        return None
    try:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
    except OSError as exc:
        raise SetupError("cannot read %s: %s" % (path, exc.strerror or exc))
    if not text.strip():
        return {}
    try:
        config = json.loads(text)
    except ValueError as exc:
        raise SetupError("%s is not valid JSON (%s); fix it first, nothing was changed" % (path, exc))
    if not isinstance(config, dict):
        raise SetupError("%s must hold a JSON object; nothing was changed" % path)
    hooks = config.get("hooks", {})
    if not isinstance(hooks, dict):
        raise SetupError('%s: "hooks" must be an object; nothing was changed' % path)
    for event, entries in hooks.items():
        if not isinstance(entries, list):
            raise SetupError('%s: hooks "%s" must be a list; nothing was changed' % (path, event))
    return config


def file_bytes(path):
    try:
        with open(path, "rb") as fh:
            return fh.read()
    except OSError:
        return None


def hook_script_state():
    source = file_bytes(SOURCE_HOOK)
    if source is None:
        raise SetupError("hook script missing next to setup.py: %s" % SOURCE_HOOK)
    target = file_bytes(installed_hook())
    if target is None:
        return "missing"
    return "ok" if target == source else "outdated"


def event_state(config, event):
    entries = ((config or {}).get("hooks") or {}).get(event) or []
    ours = [e for e in entries if is_ours(e)]
    if not ours:
        return "missing"
    if len(ours) == 1 and ours[0] == our_entry(event):
        return "ok"
    return "outdated"


# MARK: - Planning


def merged_config(config):
    """The config with exactly one up-to-date agentbarOS entry per event."""
    new = json.loads(json.dumps(config or {}))
    if "version" not in new:
        # Cursor requires it; a version the user already set is left alone.
        new = dict([("version", 1)] + list(new.items()))
    hooks = new.setdefault("hooks", {})
    for event in EVENTS:
        entries = hooks.get(event) or []
        kept = []
        placed = False
        for entry in entries:
            if is_ours(entry):
                if not placed:
                    kept.append(our_entry(event))  # keep the user's ordering
                    placed = True
                continue
            kept.append(entry)
        if not placed:
            kept.append(our_entry(event))
        hooks[event] = kept
    return new


def stripped_config(config):
    """The config without any agentbarOS entry; events we emptied are dropped."""
    new = json.loads(json.dumps(config))
    hooks = new.get("hooks") or {}
    for event in list(hooks.keys()):
        entries = hooks[event]
        kept = [e for e in entries if not is_ours(e)]
        if len(kept) != len(entries):
            if kept:
                hooks[event] = kept
            else:
                del hooks[event]
    return new


def install_changes(config):
    changes = []
    script = hook_script_state()
    if script != "ok":
        changes.append({
            "path": installed_hook(),
            "action": "create" if script == "missing" else "update",
            "description": "Copy the agentbarOS hook script that records Cursor session state",
        })
    if config is None:
        changes.append({
            "path": hooks_file(),
            "action": "create",
            "description": "Create the Cursor user hooks file with the agentbarOS hooks (%s)" % ", ".join(EVENTS),
        })
    else:
        todo = [e for e in EVENTS if event_state(config, e) != "ok"]
        if todo or merged_config(config) != config:
            changes.append({
                "path": hooks_file(),
                "action": "update",
                "description": "Add or refresh the agentbarOS hooks (%s); your own hooks stay as they are"
                % ", ".join(todo or EVENTS),
            })
    return changes


def uninstall_changes(config):
    changes = []
    if config is not None and stripped_config(config) != config:
        changes.append({
            "path": hooks_file(),
            "action": "update",
            "description": "Remove the agentbarOS hooks; your own hooks stay as they are",
        })
    if os.path.lexists(installed_hook()):
        changes.append({
            "path": installed_hook(),
            "action": "remove",
            "description": "Remove the agentbarOS hook script",
        })
    return changes


# MARK: - Writing


def utc_stamp():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def backup(path):
    base = "%s.aistatus-backup-%s" % (path, utc_stamp())
    target, n = base, 1
    while os.path.lexists(target):
        n += 1
        target = "%s-%d" % (base, n)
    shutil.copy2(path, target)
    return target


def atomic_write_bytes(path, data, mode):
    parent = os.path.dirname(path)
    os.makedirs(parent, exist_ok=True)
    tmp = "%s.aistatus-tmp.%d.%s" % (path, os.getpid(), os.urandom(4).hex())
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(tmp, flags, 0o600)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def write_hooks_config(config):
    """Write hooks.json atomically, backing up and keeping the mode of an existing file."""
    path = os.path.realpath(hooks_file())  # a dotfiles symlink keeps pointing at its target
    backups = []
    mode = 0o644
    if os.path.exists(path):
        mode = os.stat(path).st_mode & 0o777
        backups.append(backup(path))
    data = (json.dumps(config, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    atomic_write_bytes(path, data, mode)
    return backups


def copy_hook_script():
    os.makedirs(state_dir(), mode=0o700, exist_ok=True)
    try:
        os.chmod(state_dir(), 0o700)
    except OSError:
        pass
    atomic_write_bytes(installed_hook(), file_bytes(SOURCE_HOOK), 0o600)


# MARK: - Commands


def cmd_detect():
    candidates = [
        ("/Applications/Cursor.app", "Cursor app"),
        (os.path.join(home(), "Applications", "Cursor.app"), "Cursor app"),
    ]
    for path, what in candidates:
        if os.path.isdir(path):
            return {"ok": True, "installed": True, "path": path, "note": "%s found" % what}
    cli = shutil.which("cursor")  # looks at PATH only, runs nothing
    if cli:
        return {"ok": True, "installed": True, "path": cli, "note": "cursor command found on PATH"}
    if os.path.isdir(cursor_dir()):
        return {
            "ok": True,
            "installed": True,
            "path": cursor_dir(),
            "note": "Cursor settings folder found (app not in Applications)",
        }
    return {"ok": True, "installed": False, "path": None, "note": "Cursor not found on this Mac"}


def cmd_status():
    config = load_hooks_config()
    items = [{
        "path": installed_hook(),
        "description": "agentbarOS hook script",
        "state": hook_script_state(),
    }]
    hooks = (config or {}).get("hooks") or {}
    for event in EVENTS:
        items.append({
            "path": hooks_file(),
            "description": "%s hook" % event,
            "state": event_state(config, event),
        })
    for event in sorted(hooks.keys()):
        foreign = [e for e in hooks[event] if not is_ours(e)]
        if foreign:
            items.append({
                "path": hooks_file(),
                "description": "Your own %s hook%s (left as is)" % (event, "s" if len(foreign) > 1 else ""),
                "state": "foreign",
            })
    configured = all(i["state"] == "ok" for i in items if i["state"] != "foreign")
    return {"ok": True, "configured": configured, "items": items}


def cmd_plan():
    return {"ok": True, "changes": install_changes(load_hooks_config())}


def cmd_install():
    config = load_hooks_config()  # validates before anything is written
    changes = install_changes(config)
    backups = []
    if hook_script_state() != "ok":
        copy_hook_script()
    new = merged_config(config)
    if config is None or new != config:
        backups += write_hooks_config(new)
    return {"ok": True, "changes": changes, "backups": backups}


def cmd_uninstall():
    config = load_hooks_config()
    changes = uninstall_changes(config)
    backups = []
    if config is not None:
        new = stripped_config(config)
        if new != config:
            backups += write_hooks_config(new)
    if os.path.lexists(installed_hook()):
        os.unlink(installed_hook())
    return {"ok": True, "changes": changes, "backups": backups}


COMMANDS = {
    "detect": cmd_detect,
    "status": cmd_status,
    "plan": cmd_plan,
    "install": cmd_install,
    "uninstall": cmd_uninstall,
}


def main(argv):
    if len(argv) != 2 or argv[1] not in COMMANDS:
        out, code = {"ok": False, "error": "usage: setup.py %s" % "|".join(COMMANDS)}, 1
    else:
        try:
            out, code = COMMANDS[argv[1]](), 0
        except SetupError as exc:
            out, code = {"ok": False, "error": str(exc)}, 1
        except Exception as exc:  # never a traceback instead of JSON
            out, code = {"ok": False, "error": "%s: %s" % (type(exc).__name__, exc)}, 1
    sys.stdout.write(json.dumps(out) + "\n")
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv))
