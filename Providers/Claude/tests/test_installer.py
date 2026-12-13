"""Tests for setup.py against a temporary HOME (never the real ~/.claude)."""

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

EVENTS = ("SessionStart", "UserPromptSubmit", "PermissionRequest", "PermissionDenied",
          "PostToolUse", "PostToolUseFailure", "Notification", "Stop", "SessionEnd")


def legacy_settings(tilde_dir="~/.claude", extra=None):
    """settings.json as the standalone claude-bar install.sh left it."""
    root = dict(extra or {})
    root["statusLine"] = {"type": "command",
                          "command": "python3 %s/claude-bar/statusline.py" % tilde_dir,
                          "padding": 1, "refreshInterval": 10}
    root["hooks"] = {e: [{"hooks": [{"type": "command",
                                     "command": "python3 %s/claude-bar/hook.py" % tilde_dir,
                                     "async": True}]}] for e in EVENTS}
    return root


USER_SETTINGS = {
    "model": "opus",
    "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}],
              "PreToolUse": [{"matcher": "Bash",
                              "hooks": [{"type": "command", "command": "echo guard"}]}]},
}


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        self.default = os.path.join(self.home, ".claude")
        self.env = dict(os.environ, HOME=self.home, PYTHONDONTWRITEBYTECODE="1")
        self.env.pop("CLAUDE_CONFIG_DIR", None)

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

    def settings(self, config_dir=None):
        return os.path.join(config_dir or self.default, "settings.json")

    def state(self, config_dir=None):
        return os.path.join(config_dir or self.default, "claude-bar")

    def write_json(self, path, obj, mode=0o600):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(obj, fh)
        os.chmod(path, mode)

    def read_json(self, path):
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)

    def make_account(self, name):
        path = os.path.join(self.home, name)
        self.write_json(os.path.join(path, ".claude.json"), {})
        return path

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

    def states(self, status, config_dir=None):
        config_dir = config_dir or self.default
        out = {}
        for item in status["items"]:
            if item["account"] != config_dir:
                continue
            key = os.path.basename(item["path"])
            if key == "settings.json":
                key = "statusLine" if "statusLine" in item["description"] else "hooks"
            out[key] = item["state"]
        return out

    def install_legacy(self, config_dir=None, tilde_dir="~/.claude", extra=None):
        os.makedirs(self.state(config_dir), mode=0o700, exist_ok=True)
        for name in ("hook.py", "statusline.py"):
            shutil.copy(os.path.join(SCRIPTS_SRC, name), os.path.join(self.state(config_dir), name))
        self.write_json(self.settings(config_dir), legacy_settings(tilde_dir, extra))

    # ------------------------------------------------------------------

    def test_clean_home_install(self):
        status = self.run_setup("status")
        self.assertFalse(status["configured"])
        self.assertEqual(set(self.states(status).values()), {"missing"})

        out = self.run_setup("install")
        self.assertEqual(out["backups"], [])
        self.assertEqual(out["accounts"], [self.default])
        self.assertEqual(self.read_json(self.settings()), legacy_settings())
        self.assertEqual(stat.S_IMODE(os.stat(self.state()).st_mode), 0o700)
        self.assertTrue(self.run_setup("status")["configured"])

    def test_plan_writes_nothing(self):
        self.write_json(self.settings(), USER_SETTINGS)
        before = self.snapshot()
        plan = self.run_setup("plan")
        self.assertEqual(len(plan["changes"]), 3)
        self.assertEqual(self.snapshot(), before)

    def test_user_hooks_preserved_backup_and_uninstall_restores(self):
        self.write_json(self.settings(), USER_SETTINGS, mode=0o644)
        out = self.run_setup("install")
        self.assertEqual(len(out["backups"]), 1)
        self.assertIn("settings.json.aistatus-backup-", out["backups"][0])
        self.assertEqual(self.read_json(out["backups"][0]), USER_SETTINGS)
        self.assertEqual(stat.S_IMODE(os.stat(self.settings()).st_mode), 0o644)

        merged = self.read_json(self.settings())
        self.assertEqual(merged["model"], "opus")
        self.assertEqual(merged["hooks"]["Stop"][0], USER_SETTINGS["hooks"]["Stop"][0])
        self.assertEqual(merged["hooks"]["PreToolUse"], USER_SETTINGS["hooks"]["PreToolUse"])
        for event in EVENTS:
            self.assertIn(event, merged["hooks"])

        un = self.run_setup("uninstall")
        self.assertEqual(len(un["backups"]), 1)
        self.assertEqual(self.read_json(self.settings()), USER_SETTINGS)
        self.assertFalse(os.path.exists(self.state()))

    def test_shared_block_keeps_the_users_handler(self):
        self.install_legacy()
        root = self.read_json(self.settings())
        root["hooks"]["Stop"][0]["hooks"].insert(0, {"type": "command", "command": "say done"})
        self.write_json(self.settings(), root)
        self.run_setup("uninstall")
        self.assertEqual(self.read_json(self.settings()),
                         {"hooks": {"Stop": [{"hooks": [{"type": "command",
                                                         "command": "say done"}]}]}})

    def test_foreign_statusline_kept(self):
        custom = {"type": "command", "command": "my-line"}
        self.write_json(self.settings(), {"statusLine": custom})
        self.assertEqual(self.states(self.run_setup("status"))["statusLine"], "foreign")
        out = self.run_setup("install")
        self.assertTrue(out["notes"])
        self.assertEqual(self.read_json(self.settings())["statusLine"], custom)
        self.assertTrue(self.run_setup("status")["configured"])
        self.run_setup("uninstall")
        self.assertEqual(self.read_json(self.settings()), {"statusLine": custom})

    def test_idempotent_install(self):
        self.write_json(self.settings(), USER_SETTINGS)
        self.run_setup("install")
        before = self.snapshot()
        again = self.run_setup("install")
        self.assertEqual(again["changes"], [])
        self.assertEqual(again["backups"], [])
        self.assertEqual(self.snapshot(), before)

    def test_invalid_json_aborts_with_nothing_written(self):
        os.makedirs(self.default)
        with open(self.settings(), "w", encoding="utf-8") as fh:
            fh.write("{invalid json")
        before = self.snapshot()
        for command in ("status", "plan", "install", "uninstall"):
            out = self.run_setup(command, expect=1)
            self.assertIn("not valid JSON", out["error"])
        self.assertEqual(self.snapshot(), before)

    def test_invalid_json_in_second_account_aborts_before_the_first(self):
        work = self.make_account(".claude-work")
        with open(self.settings(work), "w", encoding="utf-8") as fh:
            fh.write("[1, 2")
        before = self.snapshot()
        self.run_setup("install", "--all-accounts", expect=1)
        self.assertEqual(self.snapshot(), before)

    def test_hooks_of_wrong_type_abort(self):
        self.write_json(self.settings(), {"hooks": ["not", "an", "object"]})
        before = self.snapshot()
        self.run_setup("install", expect=1)
        self.assertEqual(self.snapshot(), before)

    def test_legacy_standalone_install_recognized(self):
        self.install_legacy(extra={"model": "opus"})
        self.assertTrue(self.run_setup("status")["configured"])
        self.assertEqual(self.run_setup("install")["changes"], [])

    def test_legacy_tweaks_kept_and_old_path_fixed(self):
        root = legacy_settings()
        root["statusLine"]["padding"] = 0
        root["statusLine"]["command"] = "python3 /somewhere/else/claude-bar/statusline.py"
        root["hooks"]["Stop"][0]["hooks"][0]["command"] = "python3 /old/claude-bar/hook.py"
        self.write_json(self.settings(), root)
        states = self.states(self.run_setup("status"))
        self.assertEqual(states["hooks"], "outdated")
        self.assertEqual(states["statusLine"], "outdated")
        self.run_setup("install")
        fixed = self.read_json(self.settings())
        self.assertEqual(fixed["statusLine"]["padding"], 0)
        expected = legacy_settings()
        self.assertEqual(fixed["statusLine"]["command"], expected["statusLine"]["command"])
        self.assertEqual(fixed["hooks"], expected["hooks"])

    def test_outdated_script_refreshed(self):
        self.install_legacy()
        hook = os.path.join(self.state(), "hook.py")
        with open(hook, "w", encoding="utf-8") as fh:
            fh.write("# an older version\n")
        status = self.run_setup("status")
        self.assertFalse(status["configured"])
        self.assertEqual(self.states(status)["hook.py"], "outdated")
        out = self.run_setup("install")
        self.assertEqual([(c["path"], c["action"]) for c in out["changes"]], [(hook, "update")])
        with open(hook, "rb") as fh, open(os.path.join(SCRIPTS_SRC, "hook.py"), "rb") as src:
            self.assertEqual(fh.read(), src.read())

    def test_uninstall_keeps_session_data_unless_purge(self):
        self.run_setup("install")
        sessions = os.path.join(self.state(), "sessions")
        os.makedirs(sessions)
        self.write_json(os.path.join(sessions, "s1.json"), {"state": "idle"})
        self.run_setup("uninstall")
        self.assertTrue(os.path.exists(os.path.join(sessions, "s1.json")))
        self.run_setup("uninstall", "--purge")
        self.assertFalse(os.path.exists(self.state()))

    # ---------------------------------------------------------- accounts

    def test_default_install_only_touches_the_default_account(self):
        work = self.make_account(".claude-work")
        os.makedirs(os.path.join(self.home, ".claude-nojson"))
        detect = self.run_setup("detect")
        self.assertEqual(detect["accounts"], [work])  # ~/.claude does not exist yet
        out = self.run_setup("install")
        self.assertEqual(out["accounts"], [self.default])
        self.assertFalse(os.path.exists(self.settings(work)))

    def test_all_accounts_and_followups(self):
        work = self.make_account(".claude-work")
        out = self.run_setup("install", "--all-accounts")
        self.assertEqual(out["accounts"], [self.default, work])
        self.assertEqual(self.read_json(self.settings(work)), legacy_settings("~/.claude-work"))
        self.assertEqual({c["account"] for c in out["changes"]}, {self.default, work})

        # Without flags, status and install keep covering every account set up.
        status = self.run_setup("status")
        self.assertEqual(status["accounts"], [self.default, work])
        self.assertTrue(status["configured"])
        with open(os.path.join(self.state(work), "statusline.py"), "w", encoding="utf-8") as fh:
            fh.write("# old\n")
        self.assertEqual(self.states(self.run_setup("status"), work)["statusline.py"], "outdated")
        self.assertEqual(len(self.run_setup("install")["changes"]), 1)

        # Uninstall without flags clears every account it finds.
        self.run_setup("uninstall")
        self.assertEqual(self.read_json(self.settings(work)), {})
        self.assertEqual(self.read_json(self.settings()), {})

    def test_legacy_install_in_extra_account_recognized(self):
        work = self.make_account(".claude-work")
        self.install_legacy(work, "~/.claude-work")
        status = self.run_setup("status")
        self.assertEqual(status["accounts"], [self.default, work])
        self.assertEqual(set(self.states(status, work).values()), {"ok"})

    def test_explicit_config_dir_with_space_is_quoted(self):
        odd = os.path.join(self.home, "my claude")
        os.makedirs(odd)
        self.run_setup("install", "--config-dir", odd)
        root = self.read_json(self.settings(odd))
        cmd = root["hooks"]["Stop"][0]["hooks"][0]["command"]
        self.assertTrue(cmd.startswith("python3 '"), cmd)
        self.assertFalse(os.path.exists(self.default))
        status = self.run_setup("status", "--config-dir=" + odd)
        self.assertTrue(status["configured"])

    def test_claude_config_dir_env_inside_home_is_an_account(self):
        custom = os.path.join(self.home, "accounts", "side")
        os.makedirs(custom)
        self.env["CLAUDE_CONFIG_DIR"] = custom
        self.assertIn(custom, self.run_setup("detect")["accounts"])
        outside = tempfile.mkdtemp()
        try:
            self.env["CLAUDE_CONFIG_DIR"] = outside
            self.assertNotIn(outside, self.run_setup("detect")["accounts"])
            self.run_setup("uninstall")
        finally:
            shutil.rmtree(outside)

    def test_detect_finds_cli_in_local_bin(self):
        local_bin = os.path.join(self.home, ".local", "bin")
        os.makedirs(local_bin)
        fake = os.path.join(local_bin, "claude")
        with open(fake, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 1\n")
        os.chmod(fake, 0o755)
        self.env["PATH"] = os.path.join(self.home, "empty")
        out = self.run_setup("detect")
        self.assertTrue(out["installed"])
        self.assertEqual(out["path"], fake)

    def test_unknown_command_and_option_fail_as_json(self):
        self.run_setup("bogus", expect=1)
        self.run_setup("install", "--purge", expect=1)
        self.run_setup("install", "--config-dir", expect=1)


if __name__ == "__main__":
    unittest.main()
