# Contributing to AIStatus

Thanks for helping. By taking part in this project you agree to follow the
[Code of Conduct](CODE_OF_CONDUCT.md). Security issues go through the private
process in [SECURITY.md](SECURITY.md), never a public issue.

Start with [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): it describes the
layout (`App/`, `Providers/<Name>/`), the Swift module contract every provider
implements and the `setup.py` contract.

## Ground rules

Every change keeps these guarantees (most are enforced by tests and CI):

1. **No network calls of its own.** No `URLSession`, `CFNetwork`, `Network`,
   `urllib`, `http` or `socket`. Usage comes from each tool's own local CLI or
   files.
2. **No tokens, no Keychain, no auth files.** Never link `Security`, call
   `SecItem*` or `/usr/bin/security`, or read a tool's credential files.
3. **No dependencies.** Swift uses Apple system frameworks only; Python uses
   the standard library only. Nothing is downloaded at build time.
4. **Never block the tool.** Hook and statusLine scripts always exit 0 and
   never return a decision that blocks or auto-approves an action.
5. **Respect the user's config.** `setup.py` never overwrites a hook or
   statusLine it did not add, validates a file before touching it, backs it up
   and writes atomically.
6. **English UI.** User-facing strings are English.
7. **No personal data.** No real e-mail addresses, `/Users/<name>` paths,
   tokens or account ids in code, tests or docs. Use `example.com` addresses
   in fixtures.

## Build and test

You need macOS 13+ and the Command Line Tools (`xcode-select --install`).

```bash
# Build AIStatus.app in the repository folder
./build.sh

# App-level Swift tests (bar and panel rules)
./tests/run_tests.sh

# App-level Python tests, including repository hygiene
python3 -m unittest discover -s tests -v

# Each provider's Python tests (scripts, setup, security invariants)
for dir in Providers/*/; do
  if [ -d "$dir/tests" ]; then
    (cd "$dir" && python3 -m unittest discover -s tests -v)
  fi
done

# Each provider's Swift tests, where present
for script in Providers/*/tests/run_swift_tests.sh; do
  if [ -f "$script" ]; then "$script"; fi
done

# Shell lint (CI runs this too; install with `brew install shellcheck`)
git ls-files -z '*.sh' | xargs -0 shellcheck -S warning
```

To try your build, quit any running AIStatus and open the freshly built
`AIStatus.app`, or run `./install.sh` to install it to `/Applications`.

## Branches and pull requests

- `main` is the released branch; `dev` collects work before a release.
- Create a topic branch from `dev` (for example `fix/short-description` or
  `feat/short-description`) and open the pull request against `dev`.
- Keep pull requests small and focused, with a clear description of what
  changed and why. Add or update tests with the change.
- Update `README.md`, `docs/ARCHITECTURE.md`, `SECURITY.md` or `CHANGELOG.md`
  when behavior, the security model or user-facing text changes.
- CI must pass. Every pull request is reviewed by the maintainer
  (`.github/CODEOWNERS`) before it is merged.

## Adding or changing a provider

- Keep the provider self-contained in `Providers/<Name>/` with its own
  `tests/`, following the module and setup contracts in
  `docs/ARCHITECTURE.md`.
- Add a `tests/test_security.py` like the existing providers so the privacy
  guarantees are checked for the new code.
- Model prices: only add a price with a link to the vendor's official pricing
  page in the pull request; when no public price exists, show tokens instead
  of guessing.

## Pull request checklist

- [ ] `./build.sh` succeeds.
- [ ] `./tests/run_tests.sh` and every provider's `tests/run_swift_tests.sh` pass.
- [ ] `python3 -m unittest discover -s tests` passes at the root and in each
      `Providers/<Name>` that has tests.
- [ ] `shellcheck` is clean on the shell scripts you touched.
- [ ] No network, Keychain or credential access was added.
- [ ] No personal paths, real e-mail addresses, tokens or built `.app` bundles
      in the diff.
