# AIStatus

One macOS menu bar item for **Claude Code**, **Gemini (Antigravity)** and
**Codex**, instead of three.

Each provider is its own project, compiled here as a Swift module straight
from its repository:

| Provider | Repository | Module |
| --- | --- | --- |
| Claude Code | `claude-status` (`~/Desktop/ClaudeStatus`) | `ClaudeCore` |
| Gemini | `gemini-status` (`../gemini-status`) | `GeminiCore` |
| Codex | `codex-status` (`../codex-status`) | `CodexCore` |

Each provider's panel is shown as-is in a tab, with its own preferences
(`local.claudebar`, `local.geminibar`, `local.codexbar`), its own hooks and its
own data. AIStatus only decides which provider owns the menu bar item.

## What the bar shows

The single item always shows **two providers side by side** (default Claude +
Gemini), in the fixed order Claude, Gemini, Codex. They never switch on their
own. In the panel, the pin next to the tabs shows or hides the selected
provider on the bar: adding a third replaces the oldest choice.

If the provider off the bar has a session waiting for you, a small orange dot
appears after the two icons.

The panel opens on a waiting provider (even one off the bar), otherwise on the
bar provider with the least limit left (highest 5h %).

## Build and install

```bash
./build.sh            # builds AIStatus.app from each repo's `dev`
./install.sh          # installs, starts on login, turns off the 3 standalone apps
./install.sh --uninstall   # removes AIStatus, turns the 3 apps back on
./tests/run_tests.sh  # priority-rule unit tests
```

`CLAUDE_REF`, `GEMINI_REF`, `CODEX_REF` pick another git ref (default `dev`);
`CLAUDE_REPO`, `GEMINI_REPO`, `CODEX_REPO` another clone. Only committed code
is built (`git archive`), never a half-edited working tree.

The standalone apps are not deleted: their LaunchAgents are disabled, and their
hooks and statusLine scripts keep feeding the data AIStatus reads.
