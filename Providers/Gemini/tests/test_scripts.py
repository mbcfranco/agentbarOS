import base64
import hashlib
import importlib.util
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK_SCRIPT = os.path.join(REPO_ROOT, "scripts", "hook.py")
STATUSLINE_SCRIPT = os.path.join(REPO_ROOT, "scripts", "statusline.py")


class ScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        self.env = os.environ.copy()
        self.env["HOME"] = self.home
        os.makedirs(os.path.join(self.home, ".gemini"), exist_ok=True)
        with open(
            os.path.join(self.home, ".gemini", "google_accounts.json"),
            "w",
            encoding="utf-8",
        ) as fh:
            json.dump({"active": "alice@example.com", "old": ["bob@example.com"]}, fh)

    def tearDown(self):
        self.tmp.cleanup()

    def run_script(self, script, payload):
        raw = payload if isinstance(payload, str) else json.dumps(payload)
        proc = subprocess.run(
            [sys.executable, script],
            input=raw,
            text=True,
            capture_output=True,
            env=self.env,
            check=False,
        )
        return proc

    def test_statusline_persists_per_account_quota_and_session(self):
        payload = {
            "conversation_id": "conv-123",
            "conversation_title": "Refactor auth module",
            "cwd": "/tmp/my-app",
            "workspace": {"current_dir": "/tmp/my-app"},
            "model": {"id": "Gemini 4 Neon (High)", "display_name": "Gemini 4 Neon (High)"},
            "context_window": {"used_percentage": 24.6},
            "email": "alice@example.com",
            "plan_tier": "Pro",
            "agent_state": "working",
            "cost": {"total_usd": 0.42},
            "quota": {
                "gemini-5h": {
                    "remaining_fraction": 0.75,
                    "reset_time": "2026-12-13T18:00:00Z",
                    "reset_in_seconds": 3600,
                },
                "gemini-weekly": {
                    "remaining_fraction": 0.40,
                    "reset_time": "2026-12-18T00:00:00Z",
                    "reset_in_seconds": 400000,
                },
            },
        }
        proc = self.run_script(STATUSLINE_SCRIPT, payload)
        self.assertEqual(proc.returncode, 0)
        self.assertIn("@alice", proc.stdout)
        self.assertIn("25%", proc.stdout)
        self.assertIn("60%", proc.stdout)

        acc_hash = hashlib.sha256(b"alice@example.com").hexdigest()[:16]
        acc_path = os.path.join(
            self.home, ".gemini", "gemini-bar", "accounts", f"{acc_hash}.json"
        )
        self.assertTrue(os.path.exists(acc_path))
        self.assertEqual(os.stat(acc_path).st_mode & 0o777, 0o600)

        with open(acc_path, encoding="utf-8") as fh:
            acc = json.load(fh)
        self.assertEqual(acc["email"], "alice@example.com")
        self.assertEqual(acc["plan_tier"], "Pro")
        self.assertAlmostEqual(acc["groups"]["gemini"]["five_hour"]["used_pct"], 25.0)
        self.assertAlmostEqual(acc["groups"]["gemini"]["weekly"]["used_pct"], 60.0)

        sess_path = os.path.join(
            self.home, ".gemini", "gemini-bar", "sessions", "conv-123.json"
        )
        with open(sess_path, encoding="utf-8") as fh:
            sess = json.load(fh)
        self.assertEqual(sess["account"], "alice@example.com")
        self.assertEqual(sess["state"], "working")
        self.assertEqual(sess["context_pct"], 25)
        self.assertEqual(sess["title"], "Refactor auth module")

    def test_statusline_partial_quota_preserves_previous_buckets(self):
        first = {
            "email": "alice@example.com",
            "quota": {
                "gemini-5h": {"remaining_fraction": 0.8},
                "3p-weekly": {"remaining_fraction": 0.9},
            },
        }
        second = {
            "email": "alice@example.com",
            "quota": {"gemini-weekly": {"remaining_fraction": 0.5}},
        }
        self.assertEqual(self.run_script(STATUSLINE_SCRIPT, first).returncode, 0)
        self.assertEqual(self.run_script(STATUSLINE_SCRIPT, second).returncode, 0)

        acc_hash = hashlib.sha256(b"alice@example.com").hexdigest()[:16]
        acc_path = os.path.join(
            self.home, ".gemini", "gemini-bar", "accounts", f"{acc_hash}.json"
        )
        with open(acc_path, encoding="utf-8") as fh:
            acc = json.load(fh)
        self.assertAlmostEqual(acc["groups"]["gemini"]["five_hour"]["used_pct"], 20.0)
        self.assertAlmostEqual(acc["groups"]["gemini"]["weekly"]["used_pct"], 50.0)
        self.assertAlmostEqual(acc["groups"]["third_party"]["weekly"]["used_pct"], 10.0)

    def test_hook_lifecycle_and_safe_noop_outputs(self):
        base = {
            "conversationId": "sub-2",
            "rootConversationId": "root-1",
            "cwd": "/tmp/demo",
            "transcriptPath": f"{self.home}/.gemini/antigravity-cli/brain/sub-2/.system_generated/logs/transcript.jsonl",
            "modelName": "gemini-4-neon-high",
        }

        # PreToolUse for ask_question -> waiting + empty {} (never approves or blocks)
        p1 = self.run_script(
            HOOK_SCRIPT,
            {
                **base,
                "hookEventName": "PreToolUse",
                "toolCall": {
                    "id": "t1",
                    "name": "ask_question",
                    "args": {"questions": [{"question": "Secret prompt?"}]},
                },
            },
        )
        self.assertEqual(p1.returncode, 0)
        self.assertEqual(json.loads(p1.stdout), {})

        sess_path = os.path.join(
            self.home, ".gemini", "gemini-bar", "sessions", "root-1.json"
        )
        with open(sess_path, encoding="utf-8") as fh:
            sess = json.load(fh)
        self.assertEqual(sess["state"], "waiting")
        self.assertEqual(sess["account"], "alice@example.com")
        self.assertEqual(sess["surface"], "cli")
        self.assertNotIn("Secret prompt", sess["label"])

        # PostToolUse for unrelated tool does NOT clear ask_question wait
        p2 = self.run_script(
            HOOK_SCRIPT,
            {
                **base,
                "hookEventName": "PostToolUse",
                "toolCall": {"id": "t2", "name": "read_file", "args": {}},
            },
        )
        self.assertEqual(p2.returncode, 0)
        self.assertEqual(json.loads(p2.stdout), {})
        with open(sess_path, encoding="utf-8") as fh:
            self.assertEqual(json.load(fh)["state"], "waiting")

        # PostToolUse for ask_question clears wait -> working
        p3 = self.run_script(
            HOOK_SCRIPT,
            {
                **base,
                "hookEventName": "PostToolUse",
                "toolCall": {"id": "t1", "name": "ask_question", "args": {}},
            },
        )
        self.assertEqual(p3.returncode, 0)
        with open(sess_path, encoding="utf-8") as fh:
            self.assertEqual(json.load(fh)["state"], "working")

        # Stop -> done + allow
        p4 = self.run_script(
            HOOK_SCRIPT,
            {
                **base,
                "hookEventName": "Stop",
                "fullyIdle": True,
                "terminationReason": "NO_TOOL_CALL",
            },
        )
        self.assertEqual(p4.returncode, 0)
        self.assertEqual(json.loads(p4.stdout), {"decision": "allow"})
        with open(sess_path, encoding="utf-8") as fh:
            self.assertEqual(json.load(fh)["state"], "done")

        # Both subagent and root IDs are mapped to alice@example.com
        map_path = os.path.join(
            self.home, ".gemini", "gemini-bar", "session-accounts.json"
        )
        with open(map_path, encoding="utf-8") as fh:
            mapping = json.load(fh)
        self.assertEqual(mapping["root-1"]["email"], "alice@example.com")
        self.assertEqual(mapping["sub-2"]["email"], "alice@example.com")

    def test_malformed_json_never_crashes(self):
        self.assertEqual(self.run_script(HOOK_SCRIPT, "{bad json").returncode, 0)
        self.assertEqual(self.run_script(STATUSLINE_SCRIPT, "{bad json").returncode, 0)

    def test_path_traversal_session_id_stays_inside_sessions_dir(self):
        payload = {
            "hookEventName": "PreInvocation",
            "conversationId": "../../etc/passwd",
            "rootConversationId": "../../../tmp/escape",
            "cwd": "/tmp/demo",
        }
        proc = self.run_script(HOOK_SCRIPT, payload)
        self.assertEqual(proc.returncode, 0)
        sessions_dir = os.path.join(self.home, ".gemini", "gemini-bar", "sessions")
        files = os.listdir(sessions_dir)
        self.assertEqual(len(files), 1)
        self.assertNotIn("..", files[0])
        self.assertNotIn("/", files[0])

    def test_statusline_handles_non_finite_and_invalid_numeric_fields(self):
        raw = json.dumps(
            {
                "conversation_id": "conv-nan",
                "email": "alice@example.com",
                "context_window": {"used_percentage": "N/A"},
                "cost": {"total_usd": -5.0},
                "quota": {
                    "gemini-5h": {"remaining_fraction": "NaN"},
                    "gemini-weekly": {"remaining_fraction": 0.5},
                },
            }
        )
        proc = self.run_script(STATUSLINE_SCRIPT, raw)
        self.assertEqual(proc.returncode, 0)
        self.assertIn("50%", proc.stdout)

        sess_path = os.path.join(
            self.home, ".gemini", "gemini-bar", "sessions", "conv-nan.json"
        )
        with open(sess_path, encoding="utf-8") as fh:
            sess = json.load(fh)
        self.assertNotIn("context_pct", sess)
        self.assertNotIn("session_cost_usd", sess)

    def test_statusline_strips_ansi_control_chars_from_email_output(self):
        payload = {
            "email": "alice\x1b]0;pwn\x07@example.com",
            "quota": {"gemini-5h": {"remaining_fraction": 0.5}},
        }
        proc = self.run_script(STATUSLINE_SCRIPT, payload)
        self.assertEqual(proc.returncode, 0)
        self.assertNotIn("\x07", proc.stdout)
        self.assertNotIn("\x1b]", proc.stdout)

    def test_debug_dump_refuses_symlink_target(self):
        state_dir = os.path.join(self.home, ".gemini", "gemini-bar")
        os.makedirs(state_dir, mode=0o700, exist_ok=True)
        with open(os.path.join(state_dir, "DEBUG"), "w", encoding="utf-8") as fh:
            fh.write("")
        victim = os.path.join(self.home, "victim.txt")
        with open(victim, "w", encoding="utf-8") as fh:
            fh.write("untouched")
        os.symlink(victim, os.path.join(state_dir, "debug.jsonl"))

        proc = self.run_script(
            HOOK_SCRIPT, {"hookEventName": "SessionStart", "conversationId": "c1"}
        )
        self.assertEqual(proc.returncode, 0)
        with open(victim, encoding="utf-8") as fh:
            self.assertEqual(fh.read(), "untouched")

    def test_hook_reads_email_from_sqlite_vscdb_with_special_path_and_nested_base64(self):
        spec = importlib.util.spec_from_file_location("hook_mod", HOOK_SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        # Path intentionally contains '#' and '?' to verify SQLite URI percent-encoding
        db_dir = os.path.join(self.home, "dir#1?v=2")
        os.makedirs(db_dir, exist_ok=True)
        db_path = os.path.join(db_dir, "state.vscdb")

        inner_payload = b"\x08\x01\x12\x14ide.user@example.com\x1a\x28padding-to-exceed-sixty-bytes-threshold-0123456789"
        inner_b64 = base64.b64encode(inner_payload)
        outer_b64 = base64.b64encode(b"envelope:" + inner_b64).decode("ascii")
        decoy_b64 = base64.b64encode(b"decoy.secret@example.com").decode("ascii")

        conn = sqlite3.connect(db_path)
        conn.execute("CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT)")
        conn.execute(
            "INSERT INTO ItemTable (key, value) VALUES (?, ?)",
            ("antigravityUnifiedStateSync.userStatus", outer_b64),
        )
        conn.execute(
            "INSERT INTO ItemTable (key, value) VALUES (?, ?)",
            ("antigravityUnifiedStateSync.oauthToken", decoy_b64),
        )
        conn.commit()
        conn.close()

        self.assertEqual(mod.read_email_from_vscdb(db_path), "ide.user@example.com")

        # Corrupt database must return empty string safely without raising
        corrupt_path = os.path.join(db_dir, "corrupt.vscdb")
        with open(corrupt_path, "wb") as fh:
            fh.write(b"not a valid sqlite database")
        self.assertEqual(mod.read_email_from_vscdb(corrupt_path), "")

    def test_session_accounts_pruned_at_2000_limit_in_both_scripts(self):
        state_dir = os.path.join(self.home, ".gemini", "gemini-bar")
        os.makedirs(state_dir, mode=0o700, exist_ok=True)
        map_path = os.path.join(state_dir, "session-accounts.json")

        initial = {
            f"conv-{i}": {"email": "alice@example.com", "surface": "cli", "updated_at": i}
            for i in range(2005)
        }
        with open(map_path, "w", encoding="utf-8") as fh:
            json.dump(initial, fh)

        # statusline.py must prune to 2,000 most recent entries
        p1 = self.run_script(
            STATUSLINE_SCRIPT,
            {"conversation_id": "conv-newest-sl", "email": "alice@example.com"},
        )
        self.assertEqual(p1.returncode, 0)
        with open(map_path, encoding="utf-8") as fh:
            after_sl = json.load(fh)
        self.assertEqual(len(after_sl), 2000)
        self.assertIn("conv-newest-sl", after_sl)
        self.assertNotIn("conv-0", after_sl)

        # Re-seed >2000 entries and verify hook.py also prunes cleanly
        initial["conv-2005"] = {"email": "alice@example.com", "surface": "cli", "updated_at": 2005}
        with open(map_path, "w", encoding="utf-8") as fh:
            json.dump(initial, fh)
        p2 = self.run_script(
            HOOK_SCRIPT,
            {"hookEventName": "SessionStart", "conversationId": "conv-newest-hk"},
        )
        self.assertEqual(p2.returncode, 0)
        with open(map_path, encoding="utf-8") as fh:
            after_hk = json.load(fh)
        self.assertEqual(len(after_hk), 2000)
        self.assertIn("conv-newest-hk", after_hk)
        self.assertNotIn("conv-0", after_hk)

    def test_oversized_stdin_payload_exits_cleanly(self):
        huge = "{" + (" " * (4 * 1024 * 1024 + 64)) + "}"
        proc = self.run_script(STATUSLINE_SCRIPT, huge)
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(proc.stdout, "")


if __name__ == "__main__":
    unittest.main()
