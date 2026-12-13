import json
import os
import subprocess
import tempfile
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INSTALL_SH = os.path.join(REPO_ROOT, "install.sh")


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
            if ev not in config:
                continue
            entries = config[ev]
            if not isinstance(entries, list):
                raise AssertionError(f"{hook_name}.{ev} must be a list")
            for idx, handler in enumerate(entries):
                if not isinstance(handler, dict):
                    raise AssertionError(f"{hook_name}.{ev}[{idx}] must be a dict")
                cmd = handler.get("command")
                if not isinstance(cmd, str) or not cmd.strip():
                    raise AssertionError(
                        f"{hook_name}.{ev}[{idx}]: command hook must specify non-empty 'command'"
                    )
                if "hooks" in handler:
                    raise AssertionError(
                        f"{hook_name}.{ev}[{idx}]: flat event must not wrap handlers in 'hooks'"
                    )
        for ev in TOOL_EVENTS:
            if ev not in config:
                continue
            groups = config[ev]
            if not isinstance(groups, list):
                raise AssertionError(f"{hook_name}.{ev} must be a list")
            for idx, group in enumerate(groups):
                if not isinstance(group, dict):
                    raise AssertionError(f"{hook_name}.{ev}[{idx}] must be a dict")
                if not isinstance(group.get("matcher"), str):
                    raise AssertionError(f"{hook_name}.{ev}[{idx}]: 'matcher' must be a string")
                handlers = group.get("hooks")
                if not isinstance(handlers, list) or not handlers:
                    raise AssertionError(f"{hook_name}.{ev}[{idx}]: 'hooks' must be a non-empty list")
                for h_idx, handler in enumerate(handlers):
                    if not isinstance(handler, dict):
                        raise AssertionError(f"{hook_name}.{ev}[{idx}].hooks[{h_idx}] must be a dict")
                    cmd = handler.get("command")
                    if not isinstance(cmd, str) or not cmd.strip():
                        raise AssertionError(
                            f"{hook_name}.{ev}[{idx}].hooks[{h_idx}]: command hook must specify non-empty 'command'"
                        )


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        self.env = os.environ.copy()
        self.env["HOME"] = self.home

    def tearDown(self):
        self.tmp.cleanup()

    def run_installer(self, *args):
        return subprocess.run(
            ["/bin/bash", INSTALL_SH, *args],
            cwd=REPO_ROOT,
            env=self.env,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_dry_run_from_clean_home_writes_nothing(self):
        res = self.run_installer("--dry-run")
        self.assertEqual(res.returncode, 0, msg=res.stderr + res.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.home, ".gemini")))

    def test_dry_run_preserves_existing_custom_statusline_and_hooks(self):
        cfg_dir = os.path.join(self.home, ".gemini", "config")
        cli_dir = os.path.join(self.home, ".gemini", "antigravity-cli")
        os.makedirs(cfg_dir, exist_ok=True)
        os.makedirs(cli_dir, exist_ok=True)

        hooks_path = os.path.join(cfg_dir, "hooks.json")
        settings_path = os.path.join(cli_dir, "settings.json")

        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump({"my-linter": {"PostToolUse": []}}, fh)
        with open(settings_path, "w", encoding="utf-8") as fh:
            json.dump({"statusLine": {"type": "command", "command": "my-statusline"}}, fh)

        res = self.run_installer("--dry-run")
        self.assertEqual(res.returncode, 0, msg=res.stderr + res.stdout)
        self.assertIn("EXISTING CUSTOM STATUSLINE DETECTED", res.stdout)
        self.assertIn("gemini-status added", res.stdout)

        # Dry-run must not mutate existing files
        with open(hooks_path, encoding="utf-8") as fh:
            self.assertEqual(json.load(fh), {"my-linter": {"PostToolUse": []}})
        with open(settings_path, encoding="utf-8") as fh:
            self.assertEqual(
                json.load(fh),
                {"statusLine": {"type": "command", "command": "my-statusline"}},
            )

    def test_invalid_json_aborts_before_modifying_anything(self):
        cfg_dir = os.path.join(self.home, ".gemini", "config")
        os.makedirs(cfg_dir, exist_ok=True)
        with open(os.path.join(cfg_dir, "hooks.json"), "w", encoding="utf-8") as fh:
            fh.write("{invalid json")

        res = self.run_installer("--dry-run")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("NOT valid JSON", res.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.home, ".gemini", "gemini-bar")))

    def test_uninstall_dry_run_clean_on_empty_home(self):
        res = self.run_installer("--uninstall", "--dry-run")
        self.assertEqual(res.returncode, 0, msg=res.stderr + res.stdout)
        self.assertIn("not registered", res.stdout)

    def test_scripts_only_install_idempotent_and_clean_uninstall(self):
        cfg_dir = os.path.join(self.home, ".gemini", "config")
        cli_dir = os.path.join(self.home, ".gemini", "antigravity-cli")
        os.makedirs(cfg_dir, exist_ok=True)
        os.makedirs(cli_dir, exist_ok=True)

        hooks_path = os.path.join(cfg_dir, "hooks.json")
        settings_path = os.path.join(cli_dir, "settings.json")
        user_hook = {
            "Stop": [{"type": "command", "command": "echo hi"}],
            "PreToolUse": [
                {"matcher": "run_command", "hooks": [{"type": "command", "command": "echo tool"}]}
            ],
        }
        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump({"user-hook": user_hook}, fh)
        with open(settings_path, "w", encoding="utf-8") as fh:
            json.dump({"colorScheme": "dark"}, fh)

        # First install
        r1 = self.run_installer("--scripts-only")
        self.assertEqual(r1.returncode, 0, msg=r1.stderr + r1.stdout)
        state_dir = os.path.join(self.home, ".gemini", "gemini-bar")
        self.assertEqual(os.stat(state_dir).st_mode & 0o777, 0o700)
        for script_name in ("hook.py", "statusline.py"):
            script_path = os.path.join(state_dir, script_name)
            self.assertEqual(os.stat(script_path).st_mode & 0o777, 0o700)
        with open(hooks_path, encoding="utf-8") as fh:
            hooks = json.load(fh)
        self.assertEqual(hooks["user-hook"], user_hook)
        self.assertIn("gemini-status", hooks)
        validate_agy_hooks_schema(hooks)

        with open(settings_path, encoding="utf-8") as fh:
            settings = json.load(fh)
        self.assertEqual(settings["colorScheme"], "dark")
        self.assertTrue(settings["statusLine"]["stack_with_default"])
        self.assertIn("gemini-bar/statusline.py", settings["statusLine"]["command"])

        # Second install (idempotent — unchanged)
        r2 = self.run_installer("--scripts-only")
        self.assertEqual(r2.returncode, 0, msg=r2.stderr + r2.stdout)
        self.assertIn("hooks.json unchanged", r2.stdout)
        self.assertIn("settings.json unchanged", r2.stdout)

        # Uninstall removes only GeminiStatus entries and preserves user config
        r3 = self.run_installer("--uninstall", "--dry-run")
        self.assertEqual(r3.returncode, 0, msg=r3.stderr + r3.stdout)
        self.assertIn("gemini-status removed", r3.stdout)
        self.assertIn("statusLine: removed", r3.stdout)

    def test_migrates_legacy_grouped_gemini_status_preserving_user_hooks(self):
        cfg_dir = os.path.join(self.home, ".gemini", "config")
        os.makedirs(cfg_dir, exist_ok=True)
        hooks_path = os.path.join(cfg_dir, "hooks.json")

        legacy_grouped = {
            "enabled": True,
            "SessionStart": [{"hooks": [{"type": "command", "command": "python3 ~/.gemini/gemini-bar/hook.py", "timeout": 10}]}],
            "PreInvocation": [{"hooks": [{"type": "command", "command": "python3 ~/.gemini/gemini-bar/hook.py", "timeout": 10}]}],
            "PostInvocation": [{"hooks": [{"type": "command", "command": "python3 ~/.gemini/gemini-bar/hook.py", "timeout": 10}]}],
            "PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": "python3 ~/.gemini/gemini-bar/hook.py", "timeout": 10}]}],
            "PostToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": "python3 ~/.gemini/gemini-bar/hook.py", "timeout": 10}]}],
            "Stop": [{"hooks": [{"type": "command", "command": "python3 ~/.gemini/gemini-bar/hook.py", "timeout": 10}]}],
        }
        user_hook = {
            "enabled": True,
            "SessionStart": [{"type": "command", "command": "echo user-init", "timeout": 5}],
            "PostToolUse": [
                {"matcher": "write_file", "hooks": [{"type": "command", "command": "echo lint"}]}
            ],
        }
        # Confirm validator rejects the legacy broken structure before migration
        with self.assertRaises(AssertionError):
            validate_agy_hooks_schema({"gemini-status": legacy_grouped, "user-hook": user_hook})

        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump({"gemini-status": legacy_grouped, "user-hook": user_hook}, fh)

        res = self.run_installer("--scripts-only")
        self.assertEqual(res.returncode, 0, msg=res.stderr + res.stdout)
        self.assertIn("gemini-status updated", res.stdout)

        with open(hooks_path, encoding="utf-8") as fh:
            migrated = json.load(fh)

        validate_agy_hooks_schema(migrated)
        self.assertEqual(migrated["user-hook"], user_hook)
        for ev in FLAT_EVENTS:
            self.assertIn(ev, migrated["gemini-status"])
            self.assertNotIn("hooks", migrated["gemini-status"][ev][0])
        for ev in TOOL_EVENTS:
            self.assertIn(ev, migrated["gemini-status"])
            self.assertEqual(migrated["gemini-status"][ev][0]["matcher"], "*")

    def test_real_uninstall_scripts_only_removes_geminibar_and_preserves_user_config(self):
        cfg_dir = os.path.join(self.home, ".gemini", "config")
        cli_dir = os.path.join(self.home, ".gemini", "antigravity-cli")
        os.makedirs(cfg_dir, exist_ok=True)
        os.makedirs(cli_dir, exist_ok=True)

        hooks_path = os.path.join(cfg_dir, "hooks.json")
        settings_path = os.path.join(cli_dir, "settings.json")
        user_hook = {"Stop": [{"type": "command", "command": "echo keep-me"}]}
        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump({"user-hook": user_hook}, fh)
        with open(settings_path, "w", encoding="utf-8") as fh:
            json.dump({"colorScheme": "dark"}, fh)

        r_in = self.run_installer("--scripts-only")
        self.assertEqual(r_in.returncode, 0, msg=r_in.stderr + r_in.stdout)

        r_un = self.run_installer("--uninstall", "--scripts-only")
        self.assertEqual(r_un.returncode, 0, msg=r_un.stderr + r_un.stdout)

        with open(hooks_path, encoding="utf-8") as fh:
            hooks = json.load(fh)
        self.assertEqual(hooks, {"user-hook": user_hook})

        with open(settings_path, encoding="utf-8") as fh:
            settings = json.load(fh)
        self.assertEqual(settings, {"colorScheme": "dark"})

        self.assertFalse(os.path.exists(os.path.join(self.home, ".gemini", "gemini-bar")))
        backups = [f for f in os.listdir(cfg_dir) if f.startswith("hooks.json.bak.")]
        self.assertTrue(backups, "Expected timestamped backup of hooks.json")

    def test_real_uninstall_preserves_third_party_custom_statusline(self):
        cli_dir = os.path.join(self.home, ".gemini", "antigravity-cli")
        os.makedirs(cli_dir, exist_ok=True)
        settings_path = os.path.join(cli_dir, "settings.json")
        custom_sl = {"type": "command", "command": "my-custom-statusline"}
        with open(settings_path, "w", encoding="utf-8") as fh:
            json.dump({"statusLine": custom_sl}, fh)

        self.assertEqual(self.run_installer("--scripts-only").returncode, 0)
        self.assertEqual(self.run_installer("--uninstall", "--scripts-only").returncode, 0)

        with open(settings_path, encoding="utf-8") as fh:
            self.assertEqual(json.load(fh), {"statusLine": custom_sl})


if __name__ == "__main__":
    unittest.main()
