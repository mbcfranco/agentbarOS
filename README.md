# agentbarOS

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black?logo=apple)](https://github.com/mbcfranco/agentbarOS)
[![Zero Dependencies](https://img.shields.io/badge/dependencies-zero-brightgreen)](#requirements)
[![Swift + Python stdlib](https://img.shields.io/badge/stack-SwiftUI%20%2B%20AppKit%20%2B%20SQLite3-blue)](#architecture)

**One macOS menu bar item for the AI coding tools you use: Claude Code, Gemini
(Antigravity), Codex and Cursor.** Use any combination, from one tool to all four.

At a glance you see how much of each tool's usage limit is gone, when it
resets, and whether a session is working, finished or waiting for you. Click
the item for the details: limits per account, tokens and cost by day, project
and model, and the list of live sessions.

Everything is read from your own Mac. agentbarOS makes no network requests,
never reads your tokens or the Keychain, and has no dependencies: you build it
from source with Apple's Command Line Tools.

> **Personal project, public source.** You are welcome to read the code and
> build the app for yourself. Pull requests and issues are not accepted (see
> [Project policy](#project-policy)).

**Contents:** [What you see](#what-you-see) ·
[Supported tools](#supported-tools) · [Requirements](#requirements) ·
[Install](#install) · [What it changes on your Mac](#what-it-changes-on-your-mac) ·
[Privacy and security](#privacy-and-security) ·
[For AI coding agents](#for-ai-coding-agents) · [Architecture](#architecture) ·
[Limitations](#limitations)

---

## What you see

### The menu bar item

Each pinned tool shows its icon and a short reading, side by side, always in
the order Claude, Gemini, Codex, Cursor:

```text
[Claude] 15% | 4h13   [Gemini] 12% | 4h05   [Codex] 98% | 1h38   [Cursor] 100% | 1d14h
```

`15% | 4h13` means 15% of the 5-hour limit is used and it resets in 4 hours
13 minutes. Countdowns read `3d4h`, `4h53`, `12m` or `<1m`.

The icon and its number share one color:

| Color | Meaning |
| --- | --- |
| Normal (black or white, like the rest of the menu bar) | All calm |
| Orange | Usage at 60% or more, or a session waiting for you |
| Red | Usage at 85% or more |
| Green | A session just finished its turn |
| Dimmed | The reading is old and may no longer be true |

The icon moves while a session is working and blinks while one waits for you.
A tool that is not pinned adds a small orange dot when one of its sessions is
waiting for you.

**Display options.** Each tool has a **Menu bar** menu at the bottom of its
panel tab to choose what the item shows:

| Tool | Options |
| --- | --- |
| Claude Code | Icon only, 5h session usage, Time until reset, Usage + reset timer, Today's cost |
| Gemini, Codex | Same as Claude Code, plus Weekly usage (7d) |
| Cursor | Icon only, Grok Build plan quota, Time until reset, Quota + reset timer, Today's tokens |

### The panel

Clicking the item opens a panel with one tab per enabled tool. Each tab shows:

- **Limits** per account: the 5-hour and weekly windows (and extras where the
  tool has them), each with its reset time.
- **Cost and tokens** for today, 7 or 30 days: a daily chart, then the
  breakdown by project and by model.
- **Sessions**: what is running now, finished or waiting, with project, model
  and context use. Clicking a session brings its editor or terminal window to
  the front.

The pin at the top puts the selected tool on the menu bar or takes it off. The
gear opens **Settings**: turn tools on or off, set up or remove their hooks,
choose what is pinned.

---

## Supported tools

| Tool | Sessions | Usage limits | Tokens and cost | Where the data comes from |
| --- | :---: | :---: | :---: | --- |
| **Claude Code** | ✓ | ✓ 5h + 7d | ✓ | Hooks and `statusLine`, `claude -p /usage`, the local usage cache in `~/.claude.json`, and the transcripts in `~/.claude/projects/**/*.jsonl` |
| **Gemini (Antigravity)** | ✓ | ✓ 5h + 7d, Gemini and third-party models | ✓ | Hooks and `statusLine`, `agy usage --json`, Antigravity's `state.vscdb` (read-only), and the transcripts in `~/.gemini/*/brain/**/transcript.jsonl` |
| **Codex** | ✓ | ✓ 5h + 7d + extras | ✓ | Hooks, `~/.codex/state_5.sqlite` (read-only), `codex app-server` over stdio, and the rollouts in `~/.codex/sessions/**/*.jsonl` |
| **Cursor** | ✓ | ✓ plan quota | ✓ tokens by model and project | Hooks, the signed-in Grok Build CLI (`grok usage --json`) for the quota, and Cursor's `state.vscdb` and `ai-code-tracking.db` (read-only) for tokens |

Several accounts per tool are supported for Claude Code, Gemini and Codex,
with aliases and a filter in the panel.

---

## Requirements

- **macOS 13 (Ventura) or later**, Apple Silicon or Intel.
- **Apple Command Line Tools** (`xcode-select --install`). Full Xcode is not
  needed.
- **At least one supported tool** installed and signed in. Cursor's plan quota
  also needs the Grok Build CLI (`grok`) signed in.
- **No other dependencies.** No Homebrew, Swift packages or PyPI packages. The
  app links only Apple frameworks (SwiftUI, AppKit, CryptoKit) and the system
  SQLite; the hook and setup scripts use only Python 3's standard library.

---

## Install

```bash
git clone https://github.com/mbcfranco/agentbarOS.git
cd agentbarOS
./install.sh --autostart
```

This builds the app from source, copies it to `/Applications/agentbarOS.app`
and opens it. `--autostart` also starts it when you log in; leave it out to
start it yourself. agentbarOS has no Dock icon: look for it in the menu bar.

### First run

A setup assistant opens the first time:

1. **Tools.** agentbarOS lists the supported tools it finds on your Mac. Pick
   the ones you use.
2. **Setup.** For each tool it shows the exact files it would change and how.
   Nothing is written until you click **Set Up** (or **Set Up All**). You can
   skip this step and do it later from Settings.
3. **Menu bar.** Choose which tools are pinned to the menu bar.

Restart any session that was already open so it picks up the new hooks.
**Codex only:** run `/hooks` once in Codex to trust the new hook (limits and
cost work even before that).

### Update

```bash
cd agentbarOS
git pull
./install.sh --autostart
```

### Uninstall

```bash
./install.sh --uninstall               # removes the app, its login item and the hooks it added
./install.sh --uninstall --keep-hooks  # same, but leaves the tools' hooks in place
```

Every `install.sh` command accepts `--dry-run` to print what it would do
without changing anything.

---

## What it changes on your Mac

agentbarOS writes only what is listed here, and only after you confirm it.

| What | Where |
| --- | --- |
| The app | `/Applications/agentbarOS.app` |
| Login item (only with `--autostart`) | `~/Library/LaunchAgents/io.github.mbcfranco.aistatus.plist` |
| Preferences | the `io.github.mbcfranco.aistatus` domain (and one `.claude`, `.gemini`, `.codex`, `.cursor` suite per tool) |
| Claude Code hooks | `~/.claude/settings.json` (one hook per event, plus the `statusLine` only if you have none) and script copies in `~/.claude/claude-bar/`. Done for each Claude Code account it finds. |
| Gemini hooks | `~/.gemini/config/hooks.json` (its own hook set), `~/.gemini/antigravity-cli/settings.json` (the `statusLine` only if you have none) and script copies in `~/.gemini/gemini-bar/` |
| Codex hook | `~/.codex/hooks.json` and a script copy in `~/.codex/codex-bar/` |
| Cursor hooks | `~/.cursor/hooks.json` (informational events only, never permission hooks) and a script copy in `~/.cursor/cursor-bar/` |
| Session state | small JSON files the hooks write in the `*-bar` folders above |

Rules the setup always follows:

- **Your own hooks and `statusLine` are never changed.** They are reported as
  "yours, left untouched".
- **Every file is backed up before it changes**, next to the original:
  `<file>.aistatus-backup-<UTC timestamp>`.
- **Invalid JSON stops the setup** with nothing written.
- **Uninstall removes only what agentbarOS added.**

The internal names (`aistatus` in the backups, preferences and login item)
come from the app's earlier name and are kept so existing installs keep
working.

---

## Privacy and security

- **No network requests.** There is no `URLSession`, `CFNetwork`, `Network`,
  `urllib`, `http` or `socket` in the app or its scripts. Usage numbers come
  from each tool's own CLI and local files.
- **No credentials.** It never links `Security`, never calls
  `/usr/bin/security`, and never reads auth, OAuth or cookie files.
- **Read-only databases.** Other tools' SQLite files are opened with
  `mode=ro&immutable=1`.
- **Hooks never get in the way.** Every hook script exits 0, even on errors,
  so it cannot block or slow down your tool.
- **Check the binary yourself** after `./build.sh`:

```bash
BIN="agentbarOS.app/Contents/MacOS/agentbarOS"
strings "$BIN" | grep -iE 'https?://' | sort -u || echo "no URLs: ok"
nm -u "$BIN" | grep -iE 'SecItem|SecKeychain|URLSession|CFNetwork|NWConnection' || echo "clean: ok"
```

See [SECURITY.md](SECURITY.md) for the full security model.

---

## For AI coding agents

This section is for an AI agent (Claude Code, Codex, Antigravity, Cursor and
others) asked to install or manage agentbarOS for its user.

**Before you start**

- Ask the user before installing. The setup edits the settings files of the
  tools they use (see [What it changes](#what-it-changes-on-your-mac)).
- Run `install.sh` from the repository root, on macOS 13 or later, with the
  Command Line Tools installed (`xcode-select -p` prints a path when they are).

**Install**

```bash
./install.sh --dry-run      # optional: show the plan, change nothing
./install.sh --autostart    # build, install to /Applications, start now and on login
```

`install.sh` does not set up any hooks. The app's first-run assistant does
that, with the user clicking. To set up hooks from the terminal instead, use
each tool's `setup.py` below.

**Set up hooks without the app**

Each tool has a self-contained script at `Providers/<Name>/setup.py`
(`Claude`, `Gemini`, `Codex`, `Cursor`). It uses only the Python standard
library, prints exactly one JSON object, and exits 0 on success or 1 on
failure (then the JSON has `"ok": false` and an `"error"`).

```bash
/usr/bin/python3 Providers/Codex/setup.py detect      # is the tool installed?
/usr/bin/python3 Providers/Codex/setup.py status      # what is set up: ok / missing / outdated / foreign
/usr/bin/python3 Providers/Codex/setup.py plan        # what install would change; writes nothing
/usr/bin/python3 Providers/Codex/setup.py install     # apply the plan (idempotent), returns the backups
/usr/bin/python3 Providers/Codex/setup.py uninstall   # remove only what agentbarOS added
```

Recommended order: `detect`, then `plan`, show the plan to the user, then
`install` once they agree. Items with state `foreign` belong to the user and
must stay as they are. The Claude script also accepts `--config-dir DIR` or
`--all-accounts` for users with more than one Claude Code account.

**After setting up**

- Ask the user to restart open sessions of that tool so the hooks load.
- For Codex, the user runs `/hooks` once to trust the new hook.
- Check: `/usr/bin/python3 Providers/<Name>/setup.py status` reports
  `"configured": true`.

**Do not**

- Edit the tools' settings files by hand. Use `setup.py`, which validates,
  backs up and keeps the user's entries.
- Add network calls, Keychain access or third-party dependencies to the code.
  The security tests (`test_security.py` in the Claude, Gemini and Codex
  providers) fail if you do.

**Build and test**

```bash
./build.sh                    # builds agentbarOS.app in the repo folder
./tests/run_tests.sh          # app-level Swift tests
./Providers/Gemini/tests/run_swift_tests.sh
./Providers/Codex/tests/run_swift_tests.sh
./Providers/Cursor/tests/run_swift_tests.sh
for d in tests Providers/*/tests; do python3 -m unittest discover -s "$d"; done
```

The full module and setup contracts are in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

---

## Architecture

Each tool is a provider under `Providers/<Name>/`, compiled with `-D EMBEDDED`
into its own static Swift module (`ClaudeCore`, `GeminiCore`, `CodexCore`,
`CursorCore`). Every module exposes the same small contract: a `Store` that
does the reading, a `PanelView` for its tab, a `hubSnapshot` summary, its menu
bar image and a change publisher. The host app in `App/` composes the menu bar
item, hosts the panel, and runs the setup assistant, without knowing any
provider's internals. A disabled tool has no `Store` at all: no timers, no CLI
calls, no file scans.

```mermaid
flowchart LR
    subgraph Tools["AI coding tools on your Mac"]
        CL["Claude Code"]
        GM["Antigravity CLI / IDE / app"]
        CX["Codex CLI / IDE / app"]
        CR["Cursor + Grok Build CLI"]
    end

    subgraph Hooks["Python hooks (stdlib, always exit 0)"]
        HK["~/.claude/claude-bar, ~/.gemini/gemini-bar,<br/>~/.codex/codex-bar, ~/.cursor/cursor-bar"]
    end

    subgraph Modules["Swift provider modules"]
        M1["ClaudeCore"]
        M2["GeminiCore"]
        M3["CodexCore"]
        M4["CursorCore"]
    end

    subgraph Host["agentbarOS.app (SwiftUI + AppKit)"]
        HUB["Hub: enabled tools and pins"]
        BAR["Menu bar item"]
        PAN["Panel with one tab per tool"]
        SET["Setup assistant and Settings"]
    end

    CL & GM & CX & CR --> HK
    HK --> M1 & M2 & M3 & M4
    CL -. "claude -p /usage" .-> M1
    GM -. "agy usage --json, read-only SQLite" .-> M2
    CX -. "codex app-server, read-only SQLite" .-> M3
    CR -. "grok usage --json, read-only SQLite" .-> M4
    M1 & M2 & M3 & M4 --> HUB
    HUB --> BAR
    HUB --> PAN
    SET -. "setup.py JSON contract" .-> HK
```

### Repository layout

```text
agentbarOS/
├── App/                 # the menu bar app: hub, panel, setup assistant, Settings, setup runner
├── Providers/
│   ├── Claude/          # ClaudeCore module, hook and statusline scripts, setup.py, tests
│   ├── Gemini/          # GeminiCore module, hook and statusline scripts, setup.py, tests
│   ├── Codex/           # CodexCore module, hook script, setup.py, tests
│   └── Cursor/          # CursorCore module, hook script, setup.py, tests
├── scripts/make-icon.swift   # draws the app icon with Core Graphics at build time
├── tests/               # app-level Swift tests, setup contract tests, repository checks
├── docs/ARCHITECTURE.md # module contract, setup protocol, privacy boundaries
├── build.sh             # swiftc build of the modules and the app, ad-hoc signed
├── select-sdk.sh        # picks a macOS SDK that can build SwiftUI
├── install.sh           # install, autostart, update and uninstall
└── SECURITY.md          # security model and how to verify the binary
```

---

## Limitations

- **macOS only.** Built on AppKit and SwiftUI for macOS 13 or later.
- **Window focus, not tab focus.** The app is signed ad hoc on your Mac, so it
  avoids Accessibility permissions (they would reset on every rebuild).
  Clicking a session brings its window forward but cannot pick a tab inside it.
- **Local transcripts only.** Tokens and cost come from files each tool writes
  on your Mac. Chats that leave no local transcript (for example in a desktop
  or web app) still count in the limit percentages, but not in the token totals.
- **Cursor.** The plan quota needs the Grok Build CLI signed in. Older Cursor
  conversations saved before Cursor recorded token counts show 0 tokens rather
  than an estimate.
- **Crowded menu bars.** On a MacBook with a notch, macOS may hide wide menu
  bar items. Pin fewer tools or pick a shorter display option.

---

## Project policy

This repository is public so anyone can read the code and build the app for
personal use. It is maintained by its author alone: pull requests, issues,
discussions and feature requests are not accepted.

## License

[MIT License](LICENSE), Copyright (c) 2026 Marcelo Franco. Third-party notices
are in [NOTICE](NOTICE).

## Trademarks

agentbarOS is an independent personal project. It is not affiliated with,
sponsored by or endorsed by Anthropic, Google, OpenAI, Anysphere or xAI.
Claude, Claude Code, Gemini, Antigravity, Codex, Cursor, Grok and other product
names are trademarks of their owners, used here only to name the tools the app
monitors.
