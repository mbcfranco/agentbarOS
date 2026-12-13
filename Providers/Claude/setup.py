#!/usr/bin/env python3
"""agentbarOS setup for Claude Code.

Registers the agentbarOS hooks and statusLine in Claude Code's settings.json and
copies both scripts into the provider's state dir, once per Claude Code
account. Implements the setup contract in docs/ARCHITECTURE.md section 2:

    python3 setup.py detect|status|plan|install|uninstall
                     [--config-dir DIR]... [--all-accounts] [--purge]

Prints exactly one JSON object on stdout. Exit code 0 on success, 1 on failure.

Accounts: Claude Code keeps one account per config dir: the default one is
~/.claude, the others live wherever CLAUDE_CONFIG_DIR points. agentbarOS finds
them the way the app does: ~/.claude, plus siblings ~/.claude-* that hold a
.claude.json, plus $CLAUDE_CONFIG_DIR when it is a dir inside HOME. Which ones
a command works on:

    --config-dir DIR (repeatable) or --all-accounts   exactly those
    otherwise, status / plan / install               ~/.claude plus every other
                                                     account already set up
    otherwise, uninstall                             every account found

Each status item and change carries "account" (the config dir).

What install touches, per account <dir>:
    <dir>/claude-bar/{hook,statusline}.py   copies of scripts/*.py
    <dir>/settings.json                     one agentbarOS hook per event (the
                                            user's own hooks are kept) and the
                                            statusLine, only when none is set
                                            (a user's own is reported foreign)

Self-contained on purpose (stdlib only, no shared module): the app runs each
provider's setup.py on its own.
"""

import copy
import glob
import json
import os
import re
import shlex
import shutil
import stat
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS_SRC = os.path.join(HERE, "scripts")
SCRIPTS = ("hook.py", "statusline.py")

# Markers: any hook or statusLine whose command contains these is agentbarOS's.
# The older standalone claude-bar app wrote the same paths, so its install is
# recognized as ours.
MARK_HOOK = "claude-bar/hook.py"
MARK_LINE = "claude-bar/statusline.py"

EVENTS = ("SessionStart", "UserPromptSubmit", "PermissionRequest",
          "PermissionDenied", "PostToolUse", "PostToolUseFailure",
          "Notification", "Stop", "SessionEnd")

SAFE_PATH = re.compile(r"^[A-Za-z0-9_./~+-]+$")


class SetupError(Exception):
    pass


# --------------------------------------------------------------------- paths


def home():
    value = os.environ.get("HOME", "").strip()
    if not value or not os.path.isabs(value):
        raise SetupError("HOME is not set to an absolute path")
    return value


def tilde(path):
    h = home()
    if path == h:
        return "~"
    if path.startswith(h + os.sep):
        return "~" + path[len(h):]
    return path


def default_config_dir():
    return os.path.join(home(), ".claude")


def state_dir(config_dir):
    return os.path.join(config_dir, "claude-bar")


def settings_file(config_dir):
    return os.path.join(config_dir, "settings.json")


def normalize_dir(path):
    return os.path.abspath(os.path.expanduser(path)).rstrip(os.sep) or os.sep


def inside_home(path):
    h = home()
    return path == h or path.startswith(h + os.sep)


def discover_config_dirs():
    """The default account first, then the others (same convention as the app)."""
    dirs = [default_config_dir()]
    for candidate in sorted(glob.glob(os.path.join(home(), ".claude-*"))):
        if os.path.isdir(candidate) and os.path.isfile(os.path.join(candidate, ".claude.json")):
            dirs.append(normalize_dir(candidate))
    env = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    if env:
        env = normalize_dir(env)
        # Only inside HOME: a run against a temporary HOME never reaches out.
        if inside_home(env) and os.path.isdir(env):
            dirs.append(env)
    return unique(dirs)


def unique(items):
    out = []
    for item in items:
        if item not in out:
            out.append(item)
    return out


def command_path(path):
    """How a script path is written into settings.json: ~/... when possible
    (what the standalone app wrote), shell-quoted when it has odd characters."""
    short = tilde(path)
    if SAFE_PATH.match(short):
        return short
    return shlex.quote(path)


def hook_cmd(config_dir):
    return "python3 %s" % command_path(os.path.join(state_dir(config_dir), "hook.py"))


def statusline_cmd(config_dir):
    return "python3 %s" % command_path(os.path.join(state_dir(config_dir), "statusline.py"))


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


def script_state(config_dir, name):
    installed = read_bytes(os.path.join(state_dir(config_dir), name))
    if installed is None:
        return "missing"
    return "ok" if installed == source_script(name) else "outdated"


# ------------------------------------------------------------ settings.json


def handler_is_ours(handler):
    return isinstance(handler, dict) and MARK_HOOK in str(handler.get("command", ""))


def entry_is_ours(entry):
    if not isinstance(entry, dict):
        return False
    inner = entry.get("hooks")
    if isinstance(inner, list):
        return any(handler_is_ours(h) for h in inner)
    return handler_is_ours(entry)


def our_handlers(entry):
    if not isinstance(entry, dict):
        return []
    inner = entry.get("hooks")
    if isinstance(inner, list):
        return [h for h in inner if handler_is_ours(h)]
    return [entry] if handler_is_ours(entry) else []


def hooks_of(root, path):
    hooks = root.get("hooks")
    if hooks is None:
        return {}
    if not isinstance(hooks, dict):
        raise SetupError("%s: 'hooks' must be a JSON object. Nothing was changed." % tilde(path))
    for event, entries in hooks.items():
        if not isinstance(entries, list):
            raise SetupError("%s: hooks.%s must be a JSON array. Nothing was changed."
                             % (tilde(path), event))
    return hooks


def hooks_state(root, path, config_dir):
    hooks = hooks_of(root, path)
    cmd = hook_cmd(config_dir)
    found = exact = 0
    for event in EVENTS:
        handlers = [h for e in hooks.get(event, []) for h in our_handlers(e)]
        if handlers:
            found += 1
        if any(h.get("command") == cmd for h in handlers):
            exact += 1
    if found == 0:
        return "missing"
    return "ok" if exact == len(EVENTS) else "outdated"


def install_hooks(root, path, config_dir):
    root = copy.deepcopy(root)
    hooks = hooks_of(root, path)
    cmd = hook_cmd(config_dir)
    for event in EVENTS:
        entries = hooks.get(event, [])
        handlers = [h for e in entries for h in our_handlers(e)]
        if any(h.get("command") == cmd for h in handlers):
            continue
        if handlers:
            # Ours, pointing at an old path: fix the command, keep the rest.
            handlers[0]["command"] = cmd
        else:
            entries.append({"hooks": [{"type": "command", "command": cmd, "async": True}]})
        hooks[event] = entries
    root["hooks"] = hooks
    return root


def uninstall_hooks(root, path):
    root = copy.deepcopy(root)
    if "hooks" not in root:
        return root
    hooks = hooks_of(root, path)
    for event in list(hooks.keys()):
        kept = []
        for entry in hooks[event]:
            if not entry_is_ours(entry):
                kept.append(entry)
                continue
            # A block shared with the user's own hooks: drop only our command.
            inner = entry.get("hooks")
            if isinstance(inner, list):
                survivors = [h for h in inner if not handler_is_ours(h)]
                if survivors:
                    cleaned = dict(entry)
                    cleaned["hooks"] = survivors
                    kept.append(cleaned)
        if kept:
            hooks[event] = kept
        else:
            del hooks[event]
    if hooks:
        root["hooks"] = hooks
    else:
        del root["hooks"]
    return root


def statusline_is_ours(value):
    return isinstance(value, dict) and MARK_LINE in str(value.get("command", ""))


def statusline_state(root, config_dir):
    current = root.get("statusLine")
    if current is None:
        return "missing"
    if not statusline_is_ours(current):
        return "foreign"
    return "ok" if current.get("command") == statusline_cmd(config_dir) else "outdated"


def install_statusline(root, config_dir):
    root = copy.deepcopy(root)
    current = root.get("statusLine")
    if current is None:
        root["statusLine"] = {"type": "command", "command": statusline_cmd(config_dir),
                              "padding": 1, "refreshInterval": 10}
    elif statusline_is_ours(current):
        # Ours: fix the command, keep the user's tweaks (padding, interval...).
        current["command"] = statusline_cmd(config_dir)
    return root


def uninstall_statusline(root):
    root = copy.deepcopy(root)
    if statusline_is_ours(root.get("statusLine")):
        del root["statusLine"]
    return root


# ----------------------------------------------------------------- accounts


def has_aistatus(config_dir):
    """Lenient check used only to pick accounts: no JSON parsing here, so a
    broken file in an account nobody asked about cannot block the others."""
    if any(os.path.lexists(os.path.join(state_dir(config_dir), n)) for n in SCRIPTS):
        return True
    data = read_bytes(settings_file(config_dir))
    return bool(data) and (MARK_HOOK.encode() in data or MARK_LINE.encode() in data)


def select_accounts(command, opts):
    explicit = list(opts["config_dirs"])
    if opts["all_accounts"]:
        explicit += discover_config_dirs()
    if explicit:
        return unique(explicit)
    found = discover_config_dirs()
    if command == "uninstall":
        return found
    return unique([default_config_dir()] + [d for d in found if has_aistatus(d)])


# ------------------------------------------------------------------ actions
#
# Every command first builds a list of actions from what is on disk (reading
# and validating every file of every account), and only then executes them.
# A broken config is found before anything is written anywhere.


def action(op, path, kind, description, account, data=None):
    """op is internal: script (copy into the state dir), config (JSON merge)
    or remove; kind is the public action: create, update or remove."""
    return {"_op": op, "path": path, "action": kind, "description": description,
            "account": account, "_data": data}


def public(actions):
    return [{"path": a["path"], "action": a["action"], "description": a["description"],
             "account": a["account"]} for a in actions]


def plan_install(accounts):
    roots = {d: read_json_object(settings_file(d)) for d in accounts}
    actions, notes = [], []
    for d in accounts:
        for name in SCRIPTS:
            state = script_state(d, name)
            if state != "ok":
                actions.append(action(
                    "script", os.path.join(state_dir(d), name),
                    "create" if state == "missing" else "update",
                    ("copy the agentbarOS %s script" if state == "missing"
                     else "refresh the outdated agentbarOS %s script") % name[:-3],
                    d, source_script(name)))
    for d in accounts:
        path = settings_file(d)
        root = roots[d]
        new_root = install_statusline(install_hooks(root, path, d), d)
        if new_root != root:
            what = []
            if hooks_state(root, path, d) != "ok":
                what.append("the agentbarOS hooks (%d events)" % len(EVENTS))
            if statusline_state(root, d) in ("missing", "outdated"):
                what.append("the agentbarOS statusLine")
            description = ("set " + " and ".join(what)) if what else "update the agentbarOS entries"
            actions.append(action(
                "config", path, "update" if os.path.lexists(path) else "create",
                description, d, json_bytes(new_root)))
        if statusline_state(root, d) == "foreign":
            notes.append("%s already has its own statusLine: kept as is. Sessions still "
                         "show up; usage limits need the agentbarOS statusLine." % tilde(path))
    return actions, notes


def plan_uninstall(accounts, purge):
    roots = {}
    for d in accounts:
        if os.path.lexists(settings_file(d)):
            roots[d] = read_json_object(settings_file(d))
    actions = []
    for d, root in roots.items():
        new_root = uninstall_statusline(uninstall_hooks(root, settings_file(d)))
        if new_root != root:
            actions.append(action("config", settings_file(d), "update",
                                  "remove the agentbarOS hooks and statusLine", d,
                                  json_bytes(new_root)))
    for d in accounts:
        sdir = state_dir(d)
        if purge:
            if os.path.lexists(sdir):
                actions.append(action("remove", sdir, "remove",
                                      "remove the agentbarOS state dir with its session data", d))
            continue
        for name in SCRIPTS:
            p = os.path.join(sdir, name)
            if os.path.lexists(p):
                actions.append(action("remove", p, "remove",
                                      "remove the copied agentbarOS %s script" % name[:-3], d))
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


def remove_empty_state_dirs(accounts):
    for d in accounts:
        sdir = state_dir(d)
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


def cmd_detect(_opts):
    h = home()
    accounts = discover_config_dirs()
    existing = [d for d in accounts if os.path.isdir(d)]
    cli = find_executable("claude", [
        os.path.join(h, ".local", "bin"), os.path.join(h, ".claude", "local"),
        os.path.join(h, ".npm-global", "bin"), os.path.join(h, ".bun", "bin"),
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
    out = {"ok": True, "installed": False, "path": None,
           "note": "Claude Code not found", "accounts": existing}
    if cli:
        out.update(installed=True, path=cli, note="Claude Code CLI found")
    elif existing:
        out.update(installed=True, path=existing[0],
                   note="Claude Code config dir found; the claude CLI is not on PATH")
    return out


def cmd_status(opts):
    accounts = select_accounts("status", opts)
    roots = {d: read_json_object(settings_file(d)) for d in accounts}
    items = []
    for d in accounts:
        label = tilde(d)
        for name in SCRIPTS:
            items.append({"path": os.path.join(state_dir(d), name),
                          "description": "agentbarOS %s script (%s)" % (name[:-3], label),
                          "state": script_state(d, name), "account": d})
        path = settings_file(d)
        items.append({"path": path,
                      "description": "Claude Code hooks, %d events (%s)" % (len(EVENTS), label),
                      "state": hooks_state(roots[d], path, d), "account": d})
        items.append({"path": path, "description": "Claude Code statusLine (%s)" % label,
                      "state": statusline_state(roots[d], d), "account": d})
    configured = all(i["state"] in ("ok", "foreign") for i in items)
    return {"ok": True, "configured": configured, "items": items, "accounts": accounts}


def cmd_plan(opts):
    accounts = select_accounts("install", opts)
    actions, notes = plan_install(accounts)
    return {"ok": True, "changes": public(actions), "notes": notes, "accounts": accounts}


def cmd_install(opts):
    accounts = select_accounts("install", opts)
    actions, notes = plan_install(accounts)
    backups = execute(actions)
    return {"ok": True, "changes": public(actions), "backups": backups, "notes": notes,
            "accounts": accounts}


def cmd_uninstall(opts):
    accounts = select_accounts("uninstall", opts)
    actions = plan_uninstall(accounts, opts["purge"])
    backups = execute(actions)
    remove_empty_state_dirs(accounts)
    return {"ok": True, "changes": public(actions), "backups": backups, "accounts": accounts}


COMMANDS = {
    "detect": cmd_detect,
    "status": cmd_status,
    "plan": cmd_plan,
    "install": cmd_install,
    "uninstall": cmd_uninstall,
}
USAGE = ("usage: setup.py detect|status|plan|install|uninstall "
         "[--config-dir DIR]... [--all-accounts] [--purge]")


def parse_options(command, args):
    opts = {"config_dirs": [], "all_accounts": False, "purge": False}
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--config-dir":
            if i + 1 >= len(args) or not args[i + 1].strip():
                raise SetupError("--config-dir needs a directory")
            opts["config_dirs"].append(normalize_dir(args[i + 1]))
            i += 1
        elif arg.startswith("--config-dir="):
            value = arg.split("=", 1)[1]
            if not value.strip():
                raise SetupError("--config-dir needs a directory")
            opts["config_dirs"].append(normalize_dir(value))
        elif arg == "--all-accounts":
            opts["all_accounts"] = True
        elif arg == "--purge" and command == "uninstall":
            opts["purge"] = True
        else:
            raise SetupError("unknown option for %s: %s" % (command, arg))
        i += 1
    return opts


def main(argv):
    if not argv or argv[0] not in COMMANDS:
        return {"ok": False, "error": USAGE}, 1
    command = argv[0]
    try:
        opts = parse_options(command, argv[1:])
        return COMMANDS[command](opts), 0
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
