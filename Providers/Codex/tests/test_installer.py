"""Isolated tests for install.sh (dry-run, idempotency, hook merging, backups, uninstall)."""

import json
import os
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INSTALL_SH = os.path.join(REPO_ROOT, "install.sh")


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.codex_home = os.path.join(self.tmp.name, ".codex")
        self.env = dict(os.environ, HOME=self.tmp.name, CODEX_HOME=self.codex_home)

    def tearDown(self):
        self.tmp.cleanup()

    def run_installer(self, *args):
        return subprocess.run(
            ["bash", INSTALL_SH, *args],
            cwd=REPO_ROOT,
            env=self.env,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_dry_run_makes_no_changes(self):
        res = self.run_installer("--dry-run", "--scripts-only")
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        self.assertFalse(os.path.exists(self.codex_home))

    def test_install_idempotent_preserves_user_hooks_and_uninstalls_cleanly(self):
        os.makedirs(self.codex_home, exist_ok=True)
        hooks_path = os.path.join(self.codex_home, "hooks.json")
        existing = {
            "hooks": {
                "PreToolUse": [
                    {
                        "matcher": "Bash",
                        "hooks": [{"type": "command", "command": "echo user-guard"}],
                    }
                ]
            }
        }
        with open(hooks_path, "w", encoding="utf-8") as fh:
            json.dump(existing, fh)

        # First install
        res1 = self.run_installer("--scripts-only")
        self.assertEqual(res1.returncode, 0, msg=res1.stderr + res1.stdout)

        state_dir = os.path.join(self.codex_home, "codex-bar")
        hook_py = os.path.join(state_dir, "hook.py")
        self.assertTrue(os.path.exists(hook_py))
        self.assertEqual(stat.S_IMODE(os.stat(state_dir).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(hook_py).st_mode), 0o700)

        # Backup created for pre-existing hooks.json
        backups = [f for f in os.listdir(self.codex_home) if f.startswith("hooks.json.bak.")]
        self.assertEqual(len(backups), 1)

        with open(hooks_path, encoding="utf-8") as fh:
            merged = json.load(fh)
        self.assertEqual(len(merged["hooks"]["PreToolUse"]), 2)
        self.assertEqual(merged["hooks"]["PreToolUse"][0]["matcher"], "Bash")
        self.assertEqual(merged["hooks"]["SessionEnd"][0]["hooks"][0]["timeout"], 3)
        for ev in ("SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop", "SessionEnd"):
            self.assertIn(ev, merged["hooks"])

        # Re-run must be idempotent (no duplicates, no extra backup)
        res2 = self.run_installer("--scripts-only")
        self.assertEqual(res2.returncode, 0, msg=res2.stderr)
        self.assertIn("unchanged", res2.stdout)
        with open(hooks_path, encoding="utf-8") as fh:
            merged2 = json.load(fh)
        self.assertEqual(merged, merged2)

        # Uninstall removes ONLY CodexStatus hooks and preserves user's PreToolUse hook
        res3 = self.run_installer("--uninstall", "--scripts-only")
        self.assertEqual(res3.returncode, 0, msg=res3.stderr)
        self.assertFalse(os.path.exists(state_dir))
        with open(hooks_path, encoding="utf-8") as fh:
            after = json.load(fh)
        self.assertEqual(after, existing)

    def test_invalid_hooks_json_aborts_before_copying_scripts(self):
        os.makedirs(self.codex_home, exist_ok=True)
        hooks_path = os.path.join(self.codex_home, "hooks.json")
        with open(hooks_path, "w", encoding="utf-8") as fh:
            fh.write("{invalid json")

        res = self.run_installer("--scripts-only")
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse(os.path.exists(os.path.join(self.codex_home, "codex-bar")))


if __name__ == "__main__":
    unittest.main()
