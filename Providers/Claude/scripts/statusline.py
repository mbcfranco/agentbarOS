#!/usr/bin/env python3
"""
statusline.py — renders the Claude Code status line and feeds the menu bar.

The script reads the Claude Code JSON payload from stdin, saves a snapshot
to <config dir>/claude-bar/usage.json, and prints one line to the terminal.
The config directory comes from CLAUDE_CONFIG_DIR and defaults to ~/.claude,
so each account writes to its own directory.

The script uses local status data, writes only inside <config dir>/claude-bar/,
and exits with code 0 even if it encounters an error.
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
USAGE_FILE = os.path.join(STATE_DIR, "usage.json")
SESSIONS_DIR = os.path.join(STATE_DIR, "sessions")
DEBUG_FLAG = os.path.join(STATE_DIR, "DEBUG")
DEBUG_LOG = os.path.join(STATE_DIR, "debug.jsonl")

RESET = "\033[0m"
DIM = "\033[2m"
CYAN = "\033[36m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
RED = "\033[31m"


def atomic_write(path, payload):
    """Write JSON atomically so readers always see a complete file.

    Create temporary files with mode 0600 and new directories with mode 0700
    to keep session IDs and project names private.
    """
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
    """
    try:
        if not os.path.exists(DEBUG_FLAG):
            return
        os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
        fd = os.open(DEBUG_LOG, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"src": "statusline", "at": int(time.time()),
                                 "raw": raw}) + "\n")
    except Exception:
        pass


def bar(pct, width=10):
    pct = max(0, min(100, int(pct)))
    filled = pct * width // 100
    return "\u2593" * filled + "\u2591" * (width - filled)


def color_for(pct):
    if pct >= 85:
        return RED
    if pct >= 60:
        return YELLOW
    return GREEN


def fmt_reset(epoch):
    """Format the reset time from a Unix timestamp in seconds.

    Skip malformed timestamps so the rest of the status line can still render.
    """
    try:
        if not epoch:
            return None
        delta = int(epoch) - int(time.time())
    except (TypeError, ValueError):
        return None
    if delta <= 0:
        return "now"
    h, m = delta // 3600, (delta % 3600) // 60
    return ("%dh%02dm" % (h, m)) if h else ("%dm" % m)


def main():
    raw = sys.stdin.read()
    debug_dump(raw)
    try:
        data = json.loads(raw)
    except Exception:
        return 0

    model = (data.get("model") or {}).get("display_name") or "?"
    ctx = (data.get("context_window") or {}).get("used_percentage")
    ctx = int(ctx) if ctx is not None else None
    cwd = (data.get("workspace") or {}).get("current_dir") or data.get("cwd") or ""
    session_id = data.get("session_id") or "unknown"
    cost = (data.get("cost") or {}).get("total_cost_usd") or 0.0

    limits = data.get("rate_limits") or {}
    five = limits.get("five_hour") or {}
    seven = limits.get("seven_day") or {}
    five_pct = five.get("used_percentage")
    seven_pct = seven.get("used_percentage")

    snapshot = {
        "updated_at": int(time.time()),
        "model": model,
        "context_pct": ctx,
        "session_cost_usd": round(float(cost), 4),
        "five_hour_pct": round(float(five_pct), 1) if five_pct is not None else None,
        "five_hour_resets_at": five.get("resets_at"),
        "seven_day_pct": round(float(seven_pct), 1) if seven_pct is not None else None,
        "seven_day_resets_at": seven.get("resets_at"),
    }

    # Keep the last known limits until the payload includes a limit value.
    try:
        if five_pct is not None or seven_pct is not None:
            atomic_write(USAGE_FILE, snapshot)
    except Exception:
        pass

    # Record the model and context usage for the menu bar's per-session view.
    try:
        sess_path = os.path.join(SESSIONS_DIR, "%s.json" % session_id)
        current = {}
        if os.path.exists(sess_path):
            with open(sess_path, encoding="utf-8") as fh:
                current = json.load(fh)
        current.update({
            "session_id": session_id,
            "cwd": cwd,
            "project": os.path.basename(cwd.rstrip("/")) or cwd,
            "model": model,
            "context_pct": ctx,
            "seen_at": int(time.time()),
        })
        current.setdefault("state", "idle")
        atomic_write(sess_path, current)
    except Exception:
        pass

    parts = ["%s[%s]%s" % (CYAN, model, RESET)]
    if cwd:
        parts.append("%s\U0001f4c1 %s%s" % (DIM, os.path.basename(cwd.rstrip("/")), RESET))
    if ctx is not None:
        parts.append("ctx %d%%" % ctx)
    if five_pct is not None:
        p = int(five_pct)
        seg = "%s5h %s %d%%%s" % (color_for(p), bar(p), p, RESET)
        rst = fmt_reset(five.get("resets_at"))
        if rst:
            seg += " %s\u21bb%s%s" % (DIM, rst, RESET)
        parts.append(seg)
    if seven_pct is not None:
        p = int(seven_pct)
        parts.append("%s7d %d%%%s" % (color_for(p), p, RESET))

    sys.stdout.write(" \u2502 ".join(parts) + "\n")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        sys.exit(0)
