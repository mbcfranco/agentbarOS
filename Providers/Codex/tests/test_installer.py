"""Tests for setup.py against a temporary HOME (never the real ~/.codex)."""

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
HOOK_SRC = os.path.join(PROVIDER_ROOT, "scripts", "hook.py")

CMD = "python3 ~/.codex/codex-bar/hook.py"
EVENTS = ("SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
          "PostToolUse", "Stop", "SessionEnd")


def legacy_hooks():
    """hooks.json exactly as the standalone CodexStatus install.sh wrote it."""
    def entry(timeout, matcher=None):
        out = {"matcher": matcher} if matcher else {}
        out["hooks"] = [{"type": "command", "command": CMD, "timeout": timeout}]
        return out
    return {"hooks": {
        "SessionStart": [entry(10)], "UserPromptSubmit": [entry(10)],
        "PreToolUse": [entry(10, "*")], "PermissionRequest": [entry(10, "*")],
        "PostToolUse": [entry(10, "*")], "Stop": [entry(10)], "SessionEnd": [entry(3)],
    }}


USER_HOOKS = {"hooks": {"PreToolUse": [
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "echo user-guard"}]}]}}


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        self.codex = os.path.join(self.home, ".codex")
        self.state = os.path.join(self.codex, "codex-bar")
        self.hooks_path = os.path.join(self.codex, "hooks.json")
        self.env = dict(os.environ, HOME=self.home, PYTHONDONTWRITEBYTECODE="1")
        self.env.pop("CODEX_HOME", None)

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
        return {os.path.basename(i["path"]): i["state"] for i in status["items"]}

    # ------------------------------------------------------------------

    def test_clean_home_install(self):
        status = self.run_setup("status")
        self.assertFalse(status["configured"])
        self.assertEqual(set(self.states(status).values()), {"missing"})

        out = self.run_setup("install")
        self.assertEqual(out["backups"], [])
        self.assertEqual({c["action"] for c in out["changes"]}, {"create"})
        self.assertEqual(stat.S_IMODE(os.stat(self.state).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(self.state, "hook.py")).st_mode), 0o700)
        self.assertEqual(self.read_json(self.hooks_path), legacy_hooks())
        self.assertTrue(self.run_setup("status")["configured"])

    def test_plan_writes_nothing(self):
        self.write_json(self.hooks_path, USER_HOOKS)
        before = self.snapshot()
        plan = self.run_setup("plan")
        self.assertEqual({c["path"] for c in plan["changes"]},
                         {self.hooks_path, os.path.join(self.state, "hook.py")})
        self.assertEqual(self.snapshot(), before)

    def test_user_hooks_preserved_backup_and_uninstall_restores(self):
        self.write_json(self.hooks_path, USER_HOOKS, mode=0o640)
        out = self.run_setup("install")
        self.assertEqual(len(out["backups"]), 1)
        backup = out["backups"][0]
        self.assertTrue(os.path.basename(backup).startswith("hooks.json.aistatus-backup-"))
        self.assertEqual(self.read_json(backup), USER_HOOKS)
        self.assertEqual(stat.S_IMODE(os.stat(self.hooks_path).st_mode), 0o640)

        merged = self.read_json(self.hooks_path)
        self.assertEqual(merged["hooks"]["PreToolUse"][0], USER_HOOKS["hooks"]["PreToolUse"][0])
        self.assertEqual(len(merged["hooks"]["PreToolUse"]), 2)
        for event in EVENTS:
            self.assertIn(event, merged["hooks"])

        un = self.run_setup("uninstall")
        self.assertEqual(len(un["backups"]), 1)
        self.assertEqual(self.read_json(self.hooks_path), USER_HOOKS)
        self.assertFalse(os.path.exists(self.state))

    def test_idempotent_install(self):
        self.write_json(self.hooks_path, USER_HOOKS)
        self.run_setup("install")
        first = self.read_json(self.hooks_path)
        again = self.run_setup("install")
        self.assertEqual(again["changes"], [])
        self.assertEqual(again["backups"], [])
        self.assertEqual(self.read_json(self.hooks_path), first)
        backups = [f for f in os.listdir(self.codex) if ".aistatus-backup-" in f]
        self.assertEqual(len(backups), 1)

    def test_invalid_json_aborts_with_nothing_written(self):
        os.makedirs(self.codex)
        with open(self.hooks_path, "w", encoding="utf-8") as fh:
            fh.write("{invalid json")
        before = self.snapshot()
        for command in ("status", "plan", "install", "uninstall"):
            out = self.run_setup(command, expect=1)
            self.assertIn("not valid JSON", out["error"])
            self.assertNotIn("invalid json", out["error"])
        self.assertEqual(self.snapshot(), before)

    def test_wrong_shape_aborts(self):
        self.write_json(self.hooks_path, {"hooks": {"Stop": {"not": "a list"}}})
        before = self.snapshot()
        self.run_setup("install", expect=1)
        self.assertEqual(self.snapshot(), before)

    def test_legacy_standalone_install_recognized(self):
        os.makedirs(self.state, mode=0o700)
        shutil.copy(HOOK_SRC, os.path.join(self.state, "hook.py"))
        self.write_json(self.hooks_path, legacy_hooks())
        self.assertTrue(self.run_setup("status")["configured"])
        out = self.run_setup("install")
        self.assertEqual(out["changes"], [])

    def test_outdated_script_refreshed(self):
        self.run_setup("install")
        hook = os.path.join(self.state, "hook.py")
        with open(hook, "w", encoding="utf-8") as fh:
            fh.write("# an older version\n")
        self.assertEqual(self.states(self.run_setup("status"))["hook.py"], "outdated")
        out = self.run_setup("install")
        self.assertEqual([(c["path"], c["action"]) for c in out["changes"]], [(hook, "update")])
        with open(hook, "rb") as fh, open(HOOK_SRC, "rb") as src:
            self.assertEqual(fh.read(), src.read())

    def test_outdated_entry_with_bundled_user_handler_split(self):
        self.write_json(self.hooks_path, {"hooks": {"Stop": [{"hooks": [
            {"type": "command", "command": "echo mine"},
            {"type": "command", "command": "python3 /old/codex-bar/hook.py"}]}]}})
        self.assertEqual(self.states(self.run_setup("status"))["hooks.json"], "outdated")
        self.run_setup("install")
        stop = self.read_json(self.hooks_path)["hooks"]["Stop"]
        self.assertEqual(stop[0], {"hooks": [{"type": "command", "command": "echo mine"}]})
        self.assertEqual(stop[1], legacy_hooks()["hooks"]["Stop"][0])
        self.assertTrue(self.run_setup("status")["configured"])

    def test_uninstall_keeps_session_data_unless_purge(self):
        self.run_setup("install")
        sessions = os.path.join(self.state, "sessions")
        os.makedirs(sessions)
        self.write_json(os.path.join(sessions, "s1.json"), {"state": "idle"})
        self.run_setup("uninstall")
        self.assertTrue(os.path.exists(os.path.join(sessions, "s1.json")))
        self.assertFalse(os.path.exists(os.path.join(self.state, "hook.py")))
        self.run_setup("uninstall", "--purge")
        self.assertFalse(os.path.exists(self.state))

    def test_uninstall_on_clean_home_is_a_no_op(self):
        out = self.run_setup("uninstall")
        self.assertEqual(out["changes"], [])
        self.assertFalse(os.path.exists(self.codex))

    def test_detect_finds_cli_in_local_bin(self):
        local_bin = os.path.join(self.home, ".local", "bin")
        os.makedirs(local_bin)
        fake = os.path.join(local_bin, "codex")
        with open(fake, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 1\n")
        os.chmod(fake, 0o755)
        # PATH holds nothing; ~/.local/bin is the first known location checked.
        self.env["PATH"] = os.path.join(self.home, "empty")
        out = self.run_setup("detect")
        self.assertTrue(out["installed"])
        self.assertEqual(out["path"], fake)

    def test_unknown_command_and_option_fail_as_json(self):
        self.run_setup("bogus", expect=1)
        self.run_setup("install", "--nope", expect=1)


if __name__ == "__main__":
    unittest.main()
