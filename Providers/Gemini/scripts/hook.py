#!/usr/bin/env python3
"""
hook.py — passive Antigravity session & account tracker for GeminiStatus.

Handles global hook events configured in ~/.gemini/config/hooks.json across
Antigravity CLI, Antigravity IDE, and Antigravity App:
  - SessionStart
  - PreInvocation
  - PostInvocation
  - PreToolUse
  - PostToolUse
  - Stop

Security & safety invariants:
  - Never blocks, auto-approves, denies, or injects steps.
  - Never reads OAuth tokens, Keychain items, or oauth_creds.json.
  - Only reads non-secret active-account metadata (google_accounts.json and the
    userStatus key in read-only SQLite state.vscdb, never oauthToken).
  - Always exits 0 with a valid no-op JSON response on stdout so a broken hook
    can never interrupt an Antigravity session.
"""

import base64
import json
import os
import re
import sqlite3
import sys
import time

STATE_DIR = os.path.expanduser("~/.gemini/gemini-bar")
SESSIONS_DIR = os.path.join(STATE_DIR, "sessions")
SESSION_ACCOUNTS_FILE = os.path.join(STATE_DIR, "session-accounts.json")
SURFACE_CACHE_FILE = os.path.join(STATE_DIR, "surface-cache.json")
DEBUG_FLAG = os.path.join(STATE_DIR, "DEBUG")
DEBUG_LOG = os.path.join(STATE_DIR, "debug.jsonl")

GOOGLE_ACCOUNTS_FILE = os.path.expanduser("~/.gemini/google_accounts.json")
IDE_STATE_DB = os.path.expanduser(
    "~/Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb"
)
APP_STATE_DB = os.path.expanduser(
    "~/Library/Application Support/Antigravity/User/globalStorage/state.vscdb"
)

SURFACE_CACHE_TTL = 15  # seconds
MAX_STDIN_BYTES = 16 * 1024 * 1024  # 16 MiB safety cap against giant payloads
EMAIL_RE = re.compile(rb"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
SAFE_ID_RE = re.compile(r"[^A-Za-z0-9._-]")

# Tools that always wait on explicit user interaction across CLI, IDE, and App.
INTERACTIVE_TOOLS = ("ask_question",)


def sanitize_id(raw_id):
    cleaned = SAFE_ID_RE.sub("_", str(raw_id or "")).strip("._")
    return cleaned[:128] if cleaned else "unknown"


def atomic_write(path, payload):
    """Write JSON atomically with 0600 permissions inside a 0700 directory."""
    parent = os.path.dirname(path)
    os.makedirs(parent, mode=0o700, exist_ok=True)
    try:
        os.chmod(parent, 0o700)
    except OSError:
        pass
    nonce = os.urandom(6).hex()
    tmp = "%s.tmp.%d.%s" % (path, os.getpid(), nonce)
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
        if os.path.exists(path):
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
                if isinstance(data, dict):
                    return data
    except Exception:
        pass
    return {}


def debug_dump(raw):
    """Append raw stdin to debug.jsonl only when ~/.gemini/gemini-bar/DEBUG exists."""
    try:
        if not os.path.exists(DEBUG_FLAG):
            return
        os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
        try:
            os.chmod(STATE_DIR, 0o700)
        except OSError:
            pass
        flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(DEBUG_LOG, flags, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as fh:
            fh.write(
                json.dumps({"src": "hook", "at": int(time.time()), "raw": raw}) + "\n"
            )
    except Exception:
        pass


def detect_surface(transcript_path, artifact_dir):
    """Infer Antigravity surface (cli, ide, app) from the payload data directory."""
    probe = "%s %s" % (transcript_path or "", artifact_dir or "")
    if "/antigravity-cli/" in probe:
        return "cli"
    if "/antigravity-ide/" in probe:
        return "ide"
    if "/antigravity/" in probe:
        return "app"
    return "cli"


def read_email_from_vscdb(db_path):
    """Read ONLY the non-secret userStatus key from VS Code / Antigravity state.vscdb."""
    if not os.path.exists(db_path):
        return ""
    conn = None
    try:
        encoded = db_path.replace("%", "%25").replace("?", "%3F").replace("#", "%23")
        uri = "file:%s?mode=ro&immutable=1" % encoded
        conn = sqlite3.connect(uri, uri=True, timeout=0.5)
        row = conn.execute(
            "SELECT value FROM ItemTable WHERE key = 'antigravityUnifiedStateSync.userStatus'"
        ).fetchone()
        if not row or not row[0]:
            return ""
        outer = base64.b64decode(row[0])
        for blob in [outer] + re.findall(rb"[A-Za-z0-9+/=]{60,}", outer):
            try:
                decoded = blob if blob is outer else base64.b64decode(blob)
            except Exception:
                continue
            matches = EMAIL_RE.findall(decoded)
            if matches:
                return matches[0].decode("utf-8", errors="ignore").lower()
    except Exception:
        pass
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass
    return ""


def read_cli_email():
    data = read_json(GOOGLE_ACCOUNTS_FILE)
    active = str(data.get("active") or "").strip().lower()
    return active


def resolve_account_for_surface(surface):
    """Resolve active Google email for a surface, with a short disk cache."""
    now = int(time.time())
    cache = read_json(SURFACE_CACHE_FILE)
    entry = cache.get(surface)
    if isinstance(entry, dict):
        if now - int(entry.get("at") or 0) <= SURFACE_CACHE_TTL:
            return str(entry.get("email") or "")

    email = ""
    if surface == "cli":
        email = read_cli_email()
    elif surface == "ide":
        email = read_email_from_vscdb(IDE_STATE_DB)
    elif surface == "app":
        email = read_email_from_vscdb(APP_STATE_DB)

    if not email and surface == "cli":
        # Fallback if statusline already stamped an active CLI account recently
        email = str((entry or {}).get("email") or "")

    cache[surface] = {"email": email, "at": now}
    try:
        atomic_write(SURFACE_CACHE_FILE, cache)
    except Exception:
        pass
    return email


def record_session_account(conv_ids, email, surface, cwd):
    """Map conversation IDs (root + subagent) to account email for transcript attribution."""
    if not conv_ids:
        return
    mapping = read_json(SESSION_ACCOUNTS_FILE)
    now = int(time.time())
    changed = False
    for cid in conv_ids:
        if not cid:
            continue
        existing = mapping.get(cid)
        if not isinstance(existing, dict):
            existing = {}
        new_email = email or existing.get("email") or ""
        new_surface = surface or existing.get("surface") or "cli"
        new_cwd = cwd or existing.get("cwd") or ""
        if (
            existing.get("email") != new_email
            or existing.get("surface") != new_surface
            or existing.get("cwd") != new_cwd
            or now - int(existing.get("updated_at") or 0) > 60
        ):
            existing.update(
                {
                    "email": new_email,
                    "surface": new_surface,
                    "cwd": new_cwd,
                    "updated_at": now,
                }
            )
            mapping[cid] = existing
            changed = True

    if changed:
        # Keep the index bounded (most recent 2,000 conversations).
        if len(mapping) > 2000:
            ordered = sorted(
                mapping.items(),
                key=lambda kv: int((kv[1] or {}).get("updated_at") or 0),
                reverse=True,
            )[:2000]
            mapping = dict(ordered)
        try:
            atomic_write(SESSION_ACCOUNTS_FILE, mapping)
        except Exception:
            pass


def stdout_noop(event):
    """Emit the safest non-interfering JSON contract for each Antigravity hook event."""
    if event == "Stop":
        # Any value other than "continue" allows the turn to stop normally.
        return {"decision": "allow"}
    # Empty object preserves default policy for PreToolUse and all other events
    # without ever issuing an explicit approval decision.
    return {}


def classify_event(event, data, current):
    """Return (state, label, waiting_tool) or (None, '', '') if no state change needed."""
    if event == "SessionStart":
        return "idle", "", ""
    if event == "PreInvocation":
        return "working", "thinking", ""
    if event == "PostInvocation":
        return "working", "processing", ""
    if event == "PreToolUse":
        tool_call = data.get("toolCall") or {}
        tool_name = str(tool_call.get("name") or "").strip()
        # Never put toolCall.args into label (may contain full commands/files/prompts).
        if tool_name in INTERACTIVE_TOOLS:
            return "waiting", "needs input", tool_name
        return "working", ("running %s" % tool_name) if tool_name else "running tool", ""
    if event == "PostToolUse":
        tool_call = data.get("toolCall") or {}
        tool_name = str(tool_call.get("name") or "").strip()
        if current.get("state") == "waiting":
            pending = str(current.get("waiting_tool") or "")
            if pending and tool_name and tool_name != pending:
                return None, "", pending
            return "working", "processing", ""
        # Avoid redundant disk churn on every tool completion when already working
        if current.get("state") == "working":
            return None, "", ""
        return "working", "processing", ""
    if event == "Stop":
        fully_idle = data.get("fullyIdle")
        reason = str(data.get("terminationReason") or "")
        if reason == "ERROR":
            return "waiting", "error", ""
        if fully_idle is False:
            return "working", "background tasks", ""
        return "done", "finished", ""
    return None, "", ""


def main():
    raw = sys.stdin.read(MAX_STDIN_BYTES + 1)
    if len(raw) > MAX_STDIN_BYTES:
        sys.stdout.write("{}\n")
        return 0
    debug_dump(raw)
    try:
        data = json.loads(raw) if raw.strip() else {}
    except Exception:
        sys.stdout.write("{}\n")
        return 0

    if not isinstance(data, dict):
        sys.stdout.write("{}\n")
        return 0

    event = str(data.get("hookEventName") or "")
    conv_id = str(data.get("conversationId") or "")
    root_id = str(data.get("rootConversationId") or conv_id or "unknown")
    session_key = sanitize_id(root_id)

    workspace_paths = data.get("workspacePaths") or []
    cwd = str(data.get("cwd") or (workspace_paths[0] if workspace_paths else "") or "")
    transcript_path = str(data.get("transcriptPath") or "")
    artifact_dir = str(data.get("artifactDirectoryPath") or "")
    model = str(data.get("modelName") or "")

    surface = detect_surface(transcript_path, artifact_dir)
    path = os.path.join(SESSIONS_DIR, "%s.json" % session_key)
    current = read_json(path)

    # Preserve an exact email already stamped by statusline.py; otherwise resolve by surface.
    account = str(current.get("account") or "")
    if not account:
        account = resolve_account_for_surface(surface)

    ids_to_map = [cid for cid in set([conv_id, root_id]) if cid and cid != "unknown"]
    record_session_account(ids_to_map, account, surface, cwd)

    state, label, waiting_tool = classify_event(event, data, current)
    if state is not None:
        if waiting_tool:
            current["waiting_tool"] = waiting_tool
        else:
            current.pop("waiting_tool", None)

        project = os.path.basename(cwd.rstrip("/")) or cwd
        current.update(
            {
                "session_id": root_id,
                "cwd": cwd,
                "project": project,
                "surface": surface,
                "state": state,
                "label": label,
                "last_event": event,
                "updated_at": int(time.time()),
            }
        )
        if account:
            current["account"] = account
        if model:
            current["model"] = model
        if transcript_path:
            current["transcript_path"] = transcript_path

        try:
            atomic_write(path, current)
        except Exception:
            pass

    sys.stdout.write(json.dumps(stdout_noop(event)) + "\n")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        try:
            sys.stdout.write("{}\n")
        except Exception:
            pass
        sys.exit(0)
