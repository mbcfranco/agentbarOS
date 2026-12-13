# Changelog

All notable changes to agentbarOS are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - Unreleased

First public release.

### Added

- One macOS menu bar item for Claude Code, Gemini (Antigravity), Codex and
  Cursor, in any combination, including just one.
- Sessions for every tool; usage limits and cost for Claude Code, Gemini and
  Codex (Gemini shows tokens when a model has no public price). Cursor shows
  sessions only.
- Pinned tools shown side by side in a fixed order, with an orange dot when an
  unpinned tool has a session waiting for you.
- First-run onboarding: pick your tools, review the exact config changes, then
  set up. Tools can be added or removed later in Settings > Tools.
- Install from source with `./install.sh` (`--autostart` to start on login,
  `--uninstall` to remove).
- Privacy by design: no network calls of its own, no tokens, no Keychain, no
  reading of auth files.
- CI on macOS: build, Swift and Python tests, provider security invariants,
  repository hygiene checks, ShellCheck, gitleaks secret scan and CodeQL.

### Credits

- The Claude Code provider derives from
  [ClaudeStatus](https://github.com/rafahsilvestre/ClaudeStatus) by Rafael
  Silvestre (MIT).
