## Summary

What changed and why. Link the issue it closes, if any.

## Guarantees

- [ ] No network calls, Keychain access or credential/auth-file reads added.
- [ ] No third-party dependencies (Apple frameworks and Python stdlib only).
- [ ] Hook and statusLine scripts still always exit 0 and never block the tool.
- [ ] `setup.py` still never overwrites a user's own hook or statusLine.
- [ ] No personal paths, real e-mail addresses, tokens or built `.app` bundles in the diff.

## Verification

- [ ] `./build.sh`
- [ ] `./tests/run_tests.sh` and `Providers/<Name>/tests/run_swift_tests.sh` where present
- [ ] `python3 -m unittest discover -s tests` at the root and in each `Providers/<Name>` with tests
- [ ] `shellcheck -S warning` on the shell scripts touched
- [ ] Docs updated (`README.md`, `docs/ARCHITECTURE.md`, `SECURITY.md`, `CHANGELOG.md`) if behavior changed
