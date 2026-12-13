# AIStatus

A macOS menu bar app that shows the status of the AI coding tools you use:
**Claude Code**, **Gemini (Antigravity)**, **Codex** and **Cursor**, in any
combination, including just one.

At a glance you see which sessions are working or waiting for you, how much of
your usage limits is left, and the estimated cost of your sessions. Everything is read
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
| Codex | ✓ | ✓ | ✓ (tokens when a model has no public price) |
| Cursor | ✓ | ✓ (through the Grok Build CLI) | CSV import (tokens and reported cost) |

### Where the data comes from

Each provider reads only what the tool itself already keeps on your Mac or
reports through its own CLI:

| Tool | Data sources |
| --- | --- |
| Claude Code | Hooks and statusLine for sessions. Limits from `claude -p /usage`, the Claude Code usage cache, the Claude desktop app's local usage history, and statusLine snapshots. Cost from local project transcripts. |
| Gemini (Antigravity) | Hooks and statusLine for sessions. Limits from `agy usage --json`, statusLine snapshots, and the Antigravity IDE and desktop app's local SQLite state. Cost from local Antigravity transcripts. |
| Codex | Hooks and local SQLite thread metadata for sessions. Limits from `codex app-server` (local JSON-RPC over stdio) and rollout logs. Cost from local rollout logs. |
| Cursor | Hooks for live sessions. The signed-in Grok Build CLI for plan quota. A Cursor Usage CSV you select for historical tokens and reported cost. |

### Cursor usage

With the Grok Build terminal CLI installed and signed in, AIStatus polls
`grok usage --json` to show the account’s quota period, percentage used, and
reset date for the shared plan pool used by Grok 4.7 and Composer 2.5.
The CLI handles sign-in. Select **Grok Build plan quota** in the
**Menu bar** menu to show the percentage in the menu bar.

Export a CSV from Cursor’s Usage dashboard, then use **Import CSV…** in the
Cursor account menu. The history shows Grok 4.7 and Composer 2.5 by default.
Select **All models** in the same menu to include the rest of the export.
The panel shows tokens and reported costs by model for today, the last seven
days, or the last 30 days. It shows a project breakdown if the export includes
project or repository names.
When the export supplies no cost, the panel shows tokens. The **Menu bar** menu
can show today’s imported tokens or reported cost alongside the Cursor icon.
[Cursor Usage dashboard](https://cursor.com/dashboard/usage)

Use **Replace CSV…** to refresh the report with a new export. Each import replaces
the previous snapshot, so overlapping exports never double count. AIStatus keeps
daily model and project totals locally.

## Privacy

- **No network calls of its own.** AIStatus never talks to any server. When a
  limit is needed, it asks the tool's own CLI, which is already on your Mac.
- **No tokens, no Keychain, no auth files.** AIStatus never reads, stores or
  refreshes a login token, never opens the Keychain, and never reads the
  tools' credential files.
- **Local state only.** What the hooks record stays in each tool's own folder
  (`~/.claude/claude-bar`, `~/.gemini/gemini-bar`, `~/.codex/codex-bar`,
  `~/.cursor/cursor-bar`).
- **Auditable.** CI runs source checks and audits the built binary for network,
  Keychain and credential access.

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

`./install.sh` builds the app from the source you just cloned (`./build.sh`),
copies `AIStatus.app` to `/Applications` and starts it. Nothing is downloaded
and no prebuilt binary is involved.

If you still run older standalone status apps, add `--migrate-legacy` to stop
and disable their LaunchAgents while keeping their plist files.

### First run

The first time AIStatus opens, it walks you through setup:

1. **Tools.** AIStatus preselects the installed tools it detects. Choose which
   tools to enable.
2. **Setup.** Review the files and changes planned for each tool. You can set
   up one tool at a time, choose **Set up all**, or skip setup for now. AIStatus
   backs up existing configuration files before editing them
   (`<file>.aistatus-backup-<timestamp>`) and preserves your own hooks and statusLine.
3. **Menu bar.** Choose which enabled tools to pin, then click **Finish**.

Open the panel's gear and go to **Settings > Tools** to enable or disable tools
or run the setup assistant again. Use **Set up…** or **Remove hooks…** to change
a tool's integration, then review and confirm the changes.

## The menu bar

- The menu bar item shows the tools you **pinned**, side by side, always in the
  same order (Claude, Gemini, Codex, Cursor). Nothing switches on its own.
  Use the pin next to the tabs in the panel to pin or unpin a tool.
- If an unpinned tool has a session **waiting for you**, a small **orange dot**
  appears next to the icons.
- Click the item to open the panel, with one tab per tool. It opens on the
  most recent tool waiting for you. Otherwise, it prefers pinned tools that are
  working or were active in the last 30 minutes and ranks them by remaining
  five-hour quota, using fresh readings first. With a single tool enabled there
  are no tabs.

## Uninstall

```bash
./install.sh --uninstall
```

This removes `AIStatus.app` and its login LaunchAgent. By default, it also
removes the hooks, statusLine entries and copied scripts that AIStatus installed.
Your own configuration, configuration backups, recorded session data and imported usage totals are kept.
Restart any open tool sessions to unload the hooks. Use `--uninstall --keep-hooks`
to keep the tool integrations in place.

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
