"""Setup contract (docs/ARCHITECTURE.md section 2) for every Providers/*/setup.py.

Every provider found is run for every command against a temporary HOME and
must print one JSON object of the documented shape. New providers are picked
up automatically.

    python3 -m unittest discover -s tests
"""

import ast
import glob
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SETUP_FILES = sorted(glob.glob(os.path.join(ROOT, "Providers", "*", "setup.py")))
PYTHON = "/usr/bin/python3" if os.path.exists("/usr/bin/python3") else sys.executable
STATES = {"ok", "missing", "outdated", "foreign"}
# Variables that point a tool at a config dir of its own; a test run must not
# follow them out of the temporary HOME.
SCRUB = ("CLAUDE_CONFIG_DIR", "CODEX_HOME", "GEMINI_HOME", "CURSOR_CONFIG_DIR")


def snapshot(home):
    out = {}
    for root, dirs, files in os.walk(home):
        # macOS's python3 may cache bytecode under ~/Library/Caches.
        dirs[:] = [d for d in dirs if d != "Library"]
        for name in dirs + files:
            path = os.path.join(root, name)
            data = None
            if os.path.isfile(path) and not os.path.islink(path):
                with open(path, "rb") as fh:
                    data = fh.read()
            out[path] = (stat.S_IMODE(os.lstat(path).st_mode), data)
    return out


class SetupContractTests(unittest.TestCase):
    def test_providers_found(self):
        names = {os.path.basename(os.path.dirname(p)) for p in SETUP_FILES}
        self.assertTrue({"Claude", "Gemini", "Codex"} <= names, names)

    def test_every_provider(self):
        for setup in SETUP_FILES:
            with self.subTest(provider=os.path.basename(os.path.dirname(setup))):
                self.check_self_contained(setup)
                with tempfile.TemporaryDirectory() as home:
                    self.check_provider(setup, os.path.realpath(home))

    # ------------------------------------------------------------------

    def run_setup(self, setup, home, *args, expect=0):
        env = {k: v for k, v in os.environ.items() if k not in SCRUB}
        env.update(HOME=home, PYTHONDONTWRITEBYTECODE="1")
        # -S: no site-packages, so a non-stdlib import fails here.
        proc = subprocess.run([PYTHON, "-S", setup, *args], env=env, cwd=home,
                              text=True, capture_output=True, check=False, timeout=60)
        self.assertEqual(proc.returncode, expect,
                         msg="%s %s: %s %s" % (setup, args, proc.stdout, proc.stderr))
        try:
            out = json.loads(proc.stdout)
        except ValueError:
            self.fail("%s %s did not print one JSON object: %r" % (setup, args, proc.stdout))
        self.assertIsInstance(out, dict)
        self.assertIs(out.get("ok"), expect == 0, out)
        if expect:
            self.assertIsInstance(out.get("error"), str)
            self.assertTrue(out["error"])
        return out

    def check_paths_inside(self, entries, home):
        for entry in entries:
            path = entry["path"]
            self.assertTrue(path == home or path.startswith(home + os.sep),
                            "%s is outside the temporary HOME" % path)

    def check_changes(self, out, home, with_backups):
        self.assertIsInstance(out.get("changes"), list, out)
        for change in out["changes"]:
            for key in ("path", "action", "description"):
                self.assertIsInstance(change.get(key), str, change)
                self.assertTrue(change[key], change)
        self.check_paths_inside(out["changes"], home)
        if with_backups:
            self.assertIsInstance(out.get("backups"), list, out)
            for backup in out["backups"]:
                self.assertIsInstance(backup, str)
                self.assertIn(".aistatus-backup-", os.path.basename(backup))
                self.assertTrue(os.path.exists(backup), backup)

    def check_status(self, out, home):
        self.assertIsInstance(out.get("configured"), bool, out)
        self.assertIsInstance(out.get("items"), list, out)
        self.assertTrue(out["items"], "status lists no items")
        for item in out["items"]:
            self.assertIsInstance(item.get("path"), str, item)
            self.assertIsInstance(item.get("description"), str, item)
            self.assertIn(item.get("state"), STATES, item)
        self.check_paths_inside(out["items"], home)

    def check_provider(self, setup, home):
        detect = self.run_setup(setup, home, "detect")
        self.assertIsInstance(detect.get("installed"), bool, detect)
        self.assertTrue(detect.get("path") is None or isinstance(detect["path"], str), detect)
        self.assertIsInstance(detect.get("note"), str, detect)

        before = snapshot(home)
        status = self.run_setup(setup, home, "status")
        self.check_status(status, home)
        self.assertFalse(status["configured"], "clean HOME reported as configured")

        plan = self.run_setup(setup, home, "plan")
        self.check_changes(plan, home, with_backups=False)
        self.assertTrue(plan["changes"], "plan on a clean HOME has nothing to do")
        self.assertEqual(snapshot(home), before, "status/plan wrote to disk")

        install = self.run_setup(setup, home, "install")
        self.check_changes(install, home, with_backups=True)
        self.assertEqual(sorted(c["path"] for c in install["changes"]),
                         sorted(c["path"] for c in plan["changes"]),
                         "install did not do what plan announced")
        after_install = self.run_setup(setup, home, "status")
        self.check_status(after_install, home)
        self.assertTrue(after_install["configured"], after_install)

        again = self.run_setup(setup, home, "install")
        self.check_changes(again, home, with_backups=True)
        self.assertEqual(again["changes"], [], "install is not idempotent")
        self.assertEqual(self.run_setup(setup, home, "plan")["changes"], [])

        uninstall = self.run_setup(setup, home, "uninstall")
        self.check_changes(uninstall, home, with_backups=True)
        after_uninstall = self.run_setup(setup, home, "status")
        self.check_status(after_uninstall, home)
        self.assertFalse(after_uninstall["configured"])
        for item in after_uninstall["items"]:
            self.assertIn(item["state"], ("missing", "foreign"), item)
        self.assertEqual(self.run_setup(setup, home, "uninstall")["changes"], [])

        self.run_setup(setup, home, expect=1)
        self.run_setup(setup, home, "no-such-command", expect=1)

    def check_self_contained(self, setup):
        """No import of a module that lives next to setup.py (or in the repo)."""
        with open(setup, encoding="utf-8") as fh:
            tree = ast.parse(fh.read(), setup)
        here = os.path.dirname(setup)
        for node in ast.walk(tree):
            names = []
            if isinstance(node, ast.Import):
                names = [a.name.split(".")[0] for a in node.names]
            elif isinstance(node, ast.ImportFrom):
                self.assertEqual(node.level, 0, "%s: relative import" % setup)
                names = [(node.module or "").split(".")[0]]
            for name in names:
                for base in (here, os.path.dirname(here), ROOT):
                    self.assertFalse(
                        os.path.exists(os.path.join(base, name + ".py"))
                        or os.path.isdir(os.path.join(base, name)),
                        "%s imports a local module: %s" % (setup, name))


if __name__ == "__main__":
    unittest.main()
