"""Static security-invariant tests for the Claude Code provider of agentbarOS.

agentbarOS promises no network calls of its own, no tokens, no Keychain and no
reading of auth files. For Claude Code, usage comes from `claude -p /usage`,
the statusLine payload and hooks, never from the OAuth credentials Claude
Code keeps in the Keychain (or in ~/.claude/.credentials.json elsewhere).

Repository-wide checks (.gitignore, GitHub workflows, tracked files) live in
the top-level tests/test_repo_hygiene.py.
"""

import ast
import os
import re
import unittest

PROVIDER_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES_DIR = os.path.join(PROVIDER_ROOT, "Sources")
SCRIPTS_DIR = os.path.join(PROVIDER_ROOT, "scripts")

# Standard-library modules the hook and statusLine scripts may import.
ALLOWED_SCRIPT_IMPORTS = {"json", "os", "re", "sys", "time"}

FORBIDDEN_PYTHON_CALLS = {"eval", "exec", "compile", "__import__"}

FORBIDDEN_OS_ATTRS = {
    "system", "popen", "fork",
    "execl", "execle", "execlp", "execlpe", "execv", "execve", "execvp", "execvpe",
    "spawnl", "spawnle", "spawnlp", "spawnlpe", "spawnv", "spawnve", "spawnvp", "spawnvpe",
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
    r"\.credentials\.json",
    r"ANTHROPIC_API_KEY",
    r"https?://",
]

FORBIDDEN_PYTHON_CODE_PATTERNS = [
    r"/usr/bin/security",
    r"\.credentials\.json",
    r"ANTHROPIC_API_KEY",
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
    """Return executable Python code without docstrings or # comment lines."""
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
        if idx in docstring_lines or line.lstrip().startswith("#"):
            continue
        kept.append(line)
    return "\n".join(kept)


def script_files():
    return sorted(f for f in os.listdir(SCRIPTS_DIR) if f.endswith(".py"))


def swift_files():
    return sorted(f for f in os.listdir(SOURCES_DIR) if f.endswith(".swift"))


class SecurityInvariantTests(unittest.TestCase):
    def test_scripts_exist(self):
        self.assertTrue(script_files(), "Expected Python scripts in scripts/")
        self.assertTrue(swift_files(), "Expected Swift sources in Sources/")

    def test_python_scripts_strict_import_allowlist(self):
        for filename in script_files():
            path = os.path.join(SCRIPTS_DIR, filename)
            with open(path, encoding="utf-8") as fh:
                tree = ast.parse(fh.read(), filename=path)
            found = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    found.update(alias.name.split(".")[0] for alias in node.names)
                elif isinstance(node, ast.ImportFrom) and node.module:
                    found.add(node.module.split(".")[0])
            disallowed = found - ALLOWED_SCRIPT_IMPORTS
            self.assertEqual(
                disallowed,
                set(),
                msg=f"scripts/{filename} imports disallowed module(s): {sorted(disallowed)}",
            )

    def test_python_scripts_forbid_dynamic_execution_and_shell_spawning(self):
        for filename in script_files():
            path = os.path.join(SCRIPTS_DIR, filename)
            with open(path, encoding="utf-8") as fh:
                tree = ast.parse(fh.read(), filename=path)
            for node in ast.walk(tree):
                if not isinstance(node, ast.Call):
                    continue
                if isinstance(node.func, ast.Name):
                    self.assertNotIn(
                        node.func.id,
                        FORBIDDEN_PYTHON_CALLS,
                        msg=f"scripts/{filename}:{node.lineno} calls {node.func.id}()",
                    )
                elif (
                    isinstance(node.func, ast.Attribute)
                    and isinstance(node.func.value, ast.Name)
                    and node.func.value.id == "os"
                ):
                    self.assertNotIn(
                        node.func.attr,
                        FORBIDDEN_OS_ATTRS,
                        msg=f"scripts/{filename}:{node.lineno} calls os.{node.func.attr}()",
                    )

    def test_python_scripts_no_credentials_or_urls_in_executable_code(self):
        for filename in script_files():
            with open(os.path.join(SCRIPTS_DIR, filename), encoding="utf-8") as fh:
                code = strip_python_docstrings_and_comments(fh.read())
            for pattern in FORBIDDEN_PYTHON_CODE_PATTERNS:
                match = re.search(pattern, code, re.IGNORECASE)
                self.assertIsNone(
                    match,
                    msg=f"scripts/{filename} matched {pattern!r}: {match and match.group(0)!r}",
                )

    def test_swift_sources_no_forbidden_imports_or_credential_or_network_apis(self):
        for filename in swift_files():
            with open(os.path.join(SOURCES_DIR, filename), encoding="utf-8") as fh:
                code = strip_swift_comments(fh.read())
            for imp in FORBIDDEN_SWIFT_IMPORTS:
                self.assertIsNone(
                    re.search(rf"^\s*import\s+{imp}\b", code, re.MULTILINE),
                    msg=f"Sources/{filename} imports forbidden framework {imp}",
                )
            for pattern in FORBIDDEN_SWIFT_CODE_PATTERNS:
                match = re.search(pattern, code, re.IGNORECASE)
                self.assertIsNone(
                    match,
                    msg=f"Sources/{filename} matched {pattern!r}: {match and match.group(0)!r}",
                )


if __name__ == "__main__":
    unittest.main()
