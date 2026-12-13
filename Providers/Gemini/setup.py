#!/usr/bin/env python3
"""agentbarOS setup for Gemini (Antigravity).

Registers the agentbarOS hooks in Antigravity's global hooks file, the agentbarOS
statusLine in the Antigravity CLI settings, and copies both scripts into the
provider's state dir. Implements the setup contract in docs/ARCHITECTURE.md
section 2:

    python3 setup.py detect|status|plan|install|uninstall [--purge]

Prints exactly one JSON object on stdout. Exit code 0 on success, 1 on failure.

What install touches:
    ~/.gemini/gemini-bar/{hook,statusline}.py   copies of scripts/*.py
    ~/.gemini/config/hooks.json                 the "gemini-status" hook set;
                                                other hook sets are never changed
    ~/.gemini/antigravity-cli/settings.json     statusLine, only when none is set
                                                (a user's own is reported foreign)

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
SCRIPTS = ("hook.py", "statusline.py")

# The hook set's name in hooks.json. The older standalone GeminiStatus app used
# the same name and paths, so its install is recognized as ours.
HOOK_KEY = "gemini-status"
HOOK_CMD = "python3 ~/.gemini/gemini-bar/hook.py"
LINE_MARK = "gemini-bar/statusline.py"
LINE_CMD = "python3 ~/.gemini/gemini-bar/statusline.py"

TOOL_EVENTS = ("PreToolUse", "PostToolUse")


def desired_hook_set():
    handler = {"type": "command", "command": HOOK_CMD, "timeout": 10}
    out = {"enabled": True}
    for event in ("SessionStart", "PreInvocation", "PostInvocation",
                  "PreToolUse", "PostToolUse", "Stop"):
        if event in TOOL_EVENTS:
            out[event] = [{"matcher": "*", "hooks": [dict(handler)]}]
        else:
            out[event] = [dict(handler)]
    return out


def desired_statusline():
    return {"type": "command", "command": LINE_CMD, "enabled": True,
            "stack_with_default": True}


class SetupError(Exception):
    pass


# --------------------------------------------------------------------- paths


def home():
    value = os.environ.get("HOME", "").strip()
    if not value or not os.path.isabs(value):
        raise SetupError("HOME is not set to an absolute path")
    return value


def gemini_dir():
    return os.path.join(home(), ".gemini")


def state_dir():
    return os.path.join(gemini_dir(), "gemini-bar")


def hooks_file():
    return os.path.join(gemini_dir(), "config", "hooks.json")


def cli_settings_file():
    return os.path.join(gemini_dir(), "antigravity-cli", "settings.json")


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


# ------------------------------------------------------- hooks.json (agy)


def hook_set_state(root):
    current = root.get(HOOK_KEY)
    if current is None:
        return "missing"
    return "ok" if current == desired_hook_set() else "outdated"


def install_hook_set(root):
    # A different value under our key is an older agentbarOS/GeminiStatus layout
    # (e.g. the grouped one agy rejects): it is replaced, other sets are kept.
    root = copy.deepcopy(root)
    root[HOOK_KEY] = desired_hook_set()
    return root


def uninstall_hook_set(root):
    root = copy.deepcopy(root)
    root.pop(HOOK_KEY, None)
    return root


# ------------------------------------------------ settings.json statusLine


def is_our_statusline(value):
    return isinstance(value, dict) and LINE_MARK in str(value.get("command", ""))


def statusline_state(root):
    current = root.get("statusLine")
    if current is None:
        return "missing"
    if not is_our_statusline(current):
        return "foreign"
    return "ok" if current.get("command") == LINE_CMD else "outdated"


def install_statusline(root):
    root = copy.deepcopy(root)
    current = root.get("statusLine")
    if current is None:
        root["statusLine"] = desired_statusline()
    elif is_our_statusline(current):
        # Ours: fix the command, keep any tweaks the user made (enabled,
        # stack_with_default, ...).
        current["command"] = LINE_CMD
    return root


def uninstall_statusline(root):
    root = copy.deepcopy(root)
    if is_our_statusline(root.get("statusLine")):
        del root["statusLine"]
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


def config_action(path, root, new_root, description):
    if new_root == root:
        return None
    kind = "update" if os.path.lexists(path) else "create"
    return action("config", path, kind, description, json_bytes(new_root))


def plan_install():
    # Read (and validate) both configs before planning anything.
    hooks_path, cli_path = hooks_file(), cli_settings_file()
    hooks_root = read_json_object(hooks_path)
    cli_root = read_json_object(cli_path)
    actions, notes = [], []
    for name in SCRIPTS:
        state = script_state(name)
        if state != "ok":
            actions.append(action(
                "script", os.path.join(state_dir(), name),
                "create" if state == "missing" else "update",
                ("copy the agentbarOS %s script" if state == "missing"
                 else "refresh the outdated agentbarOS %s script") % name[:-3],
                source_script(name)))
    hook_desc = ("register the agentbarOS hooks (6 events: CLI, IDE and app)"
                 if hook_set_state(hooks_root) == "missing"
                 else "update the agentbarOS hooks to the current layout")
    for a in (config_action(hooks_path, hooks_root, install_hook_set(hooks_root), hook_desc),
              config_action(cli_path, cli_root, install_statusline(cli_root),
                            "set the agentbarOS statusLine (stacked with the default one)")):
        if a:
            actions.append(a)
    if statusline_state(cli_root) == "foreign":
        notes.append("%s already has its own statusLine: kept as is. agentbarOS still "
                     "works through the hooks and the agy CLI." % tilde(cli_path))
    return actions, notes


def plan_uninstall(purge):
    actions = []
    for path, remove, desc in (
            (hooks_file(), uninstall_hook_set, "remove the agentbarOS hooks"),
            (cli_settings_file(), uninstall_statusline, "remove the agentbarOS statusLine")):
        if os.path.lexists(path):
            root = read_json_object(path)
            a = config_action(path, root, remove(root), desc)
            if a:
                actions.append(a)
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
                                      "remove the copied agentbarOS %s script" % name[:-3]))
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
    cli = find_executable("agy", [
        os.path.join(gemini_dir(), "antigravity-cli", "bin"),
        os.path.join(gemini_dir(), "bin"), os.path.join(h, ".local", "bin"),
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
    if cli:
        return {"ok": True, "installed": True, "path": cli, "note": "Antigravity CLI (agy) found"}
    for app in ("/Applications/Antigravity.app",
                os.path.join(h, "Applications", "Antigravity.app")):
        if os.path.isdir(app):
            return {"ok": True, "installed": True, "path": app, "note": "Antigravity app found"}
    if os.path.isdir(gemini_dir()):
        return {"ok": True, "installed": True, "path": gemini_dir(),
                "note": "Gemini config dir found; the agy CLI is not on PATH"}
    return {"ok": True, "installed": False, "path": None, "note": "Antigravity not found"}


def cmd_status(_args):
    hooks_path, cli_path = hooks_file(), cli_settings_file()
    hooks_root = read_json_object(hooks_path)
    cli_root = read_json_object(cli_path)
    items = [{"path": os.path.join(state_dir(), name),
              "description": "agentbarOS %s script" % name[:-3],
              "state": script_state(name)} for name in SCRIPTS]
    items.append({"path": hooks_path, "description": "Antigravity hooks (gemini-status)",
                  "state": hook_set_state(hooks_root)})
    items.append({"path": cli_path, "description": "Antigravity CLI statusLine",
                  "state": statusline_state(cli_root)})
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
