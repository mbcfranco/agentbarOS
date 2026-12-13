"""Repository hygiene checks for AIStatus (stdlib unittest).

Runs on the files git tracks (`git ls-files`), so it sees exactly what a
public clone would get:

- GitHub workflows: least privilege, actions pinned to a full commit SHA.
- .gitignore keeps build products and caches out of the repository.
- No compiled binaries or .app bundles are tracked.
- No personal data or secrets: e-mail addresses outside an allowlist,
  absolute home-directory paths, or common token / private-key formats.

Provider-specific security invariants live in Providers/<Name>/tests.
"""

import os
import re
import shutil
import subprocess
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOWS_DIR = os.path.join(REPO_ROOT, ".github", "workflows")

# E-mail addresses that may appear in tracked files.
ALLOWED_EMAILS = {"noreply@anthropic.com"}
ALLOWED_EMAIL_DOMAINS = ("users.noreply.github.com", "example.com", "example.org", "example.net")

EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})")
# Retina asset names (icon@2x.png) look like addresses; they are not.
RETINA_RE = re.compile(r"^\d+x\.[A-Za-z]+$")

# /Users/<name> paths reveal a person's account name. "$(...)" or "<you>"
# placeholders do not match, nor does the system-wide /Users/Shared.
HOME_PATH_RE = re.compile(r"/Users/(?!Shared\b)[A-Za-z0-9._-]+")

# Common credential formats. Each needs a realistic length so prose such as
# "a token starting with sk-" does not trip it.
SECRET_PATTERNS = {
    "OpenAI / Anthropic style key": r"\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}",
    "GitHub token": r"\bgh[pousr]_[A-Za-z0-9]{30,}",
    "GitHub fine-grained token": r"\bgithub_pat_[A-Za-z0-9_]{30,}",
    "AWS access key id": r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b",
    "Slack token": r"\bxox[abposr]-[A-Za-z0-9-]{10,}",
    "Google API key": r"\bAIza[0-9A-Za-z_-]{35}",
    "Bearer token": r"\bBearer\s+[A-Za-z0-9._~+/-]{20,}",
    "private key block": r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----",
}

# Tracked files must be source or text. Screenshots under docs/ are fine.
BINARY_EXTENSIONS = (
    ".a", ".o", ".so", ".dylib", ".bundle", ".framework", ".swiftmodule",
    ".dmg", ".pkg", ".zip", ".tar", ".gz", ".tgz", ".xz", ".7z", ".jar",
    ".exe", ".pyc", ".pyo", ".car", ".db", ".sqlite", ".vscdb",
)
ALLOWED_BINARY_EXTENSIONS = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".icns")
MACHO_MAGICS = (
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
)

REQUIRED_FILES = (
    "README.md", "LICENSE", "CONTRIBUTING.md", "CODE_OF_CONDUCT.md",
    "SECURITY.md", "CHANGELOG.md", ".gitignore", ".github/CODEOWNERS",
)


def git(*args):
    return subprocess.run(
        ["git", "-C", REPO_ROOT, *args],
        capture_output=True,
        check=False,
    )


def tracked_files():
    result = git("ls-files", "-z")
    if result.returncode != 0:
        raise unittest.SkipTest("not a git checkout")
    return [p for p in result.stdout.decode("utf-8").split("\0") if p]


def read_bytes(rel):
    path = os.path.join(REPO_ROOT, rel)
    if not os.path.isfile(path):
        return None  # deleted in the working tree but still in the index
    with open(path, "rb") as fh:
        return fh.read()


def is_binary(data):
    return b"\0" in data[:8192]


def text_files():
    """(path, text) for every tracked text file."""
    out = []
    for rel in tracked_files():
        data = read_bytes(rel)
        if data is None or is_binary(data):
            continue
        out.append((rel, data.decode("utf-8", errors="replace")))
    return out


def findings(pattern, files, allow=lambda m: False):
    found = []
    for rel, text in files:
        for lineno, line in enumerate(text.splitlines(), start=1):
            for m in pattern.finditer(line):
                if not allow(m):
                    found.append(f"{rel}:{lineno}: {m.group(0)}")
    return found


@unittest.skipUnless(shutil.which("git"), "git is not installed")
class RepoHygieneTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.files = tracked_files()
        cls.texts = text_files()

    # --- workflows -------------------------------------------------------

    def workflow_files(self):
        return sorted(
            p for p in self.files
            if p.startswith(".github/workflows/") and p.endswith((".yml", ".yaml"))
        )

    def test_workflows_exist(self):
        self.assertTrue(self.workflow_files(), "Expected workflows in .github/workflows/")

    def test_workflows_least_privilege_and_sha_pinning(self):
        uses_re = re.compile(r"^\s*-?\s*uses:\s*([^\s#]+)\s*(#.*)?$")
        sha_pin_re = re.compile(r"^[^@\s]+@[0-9a-f]{40}$")
        version_comment_re = re.compile(r"^#\s*v\d+(\.\d+)*\b")

        for rel in self.workflow_files():
            with open(os.path.join(REPO_ROOT, rel), encoding="utf-8") as fh:
                raw = fh.read()
            lines = [line for line in raw.splitlines() if not line.lstrip().startswith("#")]
            active = "\n".join(lines)

            self.assertNotIn("pull_request_target", active, msg=f"{rel}: never use pull_request_target")
            self.assertRegex(
                active,
                r"(?m)^permissions:\s*\n\s+contents:\s*read\s*$",
                msg=f"{rel}: declare top-level `permissions: contents: read`",
            )
            self.assertNotRegex(active, r"write-all|read-all", msg=f"{rel}: no blanket permissions")
            self.assertNotRegex(
                active, r"(?m)^\s+contents:\s*write", msg=f"{rel}: contents must stay read-only"
            )
            self.assertNotIn("secrets.", active, msg=f"{rel}: CI needs no repository secrets")
            self.assertIn("timeout-minutes:", active, msg=f"{rel}: jobs must set timeout-minutes")

            for idx, line in enumerate(lines):
                m = uses_re.match(line)
                if not m:
                    continue
                ref, comment = m.group(1), (m.group(2) or "")
                self.assertRegex(ref, sha_pin_re, msg=f"{rel}: pin {ref!r} to a full commit SHA")
                self.assertRegex(
                    comment, version_comment_re, msg=f"{rel}: add a `# vX.Y.Z` comment after {ref!r}"
                )
                if ref.startswith("actions/checkout@"):
                    window = "\n".join(lines[idx: idx + 5])
                    self.assertIn(
                        "persist-credentials: false",
                        window,
                        msg=f"{rel}: actions/checkout must set persist-credentials: false",
                    )

    # --- .gitignore and tracked content ----------------------------------

    def test_required_community_files_are_tracked(self):
        missing = [p for p in REQUIRED_FILES if p not in self.files]
        self.assertEqual(missing, [], msg=f"missing tracked files: {missing}")

    def test_gitignore_excludes_build_products_and_caches(self):
        samples = (
            "AIStatus.app/Contents/MacOS/AIStatus",
            "AIStatus.app",
            "Other.app/Contents/Info.plist",
            "build/mod/libClaudeCore.a",
            ".DS_Store",
            "Providers/Gemini/.DS_Store",
            "Providers/Codex/tests/__pycache__/test_scripts.cpython-312.pyc",
            "tests/__pycache__/x.pyc",
        )
        for sample in samples:
            result = git("check-ignore", "-q", "--no-index", sample)
            self.assertEqual(result.returncode, 0, msg=f".gitignore must exclude {sample}")

    def test_no_tracked_binaries_or_app_bundles(self):
        bad = []
        for rel in self.files:
            lower = rel.lower()
            if re.search(r"\.app(/|$)", lower):
                bad.append(f"{rel}: .app bundle")
                continue
            if lower.endswith(BINARY_EXTENSIONS):
                bad.append(f"{rel}: binary or archive extension")
                continue
            data = read_bytes(rel)
            if data is None:
                continue
            if data[:4] in MACHO_MAGICS:
                bad.append(f"{rel}: Mach-O executable")
            elif is_binary(data) and not lower.endswith(ALLOWED_BINARY_EXTENSIONS):
                bad.append(f"{rel}: binary content")
        self.assertEqual(bad, [], msg="\n".join(bad))

    # --- personal data and secrets ---------------------------------------

    def test_no_personal_email_addresses(self):
        def allowed(m):
            address = m.group(0).lower()
            domain = m.group(1).lower()
            return (
                address in ALLOWED_EMAILS
                or any(domain == d or domain.endswith("." + d) for d in ALLOWED_EMAIL_DOMAINS)
                or RETINA_RE.match(domain) is not None
            )

        found = findings(EMAIL_RE, self.texts, allowed)
        self.assertEqual(found, [], msg="e-mail addresses outside the allowlist:\n" + "\n".join(found))

    def test_no_absolute_home_paths(self):
        found = findings(HOME_PATH_RE, self.texts)
        self.assertEqual(found, [], msg="absolute /Users/<name> paths:\n" + "\n".join(found))

    def test_no_secrets(self):
        found = []
        for label, pattern in SECRET_PATTERNS.items():
            for hit in findings(re.compile(pattern), self.texts):
                found.append(f"{hit}  ({label})")
        self.assertEqual(found, [], msg="possible secrets:\n" + "\n".join(found))


if __name__ == "__main__":
    unittest.main()
