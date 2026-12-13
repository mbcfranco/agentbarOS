# Security Policy

## Scope

agentbarOS is a personal macOS menu bar utility built from source. Everything runs locally on your Mac with no external telemetry, no bundled binaries, and no third-party dependencies.

## Security model

agentbarOS is designed to stay small enough to audit in one sitting:

- **No network access of its own.** No `URLSession`, `CFNetwork`, `Network`
  framework, `urllib`, `http`, or `socket`. Usage limits come from each tool's
  own CLI already installed on your Mac (`claude -p /usage`, `agy usage --json`,
  `codex app-server`, `grok usage --json`).
- **No tokens, no Keychain, no auth files.** The app never links the
  `Security` framework, never calls `/usr/bin/security`, and never reads the
  tools' credential files.
- **No third-party dependencies and no prebuilt binaries.** Swift uses Apple
  system frameworks (`SwiftUI`, `AppKit`, `CryptoKit`, `SQLite3`); Python uses
  the standard library only. You compile the app yourself with `./build.sh`.
- **Careful with your config.** Each provider's `setup.py` previews exact file
  changes before writing, validates JSON before modifying anything, creates
  timestamped backups, writes atomically with owner-only permissions (`0700`
  dirs / `0600` files), and never overwrites a hook or `statusLine` it did not
  add.
- **Read-only access to tool databases.** Where a provider reads a tool's
  SQLite state (`state.vscdb`, `state_5.sqlite`, `ai-code-tracking.db`), it
  always opens it read-only (`mode=ro&immutable=1`) and reads only non-secret
  metadata (token counts, model names, titles, workspace paths, and status).
- **Non-blocking hooks.** Hook and `statusLine` scripts always exit `0` and
  never approve, block, or steer actions on a tool's behalf.
- **Zero Accessibility (TCC) permissions.** Clicking a session reveals its
  editor window using read-only `/bin/ps` + `/usr/sbin/lsof` (only on click)
  and `NSWorkspace`, without requesting Accessibility access.

## Automated checks

CI (`.github/workflows/ci.yml` and `.github/workflows/codeql.yml`) enforces:

- Static security tests per provider (`Providers/<Name>/tests/test_security.py`):
  Python AST import allowlists, no dynamic code execution, no network, Keychain,
  or credential APIs in the Swift sources, and read-only SQLite invariants.
- Repository hygiene (`tests/test_repo_hygiene.py`): least-privilege,
  SHA-pinned workflows; no tracked binaries; no personal paths, e-mail
  addresses, or token formats in tracked files.
- Mach-O binary audit (`nm` + `strings`) verifying no Keychain or network
  symbols exist in the compiled `agentbarOS.app`.
- ShellCheck on every shell script, gitleaks secret scanning, and GitHub CodeQL
  analysis on Python scripts and workflow definitions.

## Diagnostic files

Some providers can write raw hook payloads to a `debug.jsonl` file in their
state folder when you manually create a `DEBUG` file there for troubleshooting.
Those payloads can include prompts and workspace paths: always delete both
`DEBUG` and `debug.jsonl` when finished.
