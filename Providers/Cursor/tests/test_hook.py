import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import unittest

PROVIDER_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK = os.path.join(PROVIDER_ROOT, "scripts", "hook.py")

CONV = "0f3c2a9e-1111-4222-8333-444455556666"
SECRET_PROMPT = "please refactor secret-prompt-text-123"
SECRET_COMMAND = "rm -rf /tmp/secret-command-456"
SECRET_FILE = "/tmp/example-project/secret-file-789.py"
SECRET_REPLY = "Here is secret-reply-text-000"
EMAIL = "someone@example.com"


def payload(event, **extra):
    data = {
        "hook_event_name": event,
        "conversation_id": CONV,
        "generation_id": "gen-1",
        "model": "example-model",
        "cursor_version": "9.9.9",
        "workspace_roots": ["/tmp/example-project"],
        "user_email": EMAIL,
        "transcript_path": "/tmp/example-transcripts/secret-transcript.jsonl",
    }
    data.update(extra)
    return data


class HookTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        self.env = dict(os.environ)
        self.env["HOME"] = self.home
        self.env.pop("CURSOR_PROJECT_DIR", None)
        self.sessions = os.path.join(self.home, ".cursor", "cursor-bar", "sessions")

    def tearDown(self):
        self.tmp.cleanup()

    def run_hook(self, data, arg=None):
        raw = data if isinstance(data, (str, bytes)) else json.dumps(data)
        if isinstance(raw, str):
            raw = raw.encode("utf-8")
        argv = [sys.executable, HOOK] + ([arg] if arg else [])
        proc = subprocess.run(argv, input=raw, capture_output=True, env=self.env, check=False, timeout=20)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stderr, b"")
        lines = proc.stdout.decode().strip().splitlines()
        self.assertEqual(len(lines), 1, proc.stdout)
        return json.loads(lines[0])

    def session(self, conv=CONV):
        with open(os.path.join(self.sessions, "%s.json" % conv), encoding="utf-8") as fh:
            return json.load(fh)

    def all_bytes(self):
        out = b""
        for root, _, files in os.walk(os.path.join(self.home, ".cursor")):
            for name in files:
                with open(os.path.join(root, name), "rb") as fh:
                    out += fh.read()
        return out

    # Required stdout per event

    def test_before_submit_prompt_answers_continue_true(self):
        out = self.run_hook(payload("beforeSubmitPrompt", prompt=SECRET_PROMPT), "beforeSubmitPrompt")
        self.assertEqual(out, {"continue": True})

    def test_other_events_answer_empty_object(self):
        for event in ("sessionStart", "postToolUse", "afterShellExecution", "afterFileEdit",
                      "afterAgentResponse", "stop", "sessionEnd"):
            out = self.run_hook(payload(event), event)
            self.assertEqual(out, {}, event)

    def test_stop_never_sends_followup_message(self):
        for status in ("completed", "aborted", "error", None):
            out = self.run_hook(payload("stop", status=status, loop_count=0), "stop")
            self.assertNotIn("followup_message", out)

    # Event -> state

    def test_event_states(self):
        self.run_hook(payload("sessionStart", session_id=CONV), "sessionStart")
        self.assertEqual(self.session()["state"], "idle")

        self.run_hook(payload("beforeSubmitPrompt", prompt=SECRET_PROMPT), "beforeSubmitPrompt")
        s = self.session()
        self.assertEqual((s["state"], s["label"]), ("working", "thinking"))
        self.assertEqual(s["session_id"], CONV)
        self.assertEqual(s["cwd"], "/tmp/example-project")
        self.assertEqual(s["project"], "example-project")
        self.assertEqual(s["last_event"], "beforeSubmitPrompt")
        self.assertIsInstance(s["updated_at"], int)
        self.assertEqual(s["model"], "example-model")

        self.run_hook(payload("postToolUse", tool_name="Shell", tool_input={"command": SECRET_COMMAND},
                              tool_output="secret output"), "postToolUse")
        s = self.session()
        self.assertEqual((s["state"], s["label"]), ("working", "running tools"))

        self.run_hook(payload("afterAgentResponse", text=SECRET_REPLY), "afterAgentResponse")
        self.assertEqual(self.session()["label"], "responding")

        self.run_hook(payload("stop", status="completed", loop_count=0), "stop")
        s = self.session()
        self.assertEqual((s["state"], s["label"]), ("done", "finished"))

    def test_stop_statuses(self):
        cases = {"completed": ("done", "finished"), "aborted": ("done", "stopped"),
                 "error": ("waiting", "error")}
        for status, expected in cases.items():
            self.run_hook(payload("beforeSubmitPrompt"), "beforeSubmitPrompt")
            self.run_hook(payload("stop", status=status), "stop")
            s = self.session()
            self.assertEqual((s["state"], s["label"]), expected, status)

    def test_session_start_never_downgrades_a_working_session(self):
        self.run_hook(payload("beforeSubmitPrompt"), "beforeSubmitPrompt")
        self.run_hook(payload("sessionStart", session_id=CONV), "sessionStart")
        self.assertEqual(self.session()["state"], "working")

    def test_late_events_of_a_finished_turn_keep_it_done(self):
        self.run_hook(payload("beforeSubmitPrompt", generation_id="gen-7"), "beforeSubmitPrompt")
        self.run_hook(payload("stop", generation_id="gen-7", status="completed"), "stop")
        self.run_hook(payload("afterAgentResponse", generation_id="gen-7", text="x"), "afterAgentResponse")
        self.run_hook(payload("afterFileEdit", generation_id="gen-7", file_path=SECRET_FILE), "afterFileEdit")
        self.assertEqual(self.session()["state"], "done")
        # The next prompt starts a new turn.
        self.run_hook(payload("beforeSubmitPrompt", generation_id="gen-8"), "beforeSubmitPrompt")
        self.assertEqual(self.session()["state"], "working")
        self.assertNotIn("finished_generation", self.session())

    def test_session_end(self):
        self.run_hook(payload("beforeSubmitPrompt"), "beforeSubmitPrompt")
        self.run_hook(payload("sessionEnd", session_id=CONV, reason="closed"), "sessionEnd")
        self.assertEqual(self.session()["state"], "idle")
        # A finished session stays as it was.
        self.run_hook(payload("beforeSubmitPrompt", generation_id="g2"), "beforeSubmitPrompt")
        self.run_hook(payload("stop", generation_id="g2", status="completed"), "stop")
        self.run_hook(payload("sessionEnd", session_id=CONV), "sessionEnd")
        self.assertEqual(self.session()["state"], "done")

    def test_tool_events_do_not_rewrite_a_fresh_working_session(self):
        self.run_hook(payload("postToolUse"), "postToolUse")
        first = self.session()["updated_at"]
        path = os.path.join(self.sessions, "%s.json" % CONV)
        before = os.stat(path).st_mtime_ns
        time.sleep(0.05)
        self.run_hook(payload("afterShellExecution", command=SECRET_COMMAND, output="o"), "afterShellExecution")
        self.assertEqual(os.stat(path).st_mtime_ns, before)
        self.assertEqual(self.session()["updated_at"], first)

    def test_workspace_falls_back_to_env_then_cwd(self):
        self.env["CURSOR_PROJECT_DIR"] = "/tmp/env-project"
        self.run_hook(payload("beforeSubmitPrompt", workspace_roots=[]), "beforeSubmitPrompt")
        self.assertEqual(self.session()["project"], "env-project")
        self.env.pop("CURSOR_PROJECT_DIR")
        self.run_hook(payload("beforeSubmitPrompt", conversation_id="c2", workspace_roots=None,
                              cwd="/tmp/cwd-project"), "beforeSubmitPrompt")
        self.assertEqual(self.session("c2")["project"], "cwd-project")

    def test_session_id_is_sanitized_into_the_file_name(self):
        self.run_hook(payload("beforeSubmitPrompt", conversation_id="../../evil/id"), "beforeSubmitPrompt")
        names = os.listdir(self.sessions)
        self.assertEqual(names, ["evil_id.json"])

    # Privacy and file safety

    def test_no_content_is_stored(self):
        self.run_hook(payload("sessionStart", session_id=CONV, composer_mode="agent"), "sessionStart")
        self.run_hook(payload("beforeSubmitPrompt", prompt=SECRET_PROMPT,
                              attachments=[{"type": "file", "file_path": SECRET_FILE}]), "beforeSubmitPrompt")
        self.run_hook(payload("postToolUse", tool_name="Shell", tool_input={"command": SECRET_COMMAND},
                              tool_output="secret-output-111", cwd="/tmp/example-project"), "postToolUse")
        self.run_hook(payload("afterShellExecution", command=SECRET_COMMAND, output="secret-output-111",
                              generation_id="g3"), "afterShellExecution")
        self.run_hook(payload("afterFileEdit", file_path=SECRET_FILE,
                              edits=[{"old_string": "a", "new_string": "secret-edit-222"}],
                              generation_id="g4"), "afterFileEdit")
        self.run_hook(payload("afterAgentResponse", text=SECRET_REPLY, generation_id="g5"), "afterAgentResponse")
        self.run_hook(payload("stop", status="completed"), "stop")
        self.run_hook(payload("sessionEnd", session_id=CONV, error_message="secret-error-333"), "sessionEnd")
        blob = self.all_bytes()
        self.assertTrue(blob)
        for secret in (SECRET_PROMPT, SECRET_COMMAND, SECRET_FILE, "secret-file", SECRET_REPLY,
                       "secret-output-111", "secret-edit-222", "secret-error-333", EMAIL,
                       "secret-transcript", "9.9.9"):
            self.assertNotIn(secret.encode(), blob, secret)
        allowed = {"session_id", "cwd", "project", "state", "label", "last_event", "updated_at",
                   "model", "title", "finished_generation"}
        self.assertLessEqual(set(self.session().keys()), allowed)

    def test_permissions(self):
        self.run_hook(payload("beforeSubmitPrompt"), "beforeSubmitPrompt")
        path = os.path.join(self.sessions, "%s.json" % CONV)
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(self.sessions).st_mode), 0o700)
        leftovers = [n for n in os.listdir(self.sessions) if ".tmp." in n]
        self.assertEqual(leftovers, [])

    # Malformed input is still safe

    def test_malformed_input_is_safe(self):
        cases = [b"", b"not json", b"[1,2,3]", b"null", b"\xff\xfe\x00garbage",
                 json.dumps({"hook_event_name": "beforeSubmitPrompt"}).encode(),
                 json.dumps({"hook_event_name": "stop", "conversation_id": 42,
                             "workspace_roots": "nope", "status": ["x"]}).encode()]
        for raw in cases:
            self.assertEqual(self.run_hook(raw, "beforeSubmitPrompt"), {"continue": True}, raw)
            self.assertEqual(self.run_hook(raw, "stop"), {}, raw)
            self.assertEqual(self.run_hook(raw), {} if b"beforeSubmitPrompt" not in raw else {"continue": True}, raw)

    def test_unwritable_state_dir_is_safe(self):
        cursor = os.path.join(self.home, ".cursor")
        os.makedirs(cursor)
        with open(os.path.join(cursor, "cursor-bar"), "w") as fh:  # a file where the dir should be
            fh.write("x")
        self.assertEqual(self.run_hook(payload("beforeSubmitPrompt"), "beforeSubmitPrompt"), {"continue": True})
        self.assertEqual(self.run_hook(payload("stop"), "stop"), {})

    def test_corrupt_session_file_is_replaced(self):
        os.makedirs(self.sessions)
        with open(os.path.join(self.sessions, "%s.json" % CONV), "w") as fh:
            fh.write("{broken")
        self.run_hook(payload("beforeSubmitPrompt"), "beforeSubmitPrompt")
        self.assertEqual(self.session()["state"], "working")

    def test_unknown_event_writes_nothing(self):
        self.assertEqual(self.run_hook(payload("beforeShellExecution", command=SECRET_COMMAND)), {})
        self.assertFalse(os.path.exists(self.sessions))

    def test_default_model_placeholder_is_ignored(self):
        self.run_hook(payload("sessionStart", session_id=CONV, model="default"), "sessionStart")
        self.assertNotIn("model", self.session())
        self.run_hook(payload("beforeSubmitPrompt", model="grok-4.7"), "beforeSubmitPrompt")
        self.assertEqual(self.session()["model"], "grok-4.7")
        self.run_hook(payload("stop", status="completed", model="default"), "stop")
        self.assertEqual(self.session()["model"], "grok-4.7")


if __name__ == "__main__":
    unittest.main()
