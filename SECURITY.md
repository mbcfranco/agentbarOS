# Security Policy

## Supported versions

AIStatus is installed from source. Security fixes land on `main`; please
update to the latest `main` before reporting.

## Reporting a vulnerability

Please report security and privacy issues **privately** through GitHub
Security Advisories:

1. Go to the repository's **Security** tab and choose **Report a
   vulnerability** (or open
   <https://github.com/mbcfranco/ai-status/security/advisories/new>).
2. Describe the issue, the steps to reproduce it, your macOS version and
   architecture, and the affected part (`App/`, `Providers/<Name>/`,
   `install.sh`, `build.sh` or `.github/`).

Do **not** open a public issue or pull request with exploit details, and never
attach logs that contain prompts, project paths, e-mail addresses or tokens.

You can expect an acknowledgement within a few days. We will work with you on a
fix and agree on a disclosure date before anything is published.

## Security model

AIStatus is meant to be small enough to audit in one sitting:

- **No network access of its own.** No `URLSession`, `CFNetwork`, `Network`
  framework, `urllib`, `http` or `socket`. Usage limits come from each tool's
  own CLI on your Mac (`claude -p /usage`, `agy usage --json`,
  `codex app-server`, `grok usage --json`).
- **No tokens, no Keychain, no auth files.** The app never links the
  `Security` framework, never calls `/usr/bin/security`, and never reads the
  tools' credential files. Cursor token usage is read locally from Cursor's
  SQLite composer metadata (`mode=ro&immutable=1`), reading only non-secret
  token counts, model names, titles, and project names.
- **No third-party dependencies and no prebuilt binaries.** Swift uses Apple
  system frameworks; Python uses the standard library. You compile the app
  yourself with `./build.sh`.
- **Careful with your config.** `setup.py` shows the exact changes before
  writing, validates each config file, backs it up, writes atomically, keeps
  file permissions, and never overwrites a hook or statusLine it did not add.
- **Read-only access to tool databases.** Where a provider reads a tool's
  SQLite state, it opens it read-only (`mode=ro&immutable=1`) and reads only
  non-secret metadata.
- **Non-blocking hooks.** Hook and statusLine scripts always exit 0 and never
  approve or block an action on the tool's behalf.

## Automated checks

Every pull request runs `.github/workflows/ci.yml`:

- Static security tests per provider (`Providers/<Name>/tests/test_security.py`):
  Python import allowlists, no dynamic code execution, no network, Keychain or
  credential APIs in the Swift sources.
- Repository hygiene (`tests/test_repo_hygiene.py`): least-privilege,
  SHA-pinned workflows; no tracked binaries; no personal paths, e-mail
  addresses or token formats in tracked files.
- An audit of the built binary for Keychain and network symbols.
- ShellCheck on every shell script and a gitleaks secret scan of the history.
- CodeQL analysis of the Python code and the workflows.

## Diagnostic files

Some providers can write raw hook payloads to a `debug.jsonl` file in their
state folder when you create a `DEBUG` file there for troubleshooting. Those
payloads can include prompts and project paths: delete both files when you are
done, and never attach `debug.jsonl` to a public issue.
