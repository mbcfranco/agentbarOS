"""Tests for setup.py against a temporary HOME (never the real ~/.gemini)."""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

PROVIDER_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SETUP_PY = os.path.join(PROVIDER_ROOT, "setup.py")
SCRIPTS_SRC = os.path.join(PROVIDER_ROOT, "scripts")

HOOK_CMD = "python3 ~/.gemini/gemini-bar/hook.py"
FLAT_EVENTS = ("SessionStart", "PreInvocation", "PostInvocation", "Stop")
TOOL_EVENTS = ("PreToolUse", "PostToolUse")


def validate_agy_hooks_schema(root):
    """Validate an Antigravity hooks.json object against the agy 1.5.30 contract.

    - Flat events (SessionStart, PreInvocation, PostInvocation, Stop):
      list of handler objects, each with a non-empty string "command".
    - Tool events (PreToolUse, PostToolUse):
      list of matcher group objects, each with string "matcher" and list "hooks"
      of handler objects with a non-empty string "command".
    """
    if not isinstance(root, dict):
        raise AssertionError("hooks.json root must be a dict")
    for hook_name, config in root.items():
        if not isinstance(config, dict):
            raise AssertionError(f"hook {hook_name!r} must be a dict")
        for ev in FLAT_EVENTS:
            for idx, handler in enumerate(config.get(ev, [])):
                if not isinstance(handler, dict):
                    raise AssertionError(f"{hook_name}.{ev}[{idx}] must be a dict")
                cmd = handler.get("command")
                if not isinstance(cmd, str) or not cmd.strip():
                    raise AssertionError(f"{hook_name}.{ev}[{idx}]: needs a non-empty 'command'")
                if "hooks" in handler:
                    raise AssertionError(f"{hook_name}.{ev}[{idx}]: flat event must not nest 'hooks'")
        for ev in TOOL_EVENTS:
            for idx, group in enumerate(config.get(ev, [])):
                if not isinstance(group, dict) or not isinstance(group.get("matcher"), str):
                    raise AssertionError(f"{hook_name}.{ev}[{idx}]: 'matcher' must be a string")
                handlers = group.get("hooks")
                if not isinstance(handlers, list) or not handlers:
                    raise AssertionError(f"{hook_name}.{ev}[{idx}]: 'hooks' must be a non-empty list")
                for handler in handlers:
                    cmd = handler.get("command") if isinstance(handler, dict) else None
                    if not isinstance(cmd, str) or not cmd.strip():
                        raise AssertionError(f"{hook_name}.{ev}[{idx}]: needs a non-empty 'command'")


def legacy_hook_set():
    """The "gemini-status" set exactly as the standalone install.sh wrote it."""
    handler = {"type": "command", "command": HOOK_CMD, "timeout": 10}
    return {
        "enabled": True,
        "SessionStart": [dict(handler)],
        "PreInvocation": [dict(handler)],
        "PostInvocation": [dict(handler)],
        "PreToolUse": [{"matcher": "*", "hooks": [dict(handler)]}],
        "PostToolUse": [{"matcher": "*", "hooks": [dict(handler)]}],
        "Stop": [dict(handler)],
    }


LEGACY_STATUSLINE = {"type": "command", "command": "python3 ~/.gemini/gemini-bar/statusline.py",
                     "enabled": True, "stack_with_default": True}
USER_HOOK = {"Stop": [{"type": "command", "command": "echo keep-me"}],
             "PreToolUse": [{"matcher": "run_command",
                             "hooks": [{"type": "command", "command": "echo tool"}]}]}


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        self.gemini = os.path.join(self.home, ".gemini")
        self.state = os.path.join(self.gemini, "gemini-bar")
        self.hooks_path = os.path.join(self.gemini, "config", "hooks.json")
        self.settings_path = os.path.join(self.gemini, "antigravity-cli", "settings.json")
        self.env = dict(os.environ, HOME=self.home, PYTHONDONTWRITEBYTECODE="1")

    def tearDown(self):
        self.tmp.cleanup()

    def run_setup(self, *args, expect=0):
        proc = subprocess.run([sys.executable, SETUP_PY, *args], env=self.env,
                              text=True, capture_output=True, check=False)
        self.assertEqual(proc.returncode, expect, msg=proc.stdout + proc.stderr)
        lines = proc.stdout.strip().splitlines()
        self.assertEqual(len(lines), 1, msg=proc.stdout)
        out = json.loads(lines[0])
        self.assertEqual(out["ok"], expect == 0)
        return out

    def write_json(self, path, obj, mode=0o600):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(obj, fh)
        os.chmod(path, mode)

    def read_json(self, path):
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)

    def snapshot(self):
        out = {}
        for root, dirs, files in os.walk(self.home):
            dirs[:] = [d for d in dirs if d != "Library"]
            for name in dirs + files:
                path = os.path.join(root, name)
                data = None
                if os.path.isfile(path):
                    with open(path, "rb") as fh:
                        data = fh.read()
                out[path] = (stat.S_IMODE(os.lstat(path).st_mode), data)
        return out

    def states(self, status):
        return {i["description"]: i["state"] for i in status["items"]}

    def install_legacy(self):
        os.makedirs(self.state, mode=0o700)
        for name in ("hook.py", "statusline.py"):
            shutil.copy(os.path.join(SCRIPTS_SRC, name), os.path.join(self.state, name))
        self.write_json(self.hooks_path, {"gemini-status": legacy_hook_set()})
        self.write_json(self.settings_path, {"statusLine": LEGACY_STATUSLINE})

    # ------------------------------------------------------------------

    def test_clean_home_install(self):
        status = self.run_setup("status")
        self.assertFalse(status["configured"])
        self.assertEqual(set(self.states(status).values()), {"missing"})

        out = self.run_setup("install")
        self.assertEqual(out["backups"], [])
        self.assertEqual(len(out["changes"]), 4)
        self.assertEqual(stat.S_IMODE(os.stat(self.state).st_mode), 0o700)
        for name in ("hook.py", "statusline.py"):
            self.assertEqual(stat.S_IMODE(os.stat(os.path.join(self.state, name)).st_mode), 0o700)
        hooks = self.read_json(self.hooks_path)
        validate_agy_hooks_schema(hooks)
        self.assertEqual(hooks, {"gemini-status": legacy_hook_set()})
        self.assertEqual(self.read_json(self.settings_path), {"statusLine": LEGACY_STATUSLINE})
        self.assertTrue(self.run_setup("status")["configured"])

    def test_plan_writes_nothing(self):
        self.write_json(self.hooks_path, {"user-hook": USER_HOOK})
        before = self.snapshot()
        plan = self.run_setup("plan")
        self.assertIn(self.hooks_path, [c["path"] for c in plan["changes"]])
        self.assertEqual(self.snapshot(), before)

    def test_user_hooks_and_custom_statusline_preserved(self):
        custom = {"type": "command", "command": "my-statusline"}
        self.write_json(self.hooks_path, {"user-hook": USER_HOOK})
        self.write_json(self.settings_path, {"statusLine": custom, "colorScheme": "dark"})

        status = self.run_setup("status")
        self.assertEqual(self.states(status)["Antigravity CLI statusLine"], "foreign")

        out = self.run_setup("install")
        self.assertNotIn(self.settings_path, [c["path"] for c in out["changes"]])
        self.assertTrue(out["notes"])
        hooks = self.read_json(self.hooks_path)
        validate_agy_hooks_schema(hooks)
        self.assertEqual(hooks["user-hook"], USER_HOOK)
        self.assertIn("gemini-status", hooks)
        self.assertEqual(self.read_json(self.settings_path),
                         {"statusLine": custom, "colorScheme": "dark"})
        # A foreign statusLine does not keep the provider from being configured.
        self.assertTrue(self.run_setup("status")["configured"])

        self.run_setup("uninstall")
        self.assertEqual(self.read_json(self.settings_path),
                         {"statusLine": custom, "colorScheme": "dark"})

    def test_backups_permissions_and_uninstall_restores(self):
        self.write_json(self.hooks_path, {"user-hook": USER_HOOK}, mode=0o644)
        self.write_json(self.settings_path, {"colorScheme": "dark"})
        out = self.run_setup("install")
        self.assertEqual(len(out["backups"]), 2)
        for backup in out["backups"]:
            self.assertIn(".aistatus-backup-", os.path.basename(backup))
        self.assertEqual(stat.S_IMODE(os.stat(self.hooks_path).st_mode), 0o644)

        un = self.run_setup("uninstall")
        self.assertEqual(len(un["backups"]), 2)
        self.assertEqual(self.read_json(self.hooks_path), {"user-hook": USER_HOOK})
        self.assertEqual(self.read_json(self.settings_path), {"colorScheme": "dark"})
        self.assertFalse(os.path.exists(self.state))

    def test_idempotent_install(self):
        self.run_setup("install")
        before = self.snapshot()
        again = self.run_setup("install")
        self.assertEqual(again["changes"], [])
        self.assertEqual(again["backups"], [])
        self.assertEqual(self.snapshot(), before)

    def test_invalid_json_aborts_with_nothing_written(self):
        self.write_json(self.hooks_path, {"user-hook": USER_HOOK})
        os.makedirs(os.path.dirname(self.settings_path))
        with open(self.settings_path, "w", encoding="utf-8") as fh:
            fh.write("{invalid json")
        before = self.snapshot()
        for command in ("status", "plan", "install", "uninstall"):
            out = self.run_setup(command, expect=1)
            self.assertIn("not valid JSON", out["error"])
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(os.path.exists(self.state))

    def test_legacy_standalone_install_recognized(self):
        self.install_legacy()
        self.assertTrue(self.run_setup("status")["configured"])
        self.assertEqual(self.run_setup("install")["changes"], [])

    def test_legacy_grouped_layout_migrated(self):
        grouped = {
            "enabled": True,
            "SessionStart": [{"hooks": [{"type": "command", "command": HOOK_CMD, "timeout": 10}]}],
            "Stop": [{"hooks": [{"type": "command", "command": HOOK_CMD, "timeout": 10}]}],
        }
        with self.assertRaises(AssertionError):
            validate_agy_hooks_schema({"gemini-status": grouped})
        self.write_json(self.hooks_path, {"gemini-status": grouped, "user-hook": USER_HOOK})
        status = self.run_setup("status")
        self.assertEqual(self.states(status)["Antigravity hooks (gemini-status)"], "outdated")

        self.run_setup("install")
        migrated = self.read_json(self.hooks_path)
        validate_agy_hooks_schema(migrated)
        self.assertEqual(migrated["user-hook"], USER_HOOK)
        self.assertEqual(migrated["gemini-status"], legacy_hook_set())

    def test_outdated_script_refreshed(self):
        self.install_legacy()
        line = os.path.join(self.state, "statusline.py")
        with open(line, "w", encoding="utf-8") as fh:
            fh.write("# an older version\n")
        status = self.run_setup("status")
        self.assertFalse(status["configured"])
        self.assertEqual(self.states(status)["agentbarOS statusline script"], "outdated")
        out = self.run_setup("install")
        self.assertEqual([(c["path"], c["action"]) for c in out["changes"]], [(line, "update")])
        with open(line, "rb") as fh, open(os.path.join(SCRIPTS_SRC, "statusline.py"), "rb") as src:
            self.assertEqual(fh.read(), src.read())

    def test_our_statusline_keeps_user_tweaks(self):
        tweaked = dict(LEGACY_STATUSLINE, stack_with_default=False,
                       command="python3 /old/place/gemini-bar/statusline.py")
        self.write_json(self.settings_path, {"statusLine": tweaked})
        self.assertEqual(self.states(self.run_setup("status"))["Antigravity CLI statusLine"],
                         "outdated")
        self.run_setup("install")
        line = self.read_json(self.settings_path)["statusLine"]
        self.assertEqual(line["command"], LEGACY_STATUSLINE["command"])
        self.assertFalse(line["stack_with_default"])

    def test_uninstall_keeps_session_data_unless_purge(self):
        self.run_setup("install")
        sessions = os.path.join(self.state, "sessions")
        os.makedirs(sessions)
        self.write_json(os.path.join(sessions, "s1.json"), {"state": "idle"})
        self.run_setup("uninstall")
        self.assertTrue(os.path.exists(os.path.join(sessions, "s1.json")))
        for name in ("hook.py", "statusline.py"):
            self.assertFalse(os.path.exists(os.path.join(self.state, name)))
        self.run_setup("uninstall", "--purge")
        self.assertFalse(os.path.exists(self.state))

    def test_detect_finds_cli_in_antigravity_dir(self):
        bin_dir = os.path.join(self.gemini, "antigravity-cli", "bin")
        os.makedirs(bin_dir)
        fake = os.path.join(bin_dir, "agy")
        with open(fake, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 1\n")
        os.chmod(fake, 0o755)
        self.env["PATH"] = os.path.join(self.home, "empty")
        out = self.run_setup("detect")
        self.assertTrue(out["installed"])
        self.assertEqual(out["path"], fake)

    def test_unknown_command_and_option_fail_as_json(self):
        self.run_setup("bogus", expect=1)
        self.run_setup("status", "--purge", expect=1)


if __name__ == "__main__":
    unittest.main()
