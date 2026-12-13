# AIStatus

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black?logo=apple)](https://github.com/mbcfranco/ai-status)
[![Zero Dependencies](https://img.shields.io/badge/dependencies-zero-brightgreen)](#requirements--dependencies)
[![Swift + Python stdlib](https://img.shields.io/badge/stack-SwiftUI%20%2B%20AppKit%20%2B%20SQLite3-blue)](#architecture)

> **Personal public repository** — source code is publicly readable for portfolio reference and personal local builds. This project is maintained solely by the author and does not accept external pull requests or issues. See [Maintenance & Usage Policy](#maintenance--usage-policy).

A native macOS menu bar app that unifies live session status, usage limits, and local token/cost analytics across **Claude Code**, **Gemini (Antigravity)**, **Codex**, and **Cursor** — in any combination, from a single tool to all four.

Everything runs locally on your Mac with **zero third-party dependencies**, **zero direct network requests**, **zero Keychain prompts**, and **zero prebuilt binaries**. You compile it directly from source in ~15 seconds with Apple's Command Line Tools.

---

## What Was Built

- **Unified 4-in-1 menu bar hub**: embeds [ClaudeStatus](https://github.com/mbcfranco/claude-status), [GeminiStatus](https://github.com/mbcfranco/gemini-status), [CodexStatus](https://github.com/mbcfranco/codex-status), and a native Cursor provider as isolated static Swift modules (`ClaudeCore`, `GeminiCore`, `CodexCore`, `CursorCore`).
- **Lazy provider runtimes**: disabled tools allocate zero stores, zero timers, zero CLI polls, and zero disk scans.
- **Consistent fixed-size popover UI**: switching between Claude, Gemini, Codex, and Cursor keeps identical window dimensions, position, header alignment, card formatting, interactive daily sparklines with hover details, and footer controls.
- **Multi-account awareness**: tracks multiple accounts on Claude, Gemini, and Codex with inline aliases, hide/show controls, and per-account breakdowns.
- **Built-in onboarding & safe setup runner**: detects installed tools, previews exact config edits before writing, creates timestamped backups, preserves user-owned hooks and `statusLine` entries, and cleanly uninstalls only what AIStatus added.
- **Pure-vector macOS app icon**: `scripts/make-icon.swift` draws the monochrome 2×2 provider grid (`Claude`, `Codex`, `Antigravity`, `Cursor`) on an all-black macOS squircle via Core Graphics and compiles `AppIcon.icns` at build time.
- **Automated test & security suite**: pure Swift unit tests, cross-language Python ↔ Swift contract tests, Python AST security allowlists, repository hygiene checks, ShellCheck, CodeQL, and Mach-O binary audits.

---

## Supported Tools & Data Sources

| Tool | Live Sessions | Usage Limits | Tokens & Cost | Local Data Sources |
| --- | :---: | :---: | :---: | --- |
| **Claude Code** | ✓ | ✓ (`5h` + `7d`) | ✓ (cost + tokens) | Hooks & `statusLine`, `claude -p /usage`, `~/.claude.json` usage cache, Claude Desktop local `plan-usage-history.json`, and local `~/.claude/projects/**/*.jsonl` transcripts. |
| **Gemini (Antigravity)** | ✓ | ✓ (`5h` + `7d`, Gemini + 3P) | ✓ (cost + tokens) | Hooks & `statusLine`, `agy usage --json`, read-only Antigravity `state.vscdb`, and local `~/.gemini/*/brain/**/transcript.jsonl` transcripts. |
| **Codex** | ✓ | ✓ (`5h` + `7d` + extras) | ✓ (cost + tokens) | Hooks, local read-only `~/.codex/state_5.sqlite`, `codex app-server --listen stdio://` JSON-RPC, and `~/.codex/sessions/**/*.jsonl` rollouts. |
| **Cursor** | ✓ | ✓ (plan quota) | ✓ (tokens by model & project) | Hooks, signed-in Grok Build CLI (`grok usage --json`, `grok whoami --format json`), and read-only Cursor SQLite (`state.vscdb` + `ai-code-tracking.db`) for automatic token tracking (focusing on Grok 4.7 and Composer by default, or all models). |

---

## Architecture

Each provider lives under `Providers/<Name>/` and compiles with `-D EMBEDDED` into a static Swift module exposing a uniform `HubSnapshot`, `hubBarImage()`, `hubChanges`, and `PanelView` contract. The host app (`App/`) coordinates menu bar slots, tab priority, onboarding, and setup orchestration without coupling to any provider's internals. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for full details.

```mermaid
flowchart LR
    subgraph Tools["Local AI Coding Tools (Already Installed)"]
        CL["Claude Code CLI & App"]
        GM["Antigravity CLI / IDE / App"]
        CX["Codex CLI / IDE / App"]
        CR["Cursor IDE & Grok Build CLI"]
    end

    subgraph Adapters["Non-Blocking Python Stdlib Hooks (Exit 0)"]
        HK["~/.*/{claude,gemini,codex,cursor}-bar/"]
    end

    subgraph Modules["Static Swift Modules (-D EMBEDDED)"]
        M1["ClaudeCore"]
        M2["GeminiCore"]
        M3["CodexCore"]
        M4["CursorCore"]
    end

    subgraph Host["AIStatus.app (SwiftUI + AppKit)"]
        HUB["Hub & Priority Rules"]
        BAR["Composed Menu Bar Item"]
        PAN["Fixed-Size Tabbed Popover"]
        SET["Onboarding & SetupRunner"]
    end

    CL --> HK
    GM --> HK
    CX --> HK
    CR --> HK

    HK --> M1 & M2 & M3 & M4
    CL -. "claude -p /usage" .-> M1
    GM -. "agy usage --json + RO SQLite" .-> M2
    CX -. "codex app-server + RO SQLite" .-> M3
    CR -. "grok usage --json + RO SQLite" .-> M4

    M1 & M2 & M3 & M4 --> HUB
    HUB --> BAR
    HUB --> PAN
    SET -. "setup.py JSON contract" .-> HK
```

### Repository Layout

```text
ai-status/
├── App/                      # Menu bar host app (Hub, Priority, Onboarding, Settings, SetupRunner)
├── Providers/
│   ├── Claude/               # ClaudeCore Swift module + hook/statusline/setup.py + tests
│   ├── Gemini/               # GeminiCore Swift module + hook/statusline/setup.py + tests
│   ├── Codex/                # CodexCore Swift module + hook/setup.py + tests
│   └── Cursor/               # CursorCore Swift module + hook/setup.py + tests
├── scripts/
│   └── make-icon.swift       # Core Graphics generator for the 2x2 AppIcon.icns
├── tests/                    # App-level Swift tests, setup contract tests, repo hygiene tests
├── docs/ARCHITECTURE.md      # Module contract, setup protocol, and privacy boundaries
├── build.sh                  # Direct swiftc static-module build + ad-hoc codesign
├── select-sdk.sh             # macOS SDK compatibility probe (Command Line Tools / Xcode)
├── install.sh                # Build, install to /Applications, optional LaunchAgent, uninstall
└── SECURITY.md               # Security guarantees & binary verification model
```

---

## Requirements & Dependencies

- **Operating System**: macOS 13 (Ventura) or later (Apple Silicon or Intel).
- **Build Toolchain**: Apple Command Line Tools (`xcode-select --install`). Full Xcode is not required.
- **Runtime Dependencies**: **None** (zero Homebrew packages, zero Swift Package Manager dependencies, zero PyPI packages).
  - Swift links strictly against Apple system frameworks: `SwiftUI`, `AppKit`, `CryptoKit`, and system `libsqlite3`.
  - Hook and setup scripts use Python 3's standard library only.
- **Monitored Tools**: At least one of Claude Code, Antigravity (`agy`), Codex (`codex`), or Cursor (plus optional `grok` CLI for Cursor plan quota) installed and signed in on your Mac.

---

## Installation & Usage

```bash
git clone https://github.com/mbcfranco/ai-status.git
cd ai-status

./install.sh              # compile from source, install to /Applications, and launch
./install.sh --autostart  # same, plus LaunchAgent to start on login
```

### First Run

1. **Tools**: AIStatus detects installed tools and lets you toggle which ones to enable.
2. **Setup**: Review every planned file edit before applying; existing user hooks and `statusLine` entries are preserved untouched, and configs are backed up (`<file>.aistatus-backup-<timestamp>`).
3. **Menu Bar**: Pin any subset of enabled tools side by side (fixed order: Claude, Gemini, Codex, Cursor). Unpinned tools with a session waiting for you surface an orange dot next to the icons.

### Updating & Uninstalling

```bash
git pull
./install.sh --autostart      # rebuild and update /Applications/AIStatus.app

./install.sh --uninstall      # remove app, LaunchAgent, and AIStatus hooks/scripts
./install.sh --uninstall --keep-hooks
```

### Running Tests Locally

```bash
./tests/run_tests.sh
./Providers/Gemini/tests/run_swift_tests.sh
./Providers/Codex/tests/run_swift_tests.sh
./Providers/Cursor/tests/run_swift_tests.sh
python3 -m unittest discover -s tests -v
python3 -m unittest discover -s Providers/Claude/tests -v
python3 -m unittest discover -s Providers/Gemini/tests -v
python3 -m unittest discover -s Providers/Codex/tests -v
python3 -m unittest discover -s Providers/Cursor/tests -v
```

---

## Limitations

- **macOS 13+ only**: built directly on AppKit (`MenuBarExtra`, `NSWorkspace`, Core Graphics) and SwiftUI for macOS; not cross-platform.
- **Ad-hoc code signing (no Accessibility/TCC API)**: because the app is compiled and ad-hoc signed locally, it intentionally avoids macOS Accessibility permissions (which break on every local rebuild). Clicking a session focuses the matching editor window rather than switching to a specific inner tab.
- **Local transcript boundaries**: token and cost analytics rely strictly on local files written by each tool. Web chats and desktop chats that do not write local JSONL transcripts (e.g., Claude Desktop / Antigravity App chats without transcripts) contribute to quota percentages but not local transcript token totals.
- **Cursor quota & tokens**: Cursor's plan quota percentage relies on the signed-in Grok Build CLI (`grok usage --json`). Token totals are read from Cursor's local `state.vscdb` (`promptTokenBreakdown` / `contextTokensUsed`), so older conversations created before Cursor persisted token breakdowns report `0` tokens rather than fabricated estimates.
- **Codex hook trust**: after setup, Codex CLI requires running `/hooks` once to trust newly added local hooks (quota and SQLite analytics still work immediately).
- **Menu bar overflow**: on notched MacBooks with crowded menu bars, macOS may hide wider status items behind the notch unless you unpin tools or select compact display modes.

---

## Security & Privacy

- **Zero network calls**: no `URLSession`, `CFNetwork`, `Network`, `urllib`, `http`, or `socket` anywhere in the app or scripts.
- **Zero credentials & zero Keychain**: never links `Security`, never calls `/usr/bin/security`, and never reads auth/OAuth/cookie files.
- **Read-only SQLite**: external tool databases are always opened with `mode=ro&immutable=1`.
- **Auditable binary**: after running `./build.sh`, you can verify directly:

```bash
BIN="AIStatus.app/Contents/MacOS/AIStatus"
strings "$BIN" | grep -iE 'https?://' | sort -u || echo "no URLs — ok"
nm -u "$BIN" | grep -iE 'SecItem|SecKeychain|URLSession|CFNetwork|NWConnection' || echo "clean — ok"
```

See [SECURITY.md](SECURITY.md) for the complete security model.

---

## Maintenance & Usage Policy

This repository is published publicly so recruiters, peers, and macOS users can inspect the engineering and build the app locally for personal use.

- **Not accepting contributions**: pull requests, issues, discussions, and feature requests are not accepted.
- **Sole maintainer**: only the repository owner updates and maintains this codebase.
- **Standalone repos**: the individual single-tool precursors are also publicly available as [ClaudeStatus](https://github.com/mbcfranco/claude-status), [GeminiStatus](https://github.com/mbcfranco/gemini-status), and [CodexStatus](https://github.com/mbcfranco/codex-status).

---

## Credits & License

- The Claude Code provider (`Providers/Claude`) derives from [ClaudeStatus](https://github.com/rafahsilvestre/ClaudeStatus) by [Rafael Silvestre](https://github.com/rafahsilvestre), released under the MIT License. His original copyright and permission notice are preserved in [Providers/Claude/LICENSE](Providers/Claude/LICENSE) and [NOTICE](NOTICE).
- Released under the [MIT License](LICENSE), Copyright (c) 2026 Marcelo Franco.

## Trademarks

AIStatus is an independent personal project. It is not affiliated with, sponsored by, or endorsed by Anthropic, Google, OpenAI, Anysphere, or xAI. Claude, Claude Code, Gemini, Antigravity, Codex, Cursor, Grok, and other product names are trademarks of their respective owners and are used solely to identify the tools this app monitors.
