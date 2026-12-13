#!/usr/bin/env python3
"""
hook.py — records each Claude Code session's state on disk.

The script reads a JSON event from stdin and uses hook_event_name to update
<config dir>/claude-bar/sessions/<session_id>.json. The config directory comes
from CLAUDE_CONFIG_DIR and defaults to ~/.claude, so each account has its own
session files.

The hook always exits with code 0 and leaves permission decisions to Claude Code.

Events:
  SessionStart      -> registers the session (state=idle)
  UserPromptSubmit  -> state=working
  PermissionRequest -> state=waiting (fires when approval is requested)
  PermissionDenied  -> state=working (Claude Code continues after denial)
  PostToolUse       -> state=working (the tool ran)
  PostToolUseFailure -> state=working (the tool ran and failed)
  Notification      -> state=waiting (permission_prompt / agent_needs_input)
                       or idle (idle_prompt)
  Stop              -> state=done
  SessionEnd        -> removes the session file

PermissionRequest captures approval prompts as soon as they appear. Claude Code
checks for permission_prompt notifications every six seconds and only emits them
if there has been no keyboard input since the dialog opened. Short waits can
therefore go unnoticed. Notification also covers agent input, elicitation, and
older Claude Code versions.
"""

import json
import os
import sys
import time


def state_dir():
    """Return the state directory for this Claude Code account.

    Keeping state under CLAUDE_CONFIG_DIR isolates usage, debug logs, and
    uninstall operations by account. See Accounts.discover in ClaudeBarLocal.swift
    for how the app finds accounts.
    """
    cfg = os.environ.get("CLAUDE_CONFIG_DIR", "").strip() or "~/.claude"
    return os.path.join(os.path.expanduser(cfg), "claude-bar")


STATE_DIR = state_dir()
SESSIONS_DIR = os.path.join(STATE_DIR, "sessions")
DEBUG_FLAG = os.path.join(STATE_DIR, "DEBUG")
DEBUG_LOG = os.path.join(STATE_DIR, "debug.jsonl")

# Reserve the orange indicator for prompts that block work. An idle_prompt
# indicates inactivity, and Stop already marks a finished turn in green.
WAITING_TYPES = ("permission_prompt", "agent_needs_input", "elicitation_dialog")
IDLE_TYPES = ("idle_prompt",)
# These notifications leave the recorded session state as it is.
IGNORED_TYPES = ("auth_success", "agent_completed", "elicitation_complete",
                 "elicitation_response")


def atomic_write(path, payload):
    """Write JSON atomically using a temporary file created with mode 0600."""
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = "%s.tmp.%d" % (path, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    os.replace(tmp, path)


def debug_dump(raw):
    """Append raw stdin when this account's claude-bar/DEBUG file exists.

    The per-account flag keeps session contents in that account's debug log.
    A file works even when the hook does not inherit the shell environment.
    """
    try:
        if not os.path.exists(DEBUG_FLAG):
            return
        os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
        fd = os.open(DEBUG_LOG, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"src": "hook", "at": int(time.time()), "raw": raw}) + "\n")
    except Exception:
        pass


# These events can resolve a pending approval. PermissionRequest omits
# tool_use_id, so match by tool name to keep a concurrent call to a different
# tool from clearing the pending state.
RESOLVING_EVENTS = ("PostToolUse", "PostToolUseFailure")


def classify(event, data):
    """Return the state and label for the event."""
    if event == "SessionStart":
        return "idle", ""
    if event == "UserPromptSubmit":
        return "working", "processing"
    if event == "Stop":
        return "done", "finished"
    if event == "PermissionRequest":
        tool = str(data.get("tool_name") or "").strip()
        # Use the tool name because tool_input can contain the full command or
        # file contents, and this label appears in the menu bar.
        return "waiting", ("approve %s" % tool) if tool else "awaiting approval"
    if event == "PermissionDenied":
        return "working", "processing"
    if event == "Notification":
        return classify_notification(data)
    return None, ""


def classify_notification(data):
    """Classify by notification_type, falling back to the message."""
    ntype = str(data.get("notification_type") or "")
    msg = str(data.get("message") or "")
    if ntype:
        if ntype in WAITING_TYPES:
            return "waiting", msg or "needs you"
        if ntype in IDLE_TYPES:
            return "idle", msg or "idle"
        if ntype in IGNORED_TYPES:
            return None, ""
        # Leave the state unchanged for unrecognized notification types.
        return None, ""

    # Older Claude Code versions omit notification_type.
    low = msg.lower()
    if "permission" in low or "approve" in low or "permiss" in low:
        return "waiting", msg or "awaiting approval"
    if "waiting for your input" in low or "idle" in low:
        return "idle", msg or "idle"
    return "waiting", msg or "needs you"


def main():
    raw = sys.stdin.read()
    debug_dump(raw)
    try:
        data = json.loads(raw)
    except Exception:
        return 0

    event = data.get("hook_event_name") or ""
    session_id = data.get("session_id") or "unknown"
    cwd = data.get("cwd") or ""
    path = os.path.join(SESSIONS_DIR, "%s.json" % session_id)

    if event == "SessionEnd":
        try:
            os.remove(path)
        except OSError:
            pass
        return 0

    current = {}
    try:
        if os.path.exists(path):
            with open(path, encoding="utf-8") as fh:
                current = json.load(fh)
    except Exception:
        current = {}

    if event in RESOLVING_EVENTS:
        # PostToolUse fires for every tool call. Write only when the event
        # resolves a pending approval.
        if current.get("state") != "waiting":
            return 0
        pending = current.get("waiting_tool") or ""
        if pending and str(data.get("tool_name") or "") != pending:
            return 0
        state, label = "working", "processing"
    else:
        state, label = classify(event, data)
        if state is None:
            return 0

    if state == "waiting":
        current["waiting_tool"] = str(data.get("tool_name") or "")
    else:
        current.pop("waiting_tool", None)

    current.update({
        "session_id": session_id,
        "cwd": cwd,
        "project": os.path.basename(cwd.rstrip("/")) or cwd,
        "state": state,
        "label": label,
        "last_event": event,
        "updated_at": int(time.time()),
    })

    try:
        atomic_write(path, current)
    except Exception:
        pass

    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        sys.exit(0)
