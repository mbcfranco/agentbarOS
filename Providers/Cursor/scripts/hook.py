#!/usr/bin/env python3
"""
hook.py: passive Cursor agent session tracker for agentbarOS.

Registered in the user-level ~/.cursor/hooks.json (see setup.py) for these
informational events only:
  - sessionStart          a conversation was created
  - beforeSubmitPrompt    the user sent a prompt: the agent is working
  - postToolUse           a tool finished (newer Cursor versions)
  - afterShellExecution   a shell command finished (older and newer versions)
  - afterFileEdit         the agent edited a file
  - afterAgentResponse    the agent wrote a reply
  - stop                  the agent loop ended (completed / aborted / error)
  - sessionEnd            the conversation ended

Cursor passes the event on stdin as `hook_event_name`; setup.py also passes it
as the first argument, so even a payload we cannot parse still gets the right
neutral answer.

Safety invariants:
  - Never blocks, approves, denies or steers anything. No permission hooks
    (beforeShellExecution, beforeMCPExecution, beforeReadFile, preToolUse,
    subagentStart) are ever registered: for those an answer Cursor cannot read
    blocks the action, and "allow" could skip the user's own approval.
  - stdout is always the neutral answer: {"continue": true} for
    beforeSubmitPrompt, {} for everything else (no followup_message, which
    Cursor would auto-submit as a new prompt). Exit code is always 0.
  - Stores state metadata only: session id, workspace folder, state, a short
    fixed label, timestamps, event name, model name. Never the prompt, the
    agent's text, commands, command output, edited file paths or edits, the
    user's e-mail, or the transcript path.
  - No network, no tokens, no reading of Cursor's own files.
"""

import json
import os
import re
import sys
import time

STATE_DIR = os.path.join(os.path.expanduser("~"), ".cursor", "cursor-bar")
SESSIONS_DIR = os.path.join(STATE_DIR, "sessions")

MAX_STDIN_BYTES = 16 * 1024 * 1024  # 16 MiB cap against giant payloads
SAFE_ID_RE = re.compile(r"[^A-Za-z0-9._-]")
SAFE_MODEL_RE = re.compile(r"[^A-Za-z0-9 ._:/()+-]")

# A "working" session is rewritten at most this often by tool events, so a busy
# agent does not hammer the disk while the panel still sees it as alive.
HEARTBEAT_SECONDS = 20

TOOL_EVENTS = ("postToolUse", "afterShellExecution", "afterFileEdit", "afterMCPExecution")
KNOWN_EVENTS = (
    "sessionStart",
    "beforeSubmitPrompt",
    "afterAgentResponse",
    "stop",
    "sessionEnd",
) + TOOL_EVENTS


def neutral_response(event):
    """The answer that leaves Cursor's behavior exactly as it would be without us."""
    if event == "beforeSubmitPrompt":
        return {"continue": True}
    return {}


def sanitize_id(raw_id):
    cleaned = SAFE_ID_RE.sub("_", str(raw_id or "")).strip("._")
    return cleaned[:128] if cleaned else ""


def clean_model(raw):
    if not isinstance(raw, str):
        return ""
    return SAFE_MODEL_RE.sub("", raw).strip()[:64]


def atomic_write(path, payload):
    """Write JSON atomically with 0600 permissions inside a 0700 directory."""
    parent = os.path.dirname(path)
    os.makedirs(parent, mode=0o700, exist_ok=True)
    try:
        os.chmod(parent, 0o700)
    except OSError:
        pass
    tmp = "%s.tmp.%d.%s" % (path, os.getpid(), os.urandom(6).hex())
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(tmp, flags, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, ensure_ascii=False)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    os.replace(tmp, path)


def read_json(path):
    try:
        if os.path.islink(path):
            return {}
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def workspace_dir(data):
    """First workspace root, else Cursor's project dir env var, else the tool cwd."""
    roots = data.get("workspace_roots")
    if isinstance(roots, list):
        for root in roots:
            if isinstance(root, str) and root.strip():
                return root.strip()
    env_dir = os.environ.get("CURSOR_PROJECT_DIR") or ""
    if env_dir.strip():
        return env_dir.strip()
    cwd = data.get("cwd")
    return cwd.strip() if isinstance(cwd, str) else ""


def classify(event, data, current, now):
    """Return (state, label) to write, or None to leave the session file alone."""
    cur_state = str(current.get("state") or "")
    generation = sanitize_id(data.get("generation_id"))
    finished_generation = sanitize_id(current.get("finished_generation"))

    # Fire-and-forget events can arrive after `stop` of the same turn; they
    # must never turn a finished turn back into "working".
    late = bool(
        cur_state in ("done", "waiting")
        and finished_generation
        and generation
        and generation == finished_generation
    )

    if event == "sessionStart":
        # sessionStart is not awaited by Cursor, so it can land after
        # beforeSubmitPrompt: only create the session, never downgrade it.
        return None if current else ("idle", "")
    if event == "beforeSubmitPrompt":
        return "working", "thinking"
    if event in TOOL_EVENTS or event == "afterAgentResponse":
        if late:
            return None
        label = "responding" if event == "afterAgentResponse" else "running tools"
        if cur_state == "working" and current.get("label") == label:
            try:
                age = now - int(current.get("updated_at") or 0)
            except (TypeError, ValueError):
                age = HEARTBEAT_SECONDS
            if age < HEARTBEAT_SECONDS:
                return None
        return "working", label
    if event == "stop":
        status = str(data.get("status") or "completed")
        if status == "error":
            return "waiting", "error"
        if status == "aborted":
            return "done", "stopped"
        return "done", "finished"
    if event == "sessionEnd":
        if cur_state in ("working", "waiting"):
            return "idle", ""
        return None
    return None


def record(event, data):
    session_id = str(data.get("conversation_id") or data.get("session_id") or "")
    key = sanitize_id(session_id)
    if not key:
        return
    path = os.path.join(SESSIONS_DIR, "%s.json" % key)
    current = read_json(path)
    now = int(time.time())

    result = classify(event, data, current, now)
    if result is None:
        return
    state, label = result

    cwd = workspace_dir(data) or str(current.get("cwd") or "")
    project = os.path.basename(cwd.rstrip("/")) or cwd
    out = {
        "session_id": session_id,
        "cwd": cwd,
        "project": project,
        "state": state,
        "label": label,
        "last_event": event,
        "updated_at": now,
    }
    raw_model = clean_model(data.get("model"))
    prev_model = clean_model(current.get("model"))
    if raw_model and raw_model.lower() != "default":
        model = raw_model
    elif prev_model and prev_model.lower() != "default":
        model = prev_model
    else:
        model = ""
    if model:
        out["model"] = model
    generation = sanitize_id(data.get("generation_id"))
    if event == "stop" and generation:
        out["finished_generation"] = generation
    elif event != "beforeSubmitPrompt" and current.get("finished_generation"):
        out["finished_generation"] = sanitize_id(current.get("finished_generation"))
    atomic_write(path, out)


def main(argv):
    arg_event = argv[1] if len(argv) > 1 else ""
    event = arg_event
    try:
        raw = sys.stdin.buffer.read(MAX_STDIN_BYTES + 1)
        if len(raw) <= MAX_STDIN_BYTES and raw.strip():
            data = json.loads(raw.decode("utf-8", errors="replace"))
            if isinstance(data, dict):
                event = str(data.get("hook_event_name") or arg_event)
                if event in KNOWN_EVENTS:
                    record(event, data)
    except Exception:
        pass
    # The answer follows the event Cursor registered us for (argv) when given.
    sys.stdout.write(json.dumps(neutral_response(arg_event or event)) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    try:
        main(sys.argv)
    except Exception:
        try:
            fallback = sys.argv[1] if len(sys.argv) > 1 else ""
            sys.stdout.write(json.dumps(neutral_response(fallback)) + "\n")
            sys.stdout.flush()
        except Exception:
            pass
    sys.exit(0)
