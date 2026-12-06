"""Execute the shipped hook module with injected provider failures and bounded IO."""
from pathlib import Path
import shutil
import subprocess
import unittest

class ClaudePluginTests(unittest.TestCase):
    def test_hook_lifecycle_and_large_checkpoints(self):
        node = shutil.which('node')
        if not node:
            self.skipTest('Node is required for the JavaScript hook regression harness')
        root = Path(__file__).resolve().parents[2]
        result = subprocess.run([node, '--test', 'scripts/tests/claude_plugin.test.mjs'], cwd=root, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
