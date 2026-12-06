"""Run the discussion choice script against an injected page and native bridge."""
from pathlib import Path
import shutil
import subprocess
import unittest


class LedgerChoiceTests(unittest.TestCase):
    def test_discussion_choices(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("Node is required for the JavaScript discussion tests")
        root = Path(__file__).resolve().parents[2]
        result = subprocess.run(
            [node, "--test", "scripts/tests/ledger_choices.test.mjs"],
            cwd=root, capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
