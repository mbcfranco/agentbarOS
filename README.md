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

## Which provider is on the bar

1. A session **waiting for you** (approval, question): you must act.
2. The provider you **pinned** (pin button in the panel).
3. Among the providers **in use** (working, or activity in the last 30 min):
   the one with the **least limit left** (highest 5h %).
4. Nothing in use: the one with the least limit left overall.
5. Claude.

In use is never ranked by how recent the activity is: each provider's hooks
write at a different rate, so "most recent" would always be the chattiest hook.

The item never rotates on its own, and it does not switch while the panel is
open (the panel is anchored to it).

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
