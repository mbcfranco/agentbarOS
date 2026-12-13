# AIStatus

A macOS menu bar app that shows the status of the AI coding tools you use:
**Claude Code**, **Gemini (Antigravity)**, **Codex** and **Cursor**, in any
combination, including just one.

At a glance you see which sessions are working or waiting for you, how much of
your usage limits is left, and what your sessions cost. Everything is read
from your own Mac: AIStatus makes no network calls of its own and never
touches your tokens.

AIStatus is installed from source. It is a small Swift/SwiftUI app compiled
with the Command Line Tools, plus a few Python standard-library scripts that
the tools run as hooks.

## Screenshots

<!-- TODO: add light and dark screenshots of the menu bar item and the panel
     (docs/assets/), with no personal data (e-mails, project paths) visible. -->

## Supported tools

| Tool | Sessions | Usage limits | Cost |
| --- | :---: | :---: | :---: |
| Claude Code | ✓ | ✓ | ✓ |
| Gemini (Antigravity) | ✓ | ✓ | ✓ (tokens when a model has no public price) |
| Codex | ✓ | ✓ | ✓ |
| Cursor | ✓ | – | – |

Cursor shows sessions only: its usage lives in Cursor's online dashboard and
would need your login token, which AIStatus does not read.

### Where the data comes from

Each provider reads only what the tool itself already keeps on your Mac or
reports through its own CLI:

| Tool | Data sources |
| --- | --- |
| Claude Code | `claude -p /usage` for limits, Claude Code hooks for session state, and the statusLine payload for the current session |
| Gemini (Antigravity) | the Antigravity statusLine payload, `agy usage --json` for limits, and Antigravity hooks for session state |
| Codex | `codex app-server` (local JSON-RPC over stdio) for limits, the session rollout files Codex writes, and Codex hooks |
| Cursor | Cursor hooks for session state |

## Privacy

- **No network calls of its own.** AIStatus never talks to any server. When a
  limit is needed, it asks the tool's own CLI, which is already on your Mac.
- **No tokens, no Keychain, no auth files.** AIStatus never reads, stores or
  refreshes a login token, never opens the Keychain, and never reads the
  tools' credential files.
- **Local state only.** What the hooks record stays in each tool's own folder
  (`~/.claude/claude-bar`, `~/.gemini/gemini-bar`, `~/.codex/codex-bar`,
  `~/.cursor/cursor-bar`).
- **Auditable.** Static tests in `tests/` and `Providers/<Name>/tests/` fail the
  build if network, Keychain or credential APIs show up in the code.

See [SECURITY.md](SECURITY.md) for the full security model.

## Requirements

- macOS 13 (Ventura) or later, Apple silicon or Intel.
- Command Line Tools for Xcode (full Xcode is not needed):

  ```bash
  xcode-select --install
  ```

- At least one of the supported tools installed.

## Install

```bash
git clone https://github.com/mbcfranco/ai-status.git
cd ai-status
./install.sh              # build and install to /Applications
./install.sh --autostart  # same, and start AIStatus when you log in
```

`./install.sh` builds the app from the source you just cloned (`./build.sh`)
and copies `AIStatus.app` to `/Applications`. Nothing is downloaded and no
prebuilt binary is involved.

### First run

The first time AIStatus opens, it walks you through setup:

1. **Pick your tools.** AIStatus detects which of Claude Code, Gemini
   (Antigravity), Codex and Cursor are on your Mac; you choose the ones to show.
2. **Review the changes.** For each tool you see the exact files AIStatus will
   change (hooks and statusLine entries) and what each change does, before
   anything is written.
3. **Set up.** AIStatus backs up each file it touches
   (`<file>.aistatus-backup-<timestamp>`), writes the changes, and never
   overwrites a hook or statusLine you configured yourself.

You can add or remove tools later in **Settings > Tools**.

## The menu bar

- The menu bar item shows the tools you **pinned**, side by side, always in the
  same order (Claude, Gemini, Codex, Cursor). Nothing switches on its own.
  Use the pin next to the tabs in the panel to pin or unpin a tool.
- If an unpinned tool has a session **waiting for you**, a small **orange dot**
  appears next to the icons.
- Click the item to open the panel, with one tab per tool. It opens on a tool
  that is waiting for you, otherwise on the pinned tool with the least limit
  left. With a single tool enabled there are no tabs.

## Uninstall

```bash
./install.sh --uninstall
```

This removes `AIStatus.app` and its login item. The hooks and statusLine
entries AIStatus added are removed by each tool's setup, which only takes out
what AIStatus wrote and leaves your own configuration alone; the backups it
made are kept.

## FAQ and troubleshooting

**I installed it but I can't see the icon.**
macOS hides menu bar items that don't fit, for example behind the notch or
when an app has many menus open. Quit some menu bar apps, switch to an app with
fewer menus (such as Finder), or use a menu bar manager to reveal it.

**macOS says the app can't be opened (Gatekeeper).**
This is not expected: an app you build locally is not quarantined. If it
happens, make sure you built it with `./install.sh` from a fresh clone rather
than copying an `AIStatus.app` from somewhere else, then open an issue.

**A tool shows no data.**
Open **Settings > Tools** and check that the tool is set up. Most data appears
after the tool's next session starts or its next statusLine refresh.

**Will it touch my own hooks or statusLine?**
No. If a tool already has a hook or statusLine that AIStatus did not add, setup
reports it and leaves it as is.

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for how to
build and test, and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md). Please report
security issues privately as described in [SECURITY.md](SECURITY.md).

How the app is put together: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Credits

The Claude Code provider (`Providers/Claude`) derives from
[ClaudeStatus](https://github.com/rafahsilvestre/ClaudeStatus) by Rafael
Silvestre, released under the MIT License. His copyright and permission notice
is kept in [Providers/Claude/LICENSE](Providers/Claude/LICENSE). See also
[NOTICE](NOTICE).

## License

[MIT](LICENSE), Copyright (c) 2026 Marcelo Franco.

## Trademarks

AIStatus is an independent open-source project. It is not affiliated with,
sponsored by or endorsed by Anthropic, Google, OpenAI or Anysphere. Claude,
Claude Code, Gemini, Antigravity, Codex, Cursor and other product names are
trademarks of their respective owners and are used here only to identify the
tools AIStatus works with.
