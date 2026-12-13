"""Isolated unit tests for scripts/hook.py (zero writes to real ~/.codex)."""

import json
import os
import sqlite3
import stat
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK_SCRIPT = os.path.join(REPO_ROOT, "scripts", "hook.py")


class HookScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.codex_home = os.path.join(self.tmp.name, ".codex")
        self.state_dir = os.path.join(self.codex_home, "codex-bar")
        os.makedirs(self.state_dir, mode=0o700, exist_ok=True)
        self.env = dict(os.environ, HOME=self.tmp.name, CODEX_HOME=self.codex_home)

    def tearDown(self):
        self.tmp.cleanup()

    def run_hook(self, payload):
        raw = payload if isinstance(payload, str) else json.dumps(payload)
        proc = subprocess.run(
            [sys.executable, HOOK_SCRIPT],
            input=raw,
            text=True,
            capture_output=True,
            env=self.env,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertEqual(json.loads(proc.stdout.strip()), {})
        return proc

    def read_session(self, session_key):
        path = os.path.join(self.state_dir, "sessions", f"{session_key}.json")
        with open(path, encoding="utf-8") as fh:
            return json.load(fh), path

    def test_full_lifecycle_transitions_and_permissions(self):
        base = {
            "session_id": "sess-001",
            "cwd": "/tmp/demo-project",
            "model": "gpt-5.3-codex",
        }
        self.run_hook({**base, "hook_event_name": "SessionStart"})
        s, path = self.read_session("sess-001")
        self.assertEqual(s["state"], "idle")
        self.assertEqual(s["project"], "demo-project")
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode), 0o700)

        self.run_hook({**base, "hook_event_name": "UserPromptSubmit"})
        s, _ = self.read_session("sess-001")
        self.assertEqual(s["state"], "working")
        self.assertEqual(s["label"], "thinking")

        self.run_hook({
            **base,
            "hook_event_name": "PreToolUse",
            "tool_name": "Bash",
            "tool_input": {"command": "echo SUPER_SECRET_TOKEN_XYZ"},
        })
        s, _ = self.read_session("sess-001")
        self.assertEqual(s["state"], "working")
        self.assertEqual(s["label"], "running Bash")
        self.assertNotIn("SUPER_SECRET_TOKEN_XYZ", json.dumps(s))

        self.run_hook({
            **base,
            "hook_event_name": "PermissionRequest",
            "tool_name": "Bash",
        })
        s, _ = self.read_session("sess-001")
        self.assertEqual(s["state"], "waiting")
        self.assertEqual(s["label"], "needs approval")
        self.assertEqual(s["waiting_tool"], "Bash")

        self.run_hook({
            **base,
            "hook_event_name": "PostToolUse",
            "tool_name": "Bash",
        })
        s, _ = self.read_session("sess-001")
        self.assertEqual(s["state"], "working")
        self.assertEqual(s["label"], "processing")
        self.assertNotIn("waiting_tool", s)

        self.run_hook({**base, "hook_event_name": "Stop"})
        s, _ = self.read_session("sess-001")
        self.assertEqual(s["state"], "done")
        self.assertEqual(s["label"], "finished")

        self.run_hook({**base, "hook_event_name": "SessionEnd"})
        s, _ = self.read_session("sess-001")
        self.assertEqual(s["state"], "idle")

    def test_interactive_tool_marks_waiting_and_unrelated_post_tool_keeps_waiting(self):
        base = {"session_id": "sess-wait", "cwd": "/tmp/p"}
        self.run_hook({**base, "hook_event_name": "PreToolUse", "tool_name": "request_user_input"})
        s, _ = self.read_session("sess-wait")
        self.assertEqual(s["state"], "waiting")
        self.assertEqual(s["label"], "needs input")

        # Unrelated parallel tool finishing must not clear the pending user prompt.
        self.run_hook({**base, "hook_event_name": "PostToolUse", "tool_name": "Read"})
        s, _ = self.read_session("sess-wait")
        self.assertEqual(s["state"], "waiting")

        # Completing the waiting tool resumes working.
        self.run_hook({**base, "hook_event_name": "PostToolUse", "tool_name": "request_user_input"})
        s, _ = self.read_session("sess-wait")
        self.assertEqual(s["state"], "working")

    def test_sqlite_thread_lookup_and_account_id_attribution(self):
        db_path = os.path.join(self.codex_home, "state_5.sqlite")
        conn = sqlite3.connect(db_path)
        conn.execute(
            "CREATE TABLE threads (id TEXT PRIMARY KEY, source TEXT, creator_account_id TEXT, name TEXT, title TEXT)"
        )
        conn.execute(
            "INSERT INTO threads VALUES (?, ?, ?, ?, ?)",
            ("thread-ide-1", "vscode", "acct-uuid-42", "", "Refactor Auth"),
        )
        conn.commit()
        conn.close()

        with open(os.path.join(self.state_dir, "account-ids.json"), "w", encoding="utf-8") as fh:
            json.dump({"acct-uuid-42": "dev@example.com"}, fh)

        self.run_hook({
            "hook_event_name": "UserPromptSubmit",
            "session_id": "thread-ide-1",
            "cwd": "/tmp/app",
        })
        s, _ = self.read_session("thread-ide-1")
        self.assertEqual(s["surface"], "ide")
        self.assertEqual(s["account"], "dev@example.com")
        self.assertEqual(s["title"], "Refactor Auth")

        with open(os.path.join(self.state_dir, "session-accounts.json"), encoding="utf-8") as fh:
            sa = json.load(fh)
        self.assertEqual(sa["thread-ide-1"]["email"], "dev@example.com")
        self.assertEqual(sa["thread-ide-1"]["surface"], "ide")

    def test_path_traversal_sanitization_and_malformed_json(self):
        self.run_hook({
            "hook_event_name": "SessionStart",
            "session_id": "../../etc/passwd",
            "cwd": "/tmp/x",
        })
        sessions_dir = os.path.join(self.state_dir, "sessions")
        files = os.listdir(sessions_dir)
        self.assertEqual(len(files), 1)
        self.assertNotIn("..", files[0])

        # Malformed / empty / non-dict JSON must exit 0 with {}.
        self.run_hook("not-json{")
        self.run_hook("")
        self.run_hook("[1, 2, 3]")


if __name__ == "__main__":
    unittest.main()
