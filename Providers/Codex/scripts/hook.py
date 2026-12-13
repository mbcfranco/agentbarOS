#!/usr/bin/env python3
"""
hook.py — passive OpenAI Codex session tracker for CodexStatus.

Handles global hook events configured in ~/.codex/hooks.json across
Codex CLI, IDE extension, and Desktop App:
  - SessionStart
  - UserPromptSubmit
  - PreToolUse
  - PermissionRequest
  - PostToolUse
  - Stop
  - SessionEnd

Security & safety invariants:
  - Never blocks, auto-approves, denies, or injects prompt context.
  - Never reads OAuth tokens, Keychain items, or ~/.codex/auth.json.
  - Only reads non-secret local metadata (account-ids.json and threads table
    in read-only immutable SQLite state_5.sqlite).
  - Always exits 0 with `{}` on stdout so a hook can never interrupt Codex.
"""

import json
import os
import re
import sqlite3
import sys
import time

CODEX_HOME = os.path.expanduser(os.environ.get("CODEX_HOME") or "~/.codex")
STATE_DIR = os.path.join(CODEX_HOME, "codex-bar")
SESSIONS_DIR = os.path.join(STATE_DIR, "sessions")
SESSION_ACCOUNTS_FILE = os.path.join(STATE_DIR, "session-accounts.json")
ACCOUNT_IDS_FILE = os.path.join(STATE_DIR, "account-ids.json")
STATE_DB = os.path.join(CODEX_HOME, "state_5.sqlite")
DEBUG_FLAG = os.path.join(STATE_DIR, "DEBUG")
DEBUG_LOG = os.path.join(STATE_DIR, "debug.jsonl")

MAX_STDIN_BYTES = 16 * 1024 * 1024  # 16 MiB safety cap against giant payloads
SAFE_ID_RE = re.compile(r"[^A-Za-z0-9._-]")

# Tools that always wait on explicit user interaction.
INTERACTIVE_TOOLS = (
    "request_user_input",
    "ask_question",
    "ask_user_question",
)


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
    """Append raw stdin to debug.jsonl only when ~/.codex/codex-bar/DEBUG exists."""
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


def detect_surface(data, db_source):
    """Infer Codex surface (cli, ide, app) from hook payload or SQLite thread source."""
    probe = " ".join(
        [
            str(data.get("source") or ""),
            str(data.get("client") or ""),
            str(data.get("originator") or ""),
            str(db_source or ""),
            str(os.environ.get("TERM_PROGRAM") or ""),
        ]
    ).lower()
    if any(k in probe for k in ("vscode", "cursor", "windsurf", "jetbrains", "ide")):
        # Note: running CLI inside VS Code integrated terminal still has source=cli;
        # prefer explicit db_source/payload source over TERM_PROGRAM.
        explicit = " ".join(
            [
                str(data.get("source") or ""),
                str(data.get("client") or ""),
                str(db_source or ""),
            ]
        ).lower()
        if any(k in explicit for k in ("vscode", "cursor", "windsurf", "jetbrains", "ide")):
            return "ide"
    explicit_all = " ".join(
        [
            str(data.get("source") or ""),
            str(data.get("client") or ""),
            str(data.get("originator") or ""),
            str(db_source or ""),
        ]
    ).lower()
    if any(k in explicit_all for k in ("desktop", "codex-app", "macos")):
        return "app"
    return "cli"


def lookup_thread_metadata(session_id):
    """Read non-secret (source, creator_account_id, title) from state_5.sqlite in RO immutable mode."""
    if not session_id or session_id == "unknown" or not os.path.exists(STATE_DB):
        return "", "", ""
    conn = None
    try:
        encoded = STATE_DB.replace("%", "%25").replace("?", "%3F").replace("#", "%23")
        uri = "file:%s?mode=ro&immutable=1" % encoded
        conn = sqlite3.connect(uri, uri=True, timeout=0.5)
        row = conn.execute(
            "SELECT source, creator_account_id, COALESCE(NULLIF(name, ''), NULLIF(title, ''), '') "
            "FROM threads WHERE id = ? LIMIT 1",
            (session_id,),
        ).fetchone()
        if row:
            return str(row[0] or ""), str(row[1] or ""), str(row[2] or "")
    except Exception:
        pass
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass
    return "", "", ""


def resolve_account_email(account_id, existing_email):
    if existing_email:
        return existing_email
    if account_id:
        mapping = read_json(ACCOUNT_IDS_FILE)
        found = str(mapping.get(account_id) or "").strip().lower()
        if found:
            return found
    return ""


def record_session_account(session_id, email, surface, cwd):
    """Map session ID to account email for transcript attribution."""
    if not session_id or session_id == "unknown":
        return
    mapping = read_json(SESSION_ACCOUNTS_FILE)
    now = int(time.time())
    existing = mapping.get(session_id)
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
        mapping[session_id] = existing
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


def extract_tool_name(data):
    """Extract only the tool name (never tool_input / arguments)."""
    name = str(data.get("tool_name") or "").strip()
    if not name:
        tool_call = data.get("toolCall")
        if isinstance(tool_call, dict):
            name = str(tool_call.get("name") or "").strip()
    # Keep label concise and free of control characters.
    name = re.sub(r"[\x00-\x1f\x7f]", "", name)[:48]
    return name


def classify_event(event, data, current):
    """Return (state, label, waiting_tool) or (None, '', '') if no state change needed."""
    ev = event.strip()
    if ev in ("SessionStart", "sessionStart"):
        return "idle", "", ""
    if ev in ("SessionEnd", "sessionEnd"):
        return "idle", "", ""
    if ev in ("UserPromptSubmit", "userPromptSubmit", "PreModelRequest", "preModelRequest"):
        return "working", "thinking", ""
    if ev in ("PermissionRequest", "permissionRequest"):
        tool_name = extract_tool_name(data)
        return "waiting", "needs approval", tool_name
    if ev in ("PreToolUse", "preToolUse"):
        tool_name = extract_tool_name(data)
        if tool_name.lower() in INTERACTIVE_TOOLS:
            return "waiting", "needs input", tool_name
        return "working", ("running %s" % tool_name) if tool_name else "running tool", ""
    if ev in ("PostToolUse", "postToolUse"):
        tool_name = extract_tool_name(data)
        if current.get("state") == "waiting":
            pending = str(current.get("waiting_tool") or "")
            if pending and tool_name and tool_name != pending:
                return None, "", pending
            return "working", "processing", ""
        if current.get("state") == "working":
            return None, "", ""
        return "working", "processing", ""
    if ev in ("Stop", "stop"):
        return "done", "finished", ""
    if ev in ("Interrupt", "interrupt"):
        return "idle", "interrupted", ""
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

    event = str(data.get("hook_event_name") or data.get("hookEventName") or "")
    session_id = str(
        data.get("session_id")
        or data.get("thread_id")
        or data.get("conversationId")
        or "unknown"
    )
    session_key = sanitize_id(session_id)

    cwd = str(data.get("cwd") or "")
    transcript_path = str(data.get("transcript_path") or data.get("transcriptPath") or "")
    model = str(data.get("model") or data.get("modelName") or "")

    db_source, creator_account_id, db_title = lookup_thread_metadata(session_id)
    surface = detect_surface(data, db_source)

    path = os.path.join(SESSIONS_DIR, "%s.json" % session_key)
    current = read_json(path)

    account = resolve_account_email(
        creator_account_id,
        str(current.get("account") or "").strip().lower(),
    )
    record_session_account(session_id, account, surface, cwd)

    state, label, waiting_tool = classify_event(event, data, current)
    if state is not None:
        if waiting_tool:
            current["waiting_tool"] = waiting_tool
        else:
            current.pop("waiting_tool", None)

        project = os.path.basename(cwd.rstrip("/")) or cwd
        current.update(
            {
                "session_id": session_id,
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
        if db_title and not current.get("title"):
            current["title"] = db_title

        try:
            atomic_write(path, current)
        except Exception:
            pass

    # Pure no-op JSON response: never blocks, auto-approves, or injects context.
    sys.stdout.write("{}\n")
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
