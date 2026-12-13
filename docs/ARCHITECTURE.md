# agentbarOS architecture

agentbarOS is one macOS menu bar app for the AI coding tools a person uses:
Claude Code, Gemini (Antigravity), Codex and Cursor, in any combination,
including just one. Everything is local: no network calls of its own, no
tokens, no Keychain.

```
App/                      the menu bar app (module: main)
  AgentbarOSApp.swift       @main, menu bar item, panel with one tab per provider
  Priority.swift          pure rules: bar slots, which tab opens (unit tested)
  Providers.swift         ProviderID registry: enabled set, lazy runtimes
  SetupRunner.swift       runs a provider's setup.py and decodes its JSON
  Onboarding*.swift       first-run window + Settings > Tools
Providers/<Name>/
  Sources/*.swift         the provider, compiled as module <Name>Core
  scripts/*.py            hook / statusLine scripts the tool runs
  setup.py                detect / status / plan / install / uninstall (JSON)
  tests/                  the provider's own tests
tests/                    app-level tests (priority rules, setup contract)
build.sh  install.sh      build from source, install to /Applications
```

## 1. Provider module contract (Swift)

Every `Providers/<Name>/Sources` compiles with `-D EMBEDDED` into module
`<Name>Core` and exposes:

| Symbol | Meaning |
| --- | --- |
| `public final class Store: ObservableObject` with `public init()` | does all the provider's work (reading disk, asking its CLI) |
| `public struct PanelView: View` with `public init(store: Store)` | the provider's panel, shown as a tab |
| `Store.hubSnapshot -> HubSnapshot` | `waiting`, `working`, `lastActivity: Date?`, `fiveHourPct: Double?`, `stale` |
| `Store.hubBarImage() -> NSImage` | the provider's own menu bar image |
| `Store.hubChanges -> AnyPublisher<Void, Never>` | fires on any change, icon animation frames included |

A `Store` is only created when its provider is enabled: a disabled provider
costs nothing (no timers, no CLI calls, no file watching).

Preferences: each provider's `UserDefaults` suite is
`io.github.mbcfranco.aistatus.<id>`; the app's own is the bundle id
`io.github.mbcfranco.aistatus`.

Provider ids: `claude`, `gemini`, `codex`, `cursor`.

## 2. Setup contract (`Providers/<Name>/setup.py`)

Run as `/usr/bin/python3 setup.py <command>`; stdlib only; prints exactly one
JSON object on stdout; exit code 0 on success, 1 on failure (the JSON then has
`"ok": false` and `"error"`). `HOME` comes from the environment, so tests run
against a temporary home. The app bundle carries each provider folder in
`Contents/Resources/Providers/<Name>/`.

| Command | Output |
| --- | --- |
| `detect` | `{"ok": true, "installed": bool, "path": str or null, "note": str}`: is the tool on this Mac (CLI binary, app bundle or config dir) |
| `status` | `{"ok": true, "configured": bool, "items": [{"path", "description", "state"}]}`; `state` is `ok`, `missing`, `outdated` or `foreign` (a user's own statusLine/hook we must not touch) |
| `plan` | `{"ok": true, "changes": [{"path", "action", "description"}]}`: what `install` would do; writes nothing |
| `install` | `{"ok": true, "changes": [...], "backups": [path]}`: idempotent |
| `uninstall` | `{"ok": true, "changes": [...], "backups": [path]}`: removes only what agentbarOS added |

Rules every `setup.py` follows:

- Never overwrite a user's own hook or statusLine; report it as `foreign`.
- Validate a config file before touching it; invalid JSON aborts with
  nothing written.
- Back up a file before modifying it (`<file>.aistatus-backup-<UTC stamp>`),
  write atomically (temp file + rename), keep permissions.
- Hook scripts are copied to the provider's state dir (below) so the tool keeps
  working if the repo moves; settings point at that copy.
- Recognize an install made by the older standalone apps (same paths) as
  already configured.

State dirs (unchanged from the standalone apps, so existing data keeps working):
`~/.claude/claude-bar`, `~/.gemini/gemini-bar`, `~/.codex/codex-bar`,
`~/.cursor/cursor-bar`.

## 3. Bar and panel rules

- The bar shows the enabled providers the user pinned, side by side, in the
  fixed order Claude, Gemini, Codex, Cursor; nothing switches on its own.
- An unpinned provider with a session waiting for the user adds a small
  orange dot.
- With one provider enabled there are no tabs: the panel is that provider's.
- The panel opens on a waiting provider, otherwise on the pinned provider with
  the least limit left.

## 4. Privacy

- No network access, no tokens, no Keychain, no reading of auth files.
  Usage comes from each tool's own local CLI or files.
- Cursor reads live sessions from its hooks and asks the signed-in Grok Build
  terminal CLI for plan quota via `grok usage --json` and the account label via
  `grok whoami --format json`. The tab displays the CLI's actual quota period.
  The hub’s five-hour ranking uses only five-hour readings.
- For Cursor token usage and session enrichment, agentbarOS opens Cursor's local
  SQLite stores (`state.vscdb` and `ai-code-tracking.db`) read-only
  (`mode=ro&immutable=1`) and reads only non-secret composer token counts,
  model names, conversation titles, context percentages, and workspace project
  names.
