#!/usr/bin/env python3
"""
statusline.py — Antigravity CLI statusLine adapter & live data feed for GeminiStatus.

Reads the official JSON payload piped to stdin by Antigravity CLI (`agy`),
writes per-account quota & session snapshots atomically under
~/.gemini/gemini-bar/, and prints a compact ANSI summary line for the TUI
(designed to work cleanly with "stack_with_default": true).

Security invariants:
  - No network calls.
  - No credential or Keychain access.
  - Writes exclusively under ~/.gemini/gemini-bar/ with 0600 files / 0700 dir.
  - Always exits 0 so it never breaks the CLI status line.
"""

import hashlib
import json
import math
import os
import re
import sys
import time

STATE_DIR = os.path.expanduser("~/.gemini/gemini-bar")
ACCOUNTS_DIR = os.path.join(STATE_DIR, "accounts")
SESSIONS_DIR = os.path.join(STATE_DIR, "sessions")
SESSION_ACCOUNTS_FILE = os.path.join(STATE_DIR, "session-accounts.json")
SURFACE_CACHE_FILE = os.path.join(STATE_DIR, "surface-cache.json")
DEBUG_FLAG = os.path.join(STATE_DIR, "DEBUG")
DEBUG_LOG = os.path.join(STATE_DIR, "debug.jsonl")

MAX_STDIN_BYTES = 4 * 1024 * 1024  # 4 MiB safety cap
MAX_SESSION_ACCOUNTS = 2000
SAFE_ID_RE = re.compile(r"[^A-Za-z0-9._-]")
CTRL_CHARS_RE = re.compile(r"[\x00-\x1f\x7f]")

RESET = "\033[0m"
DIM = "\033[2m"
CYAN = "\033[36m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
RED = "\033[31m"


def sanitize_id(raw_id):
    cleaned = SAFE_ID_RE.sub("_", str(raw_id or "")).strip("._")
    return cleaned[:128] if cleaned else "unknown"


def account_filename(email):
    digest = hashlib.sha256(email.strip().lower().encode("utf-8")).hexdigest()[:16]
    return "%s.json" % digest


def atomic_write(path, payload):
    """Write JSON atomically (tmp 0600 + os.replace) inside a 0700 directory."""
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
                json.dumps({"src": "statusline", "at": int(time.time()), "raw": raw})
                + "\n"
            )
    except Exception:
        pass


def parse_bucket(bucket):
    """Convert Antigravity remaining_fraction (0..1) into used_pct (0..100)."""
    if not isinstance(bucket, dict):
        return None
    rf = bucket.get("remaining_fraction")
    if rf is None:
        return None
    try:
        raw_float = float(rf)
        if not math.isfinite(raw_float):
            return None
        rf_val = max(0.0, min(1.0, raw_float))
    except (TypeError, ValueError, OverflowError):
        return None
    used_pct = round((1.0 - rf_val) * 100.0, 2)
    reset_time = bucket.get("reset_time")
    if not reset_time and bucket.get("reset_in_seconds"):
        try:
            secs = int(bucket["reset_in_seconds"])
            if secs > 0:
                reset_time = time.strftime(
                    "%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + secs)
                )
        except (TypeError, ValueError):
            reset_time = None
    return {
        "used_pct": used_pct,
        "remaining_fraction": rf_val,
        "resets_at": reset_time,
    }


def merge_account_snapshot(email, plan_tier, quota_dict, now):
    """Persist per-account quota snapshot without wiping buckets omitted from this tick."""
    if not email:
        return None
    path = os.path.join(ACCOUNTS_DIR, account_filename(email))
    existing = read_json(path)
    groups = existing.get("groups")
    if not isinstance(groups, dict):
        groups = {}

    gemini = groups.get("gemini") if isinstance(groups.get("gemini"), dict) else {}
    third_party = (
        groups.get("third_party") if isinstance(groups.get("third_party"), dict) else {}
    )

    bucket_map = [
        ("gemini-5h", gemini, "five_hour"),
        ("gemini-weekly", gemini, "weekly"),
        ("3p-5h", third_party, "five_hour"),
        ("3p-weekly", third_party, "weekly"),
    ]

    updated_any = False
    if isinstance(quota_dict, dict):
        for raw_key, target_group, target_key in bucket_map:
            parsed = parse_bucket(quota_dict.get(raw_key))
            if parsed is not None:
                parsed["updated_at"] = now
                target_group[target_key] = parsed
                updated_any = True

    if gemini:
        groups["gemini"] = gemini
    if third_party:
        groups["third_party"] = third_party

    payload = {
        "email": email,
        "plan_tier": plan_tier or existing.get("plan_tier") or "",
        "source": "statusline" if updated_any else (existing.get("source") or "statusline"),
        "surface": "cli",
        "updated_at": now if updated_any else int(existing.get("updated_at") or now),
        "seen_at": now,
        "groups": groups,
    }

    try:
        atomic_write(path, payload)
    except Exception:
        pass

    # Keep the CLI surface cache fresh so hook.py shares the exact same account email.
    try:
        cache = read_json(SURFACE_CACHE_FILE)
        cache["cli"] = {"email": email, "at": now}
        atomic_write(SURFACE_CACHE_FILE, cache)
    except Exception:
        pass

    return payload


def map_agent_state(agent_state, confirmation_pending):
    if confirmation_pending:
        return "waiting", "approval needed"
    st = str(agent_state or "").strip().lower()
    if st in ("reviewing", "authenticating", "error"):
        return "waiting", st
    if st in ("working", "tool_use", "initializing"):
        return "working", "processing"
    if st == "idle":
        return "idle", ""
    return None, ""


def bar(pct, width=8):
    pct = max(0, min(100, int(round(pct))))
    filled = pct * width // 100
    return "\u2593" * filled + "\u2591" * (width - filled)


def color_for(pct):
    if pct >= 85:
        return RED
    if pct >= 60:
        return YELLOW
    return GREEN


def fmt_reset(reset_in_seconds):
    try:
        delta = int(reset_in_seconds)
    except (TypeError, ValueError):
        return None
    if delta <= 0:
        return "now"
    d = delta // 86400
    h = (delta % 86400) // 3600
    m = (delta % 3600) // 60
    if d > 0:
        return "%dd%dh" % (d, h)
    if h > 0:
        return "%dh%02dm" % (h, m)
    return "%dm" % m


def main():
    raw = sys.stdin.read(MAX_STDIN_BYTES + 1)
    if len(raw) > MAX_STDIN_BYTES:
        return 0
    debug_dump(raw)
    try:
        data = json.loads(raw) if raw.strip() else {}
    except Exception:
        return 0
    if not isinstance(data, dict):
        return 0

    now = int(time.time())
    email = str(data.get("email") or "").strip().lower()
    plan_tier = str(data.get("plan_tier") or "").strip()
    conv_id = str(data.get("conversation_id") or data.get("session_id") or "").strip()
    title = str(data.get("conversation_title") or "").strip()
    model_obj = data.get("model") or {}
    model = str(model_obj.get("display_name") or model_obj.get("id") or "").strip()

    workspace = data.get("workspace") or {}
    cwd = str(workspace.get("current_dir") or data.get("cwd") or "")
    transcript_path = str(data.get("transcript_path") or "")

    ctx_obj = data.get("context_window") or {}
    ctx_raw = ctx_obj.get("used_percentage")
    ctx_pct = None
    if ctx_raw is not None:
        try:
            ctx_val = float(ctx_raw)
            if math.isfinite(ctx_val):
                ctx_pct = max(0, min(100, int(round(ctx_val))))
        except (TypeError, ValueError, OverflowError):
            ctx_pct = None

    cost_obj = data.get("cost") or {}
    cost_raw = cost_obj.get("total_usd")
    cost_usd = None
    if cost_raw is not None:
        try:
            cost_val = float(cost_raw)
            if math.isfinite(cost_val) and cost_val >= 0:
                cost_usd = round(cost_val, 4)
        except (TypeError, ValueError, OverflowError):
            cost_usd = None

    quota = data.get("quota") or {}
    if email:
        merge_account_snapshot(email, plan_tier, quota, now)

    if conv_id:
        sess_key = sanitize_id(conv_id)
        sess_path = os.path.join(SESSIONS_DIR, "%s.json" % sess_key)
        current = read_json(sess_path)
        mapped_state, mapped_label = map_agent_state(
            data.get("agent_state"), bool(data.get("tool_confirmation_pending"))
        )
        # Preserve "done" if hook.py just marked the turn finished and CLI went idle.
        if mapped_state == "idle" and current.get("state") == "done":
            mapped_state = None

        current.update(
            {
                "session_id": conv_id,
                "cwd": cwd or current.get("cwd") or "",
                "project": os.path.basename((cwd or current.get("cwd") or "").rstrip("/"))
                or cwd,
                "surface": "cli",
                "seen_at": now,
            }
        )
        if email:
            current["account"] = email
        if title:
            current["title"] = title
        if model:
            current["model"] = model
        if ctx_pct is not None:
            current["context_pct"] = ctx_pct
        if cost_usd is not None:
            current["session_cost_usd"] = cost_usd
        if transcript_path:
            current["transcript_path"] = transcript_path
        if mapped_state is not None:
            current["state"] = mapped_state
            current["label"] = mapped_label
            current["updated_at"] = now
        current.setdefault("state", "idle")
        try:
            atomic_write(sess_path, current)
        except Exception:
            pass

        # Update conversation -> account + CLI cost index for CostScanner.swift
        try:
            mapping = read_json(SESSION_ACCOUNTS_FILE)
            entry = mapping.get(conv_id)
            if not isinstance(entry, dict):
                entry = {}
            if email:
                entry["email"] = email
            entry["surface"] = "cli"
            if cwd:
                entry["cwd"] = cwd
            if cost_usd is not None:
                entry["session_cost_usd"] = cost_usd
            entry["updated_at"] = now
            mapping[conv_id] = entry
            if len(mapping) > MAX_SESSION_ACCOUNTS:
                ordered = sorted(
                    mapping.items(),
                    key=lambda kv: int((kv[1] or {}).get("updated_at") or 0),
                    reverse=True,
                )[:MAX_SESSION_ACCOUNTS]
                mapping = dict(ordered)
            atomic_write(SESSION_ACCOUNTS_FILE, mapping)
        except Exception:
            pass

    # Compact status line designed to stack cleanly below the default Antigravity line.
    parts = []
    if email:
        short = CTRL_CHARS_RE.sub("", email.split("@", 1)[0])[:12]
        if short:
            parts.append("%s@%s%s" % (CYAN, short, RESET))

    g5 = parse_bucket(quota.get("gemini-5h")) if isinstance(quota, dict) else None
    gw = parse_bucket(quota.get("gemini-weekly")) if isinstance(quota, dict) else None
    if g5 is not None:
        p = int(round(g5["used_pct"]))
        seg = "%s5h %s %d%%%s" % (color_for(p), bar(p), p, RESET)
        rst = fmt_reset((quota.get("gemini-5h") or {}).get("reset_in_seconds"))
        if rst:
            seg += " %s\u21bb%s%s" % (DIM, rst, RESET)
        parts.append(seg)
    if gw is not None:
        p = int(round(gw["used_pct"]))
        parts.append("%s7d %d%%%s" % (color_for(p), p, RESET))
    if cost_usd is not None and cost_usd > 0:
        parts.append("%s$%.2f%s" % (DIM, cost_usd, RESET))

    if parts:
        sys.stdout.write(" \u2502 ".join(parts) + "\n")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        sys.exit(0)
