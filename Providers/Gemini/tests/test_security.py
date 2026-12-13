"""Static security-invariant tests for GeminiStatus.

These tests enforce the project's core security guarantees on every local run
and every GitHub pull request so malicious or accidental regressions (network
calls, Keychain/token access, dynamic code execution, or unsafe imports) are
blocked automatically before review.
"""

import ast
import os
import re
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES_DIR = os.path.join(REPO_ROOT, "Sources")
SCRIPTS_DIR = os.path.join(REPO_ROOT, "scripts")

ALLOWED_SCRIPT_IMPORTS = {
    "hook.py": {"base64", "json", "os", "re", "sqlite3", "sys", "time"},
    "statusline.py": {"hashlib", "json", "math", "os", "re", "sys", "time"},
}

FORBIDDEN_PYTHON_CALLS = {
    "eval",
    "exec",
    "compile",
    "__import__",
}

FORBIDDEN_OS_ATTRS = {
    "system",
    "popen",
    "execl",
    "execle",
    "execlp",
    "execlpe",
    "execv",
    "execve",
    "execvp",
    "execvpe",
    "spawnl",
    "spawnle",
    "spawnlp",
    "spawnlpe",
    "spawnv",
    "spawnve",
    "spawnvp",
    "spawnvpe",
    "fork",
}

FORBIDDEN_SWIFT_IMPORTS = {
    "Security",
    "Network",
    "CFNetwork",
    "WebKit",
    "SafariServices",
    "LocalAuthentication",
}

FORBIDDEN_SWIFT_CODE_PATTERNS = [
    r"\bURLSession\b",
    r"\bNSURLConnection\b",
    r"\bSecItem[A-Za-z]+\b",
    r"\bSecKeychain[A-Za-z]*\b",
    r"/usr/bin/security",
    r"oauth_creds\.json",
    r"mcp_oauth_tokens\.json",
    r"antigravityUnifiedStateSync\.oauthToken",
    r"https?://",
]

FORBIDDEN_PYTHON_CODE_PATTERNS = [
    r"/usr/bin/security",
    r"oauth_creds\.json",
    r"mcp_oauth_tokens\.json",
    r"antigravityUnifiedStateSync\.oauthToken",
    r"Bearer\s+[A-Za-z0-9._-]+",
    r"https?://",
]


def strip_swift_comments(source):
    """Remove // and /* */ comments while preserving string literals."""
    out = []
    i = 0
    n = len(source)
    in_str = False
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(source[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
        elif ch == '"':
            in_str = True
            out.append(ch)
            i += 1
        elif ch == "/" and nxt == "/":
            while i < n and source[i] != "\n":
                i += 1
        elif ch == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (source[i] == "*" and source[i + 1] == "/"):
                i += 1
            i += 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def strip_python_docstrings_and_comments(source):
    """Return executable Python code without module/func docstrings or # comments."""
    tree = ast.parse(source)
    docstring_lines = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            if (
                node.body
                and isinstance(node.body[0], ast.Expr)
                and isinstance(node.body[0].value, ast.Constant)
                and isinstance(node.body[0].value.value, str)
            ):
                stmt = node.body[0]
                for ln in range(stmt.lineno, (stmt.end_lineno or stmt.lineno) + 1):
                    docstring_lines.add(ln)
    kept = []
    for idx, line in enumerate(source.splitlines(), start=1):
        if idx in docstring_lines:
            continue
        stripped = line.lstrip()
        if stripped.startswith("#"):
            continue
        kept.append(line)
    return "\n".join(kept)


class SecurityInvariantTests(unittest.TestCase):
    def test_python_scripts_strict_import_allowlist(self):
        for filename, allowed in ALLOWED_SCRIPT_IMPORTS.items():
            path = os.path.join(SCRIPTS_DIR, filename)
            with open(path, encoding="utf-8") as fh:
                tree = ast.parse(fh.read(), filename=path)

            found_imports = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    for alias in node.names:
                        found_imports.add(alias.name.split(".")[0])
                elif isinstance(node, ast.ImportFrom):
                    if node.module:
                        found_imports.add(node.module.split(".")[0])

            disallowed = found_imports - allowed
            self.assertEqual(
                disallowed,
                set(),
                msg=f"{filename} imports disallowed module(s): {sorted(disallowed)}",
            )

    def test_python_scripts_forbid_dynamic_execution_and_shell_spawning(self):
        for filename in ALLOWED_SCRIPT_IMPORTS:
            path = os.path.join(SCRIPTS_DIR, filename)
            with open(path, encoding="utf-8") as fh:
                tree = ast.parse(fh.read(), filename=path)

            for node in ast.walk(tree):
                if isinstance(node, ast.Call):
                    if isinstance(node.func, ast.Name):
                        self.assertNotIn(
                            node.func.id,
                            FORBIDDEN_PYTHON_CALLS,
                            msg=f"{filename}:{node.lineno} calls forbidden builtin {node.func.id}()",
                        )
                    elif isinstance(node.func, ast.Attribute):
                        if (
                            isinstance(node.func.value, ast.Name)
                            and node.func.value.id == "os"
                        ):
                            self.assertNotIn(
                                node.func.attr,
                                FORBIDDEN_OS_ATTRS,
                                msg=f"{filename}:{node.lineno} calls forbidden os.{node.func.attr}()",
                            )

    def test_python_scripts_no_credentials_or_urls_in_executable_code(self):
        for filename in ALLOWED_SCRIPT_IMPORTS:
            path = os.path.join(SCRIPTS_DIR, filename)
            with open(path, encoding="utf-8") as fh:
                code = strip_python_docstrings_and_comments(fh.read())
            for pattern in FORBIDDEN_PYTHON_CODE_PATTERNS:
                match = re.search(pattern, code, re.IGNORECASE)
                self.assertIsNone(
                    match,
                    msg=f"{filename} matched forbidden pattern {pattern!r}: {match and match.group(0)!r}",
                )

    def test_swift_sources_no_forbidden_imports_or_credential_or_network_apis(self):
        swift_files = sorted(
            f for f in os.listdir(SOURCES_DIR) if f.endswith(".swift")
        )
        self.assertTrue(swift_files, "Expected Swift source files in Sources/")

        for filename in swift_files:
            path = os.path.join(SOURCES_DIR, filename)
            with open(path, encoding="utf-8") as fh:
                raw = fh.read()
            code = strip_swift_comments(raw)

            for imp in FORBIDDEN_SWIFT_IMPORTS:
                self.assertIsNone(
                    re.search(rf"^\s*import\s+{imp}\b", code, re.MULTILINE),
                    msg=f"Sources/{filename} imports forbidden framework {imp}",
                )

            for pattern in FORBIDDEN_SWIFT_CODE_PATTERNS:
                match = re.search(pattern, code, re.IGNORECASE)
                self.assertIsNone(
                    match,
                    msg=f"Sources/{filename} matched forbidden pattern {pattern!r}: {match and match.group(0)!r}",
                )

    def test_sqlite_access_is_always_readonly_immutable(self):
        hook_path = os.path.join(SCRIPTS_DIR, "hook.py")
        with open(hook_path, encoding="utf-8") as fh:
            hook_src = fh.read()
        self.assertIn("mode=ro&immutable=1", hook_src)
        self.assertIn("uri=True", hook_src)

        constants_path = os.path.join(SOURCES_DIR, "Constants.swift")
        with open(constants_path, encoding="utf-8") as fh:
            constants_src = fh.read()
        self.assertIn("mode=ro&immutable=1", constants_src)

        for filename in os.listdir(SOURCES_DIR):
            if not filename.endswith(".swift"):
                continue
            path = os.path.join(SOURCES_DIR, filename)
            with open(path, encoding="utf-8") as fh:
                code = strip_swift_comments(fh.read())
            self.assertNotIn(
                "SQLITE_OPEN_READWRITE",
                code,
                msg=f"Sources/{filename} must never open SQLite read-write",
            )
            self.assertNotIn(
                "SQLITE_OPEN_CREATE",
                code,
                msg=f"Sources/{filename} must never create SQLite databases",
            )

    def test_gitignore_excludes_binaries_and_local_files(self):
        gitignore_path = os.path.join(REPO_ROOT, ".gitignore")
        with open(gitignore_path, encoding="utf-8") as fh:
            entries = {line.strip() for line in fh if line.strip() and not line.startswith("#")}
        for required in ("GeminiBarLocal.app/", "debug.jsonl", "DEBUG", "memory.md", "AGENTS.md", "CLAUDE.md"):
            self.assertIn(required, entries)

    def test_github_workflows_enforce_least_privilege_and_sha_pinning(self):
        workflows_dir = os.path.join(REPO_ROOT, ".github", "workflows")
        workflow_files = sorted(
            f for f in os.listdir(workflows_dir) if f.endswith((".yml", ".yaml"))
        )
        self.assertTrue(workflow_files, "Expected workflow files in .github/workflows/")

        uses_re = re.compile(r"^\s*-?\s*uses:\s*([^\s#]+)")
        sha_pin_re = re.compile(r"^[^@]+@[0-9a-f]{40}$")

        for filename in workflow_files:
            path = os.path.join(workflows_dir, filename)
            with open(path, encoding="utf-8") as fh:
                raw = fh.read()

            # Strip comment lines before checking workflow triggers & keys
            active_lines = [
                line for line in raw.splitlines() if not line.lstrip().startswith("#")
            ]
            active_text = "\n".join(active_lines)

            self.assertNotIn(
                "pull_request_target",
                active_text,
                msg=f"{filename} must NEVER use pull_request_target",
            )
            self.assertRegex(
                active_text,
                r"(?m)^permissions:\s*\n\s+contents:\s*read\b",
                msg=f"{filename} must declare top-level permissions: contents: read",
            )
            self.assertNotIn(
                "write-all",
                active_text,
                msg=f"{filename} must never grant write-all permissions",
            )
            self.assertIn(
                "timeout-minutes:",
                active_text,
                msg=f"{filename} jobs must declare timeout-minutes",
            )

            for idx, line in enumerate(active_lines):
                m = uses_re.match(line)
                if not m:
                    continue
                ref = m.group(1)
                self.assertRegex(
                    ref,
                    sha_pin_re,
                    msg=f"{filename} action {ref!r} must be pinned to a full 40-char commit SHA",
                )
                if ref.startswith("actions/checkout@"):
                    window = "\n".join(active_lines[idx : idx + 5])
                    self.assertIn(
                        "persist-credentials: false",
                        window,
                        msg=f"{filename} actions/checkout step must set persist-credentials: false",
                    )


if __name__ == "__main__":
    unittest.main()
