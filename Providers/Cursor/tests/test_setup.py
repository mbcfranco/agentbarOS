import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest

PROVIDER_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SETUP = os.path.join(PROVIDER_ROOT, "setup.py")
SOURCE_HOOK = os.path.join(PROVIDER_ROOT, "scripts", "hook.py")

EVENTS = ("sessionStart", "beforeSubmitPrompt", "postToolUse", "afterShellExecution",
          "afterFileEdit", "afterAgentResponse", "stop", "sessionEnd")
PERMISSION_EVENTS = ("beforeShellExecution", "beforeMCPExecution", "beforeReadFile",
                     "preToolUse", "subagentStart")
USER_HOOK = {"command": "./hooks/format.sh"}
USER_SHELL_GUARD = {"command": "./hooks/guard.sh", "timeout": 30}


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        self.env = dict(os.environ)
        self.env["HOME"] = self.home
        # Keep detect() from seeing a real `cursor` on the developer's PATH.
        self.env["PATH"] = "/usr/bin:/bin"
        # Python's own bytecode cache would otherwise land in $HOME/Library/Caches.
        self.env["PYTHONDONTWRITEBYTECODE"] = "1"
        self.cursor = os.path.join(self.home, ".cursor")
        self.hooks_file = os.path.join(self.cursor, "hooks.json")
        self.installed = os.path.join(self.cursor, "cursor-bar", "hook.py")

    def tearDown(self):
        self.tmp.cleanup()

    def run_setup(self, command, expect_code=0):
        proc = subprocess.run([sys.executable, SETUP, command], capture_output=True, text=True,
                              env=self.env, check=False, timeout=30)
        self.assertEqual(proc.returncode, expect_code, proc.stdout + proc.stderr)
        lines = proc.stdout.strip().splitlines()
        self.assertEqual(len(lines), 1, proc.stdout)
        return json.loads(lines[0])

    def write_hooks(self, content):
        os.makedirs(self.cursor, exist_ok=True)
        with open(self.hooks_file, "w", encoding="utf-8") as fh:
            fh.write(content if isinstance(content, str) else json.dumps(content))

    def read_hooks(self):
        with open(self.hooks_file, encoding="utf-8") as fh:
            return json.load(fh)

    def snapshot(self):
        out = {}
        for root, dirs, files in os.walk(self.home):
            if root == self.home and "Library" in dirs:
                dirs.remove("Library")  # interpreter caches, not ours
            for name in files:
                p = os.path.join(root, name)
                with open(p, "rb") as fh:
                    out[p] = fh.read()
        return out

    def ours(self, entries):
        return [e for e in entries if "cursor-bar/hook.py" in e.get("command", "")]

    # Shapes

    def assert_change_shape(self, changes):
        self.assertIsInstance(changes, list)
        for c in changes:
            self.assertEqual(set(c.keys()), {"path", "action", "description"})
            for v in c.values():
                self.assertIsInstance(v, str)

    def test_detect_shape(self):
        out = self.run_setup("detect")
        self.assertEqual(set(out.keys()), {"ok", "installed", "path", "note"})
        self.assertTrue(out["ok"])
        self.assertIsInstance(out["installed"], bool)
        self.assertIsInstance(out["note"], str)
        if not out["installed"]:
            self.assertIsNone(out["path"])

    def test_detect_cursor_dir_or_app(self):
        os.makedirs(self.cursor)
        out = self.run_setup("detect")
        self.assertTrue(out["installed"])
        self.assertIsInstance(out["path"], str)

    def test_detect_home_applications(self):
        if os.path.isdir("/Applications/Cursor.app"):
            self.skipTest("/Applications/Cursor.app takes precedence on this Mac")
        os.makedirs(os.path.join(self.home, "Applications", "Cursor.app"))
        out = self.run_setup("detect")
        self.assertTrue(out["installed"])
        self.assertEqual(out["path"], os.path.join(self.home, "Applications", "Cursor.app"))

    def test_status_shape_clean(self):
        out = self.run_setup("status")
        self.assertEqual(set(out.keys()), {"ok", "configured", "items"})
        self.assertFalse(out["configured"])
        for item in out["items"]:
            self.assertEqual(set(item.keys()), {"path", "description", "state"})
            self.assertIn(item["state"], ("ok", "missing", "outdated", "foreign"))
        self.assertEqual({i["state"] for i in out["items"]}, {"missing"})

    # Plan

    def test_plan_writes_nothing(self):
        self.write_hooks({"version": 1, "hooks": {"afterFileEdit": [USER_HOOK]}})
        before = self.snapshot()
        out = self.run_setup("plan")
        self.assertTrue(out["ok"])
        self.assert_change_shape(out["changes"])
        self.assertEqual({c["path"] for c in out["changes"]}, {self.hooks_file, self.installed})
        self.assertEqual(self.snapshot(), before)

    def test_plan_on_clean_home_writes_nothing(self):
        out = self.run_setup("plan")
        self.assertEqual([c["action"] for c in out["changes"]], ["create", "create"])
        self.assertFalse(os.path.exists(self.cursor))

    # Install

    def test_install_clean(self):
        out = self.run_setup("install")
        self.assertTrue(out["ok"])
        self.assert_change_shape(out["changes"])
        self.assertEqual(out["backups"], [])
        config = self.read_hooks()
        self.assertEqual(config["version"], 1)
        self.assertEqual(set(config["hooks"].keys()), set(EVENTS))
        for event in EVENTS:
            entries = config["hooks"][event]
            self.assertEqual(len(entries), 1)
            cmd = entries[0]["command"]
            self.assertTrue(cmd.startswith("python3 "), cmd)
            self.assertTrue(cmd.endswith(" " + event), cmd)
            self.assertIn(self.installed, cmd)
            self.assertIsInstance(entries[0]["timeout"], int)
        for event in PERMISSION_EVENTS:
            self.assertNotIn(event, config["hooks"])
        with open(self.installed, "rb") as a, open(SOURCE_HOOK, "rb") as b:
            self.assertEqual(a.read(), b.read())
        self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(self.installed)).st_mode), 0o700)
        status = self.run_setup("status")
        self.assertTrue(status["configured"])
        self.assertEqual({i["state"] for i in status["items"]}, {"ok"})

    def test_install_preserves_user_hooks_and_backs_up(self):
        original = {
            "version": 1,
            "hooks": {
                "afterFileEdit": [USER_HOOK],
                "beforeShellExecution": [USER_SHELL_GUARD],
                "stop": [{"command": "./hooks/notify.sh"}],
            },
            "someFutureKey": {"keep": True},
        }
        self.write_hooks(original)
        os.chmod(self.hooks_file, 0o600)
        out = self.run_setup("install")
        self.assertEqual(len(out["backups"]), 1)
        backup = out["backups"][0]
        self.assertTrue(os.path.basename(backup).startswith("hooks.json.aistatus-backup-"))
        with open(backup, encoding="utf-8") as fh:
            self.assertEqual(json.load(fh), original)

        config = self.read_hooks()
        self.assertEqual(config["someFutureKey"], {"keep": True})
        self.assertEqual(config["hooks"]["beforeShellExecution"], [USER_SHELL_GUARD])
        self.assertEqual(config["hooks"]["afterFileEdit"][0], USER_HOOK)
        self.assertEqual(len(self.ours(config["hooks"]["afterFileEdit"])), 1)
        self.assertEqual(config["hooks"]["stop"][0], {"command": "./hooks/notify.sh"})
        self.assertEqual(stat.S_IMODE(os.stat(self.hooks_file).st_mode), 0o600)

        status = self.run_setup("status")
        self.assertTrue(status["configured"])
        foreign = [i for i in status["items"] if i["state"] == "foreign"]
        self.assertEqual(len(foreign), 3)

    def test_install_adds_version_when_missing(self):
        self.write_hooks({"hooks": {"afterFileEdit": [USER_HOOK]}})
        self.run_setup("install")
        config = self.read_hooks()
        self.assertEqual(list(config.keys())[0], "version")
        self.assertEqual(config["version"], 1)

    def test_install_is_idempotent(self):
        self.write_hooks({"version": 1, "hooks": {"afterFileEdit": [USER_HOOK]}})
        self.run_setup("install")
        after_first = self.snapshot()
        out = self.run_setup("install")
        self.assertEqual(out["changes"], [])
        self.assertEqual(out["backups"], [])
        self.assertEqual(self.snapshot(), after_first)
        self.assertEqual(self.run_setup("plan")["changes"], [])

    def test_install_refreshes_outdated_entries_once(self):
        self.write_hooks({"version": 1, "hooks": {
            "stop": [USER_HOOK, {"command": "python3 ~/.cursor/cursor-bar/hook.py"},
                     {"command": "python3 ~/.cursor/cursor-bar/hook.py stop"}],
        }})
        status = self.run_setup("status")
        stop_item = [i for i in status["items"] if i["description"] == "stop hook"][0]
        self.assertEqual(stop_item["state"], "outdated")
        self.run_setup("install")
        entries = self.read_hooks()["hooks"]["stop"]
        self.assertEqual(entries[0], USER_HOOK)
        self.assertEqual(len(self.ours(entries)), 1)
        self.assertTrue(self.run_setup("status")["configured"])

    def test_outdated_hook_script_is_reported_and_replaced(self):
        self.run_setup("install")
        with open(self.installed, "w") as fh:
            fh.write("# old version\n")
        items = self.run_setup("status")["items"]
        self.assertEqual(items[0]["state"], "outdated")
        out = self.run_setup("install")
        self.assertEqual([c["path"] for c in out["changes"]], [self.installed])
        self.assertEqual(out["backups"], [])
        self.assertTrue(self.run_setup("status")["configured"])

    def test_invalid_json_aborts_with_nothing_written(self):
        for bad in ("{not json", "[1, 2]", '{"hooks": []}', '{"hooks": {"stop": {"command": "x"}}}'):
            self.write_hooks(bad)
            before = self.snapshot()
            for command in ("install", "plan", "status", "uninstall"):
                out = self.run_setup(command, expect_code=1)
                self.assertFalse(out["ok"])
                self.assertIsInstance(out["error"], str)
                self.assertEqual(self.snapshot(), before, (bad, command))
            self.assertFalse(os.path.exists(self.installed))

    def test_symlinked_hooks_file_stays_a_symlink(self):
        os.makedirs(self.cursor)
        real = os.path.join(self.home, "dotfiles-hooks.json")
        with open(real, "w") as fh:
            json.dump({"version": 1, "hooks": {"afterFileEdit": [USER_HOOK]}}, fh)
        os.symlink(real, self.hooks_file)
        self.run_setup("install")
        self.assertTrue(os.path.islink(self.hooks_file))
        with open(real) as fh:
            self.assertEqual(len(self.ours(json.load(fh)["hooks"]["afterFileEdit"])), 1)

    # Uninstall

    def test_uninstall_removes_only_ours(self):
        original = {"version": 1, "hooks": {"afterFileEdit": [USER_HOOK],
                                            "beforeShellExecution": [USER_SHELL_GUARD]}}
        self.write_hooks(original)
        self.run_setup("install")
        out = self.run_setup("uninstall")
        self.assertTrue(out["ok"])
        self.assert_change_shape(out["changes"])
        self.assertEqual(len(out["backups"]), 1)
        self.assertEqual(self.read_hooks(), original)
        self.assertFalse(os.path.exists(self.installed))
        again = self.run_setup("uninstall")
        self.assertEqual(again["changes"], [])
        self.assertEqual(again["backups"], [])

    def test_uninstall_on_clean_home(self):
        out = self.run_setup("uninstall")
        self.assertEqual(out, {"ok": True, "changes": [], "backups": []})
        self.assertFalse(os.path.exists(self.cursor))

    def test_bad_command(self):
        out = self.run_setup("explode", expect_code=1)
        self.assertFalse(out["ok"])

    # The installed hook really runs from its new home.

    def test_installed_command_runs(self):
        self.run_setup("install")
        cmd = self.read_hooks()["hooks"]["beforeSubmitPrompt"][0]["command"]
        payload = {"hook_event_name": "beforeSubmitPrompt", "conversation_id": "abc-123",
                   "workspace_roots": ["/tmp/example-project"]}
        proc = subprocess.run(["/bin/sh", "-c", cmd], input=json.dumps(payload), text=True,
                              capture_output=True, env=self.env, cwd=self.cursor, check=False, timeout=20)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout), {"continue": True})
        with open(os.path.join(self.cursor, "cursor-bar", "sessions", "abc-123.json")) as fh:
            self.assertEqual(json.load(fh)["state"], "working")


if __name__ == "__main__":
    unittest.main()
