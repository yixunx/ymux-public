"""Run deploy-ymuxd against an isolated shell instead of SSH."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class DeployYmuxdTests(unittest.TestCase):
    def deploy(self, *options, running='0.9.0', status=0):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        home = Path(temp.name)
        scripts = {
            'ssh-fixture': 'exec /bin/sh -c "$2"',
            'uname': 'echo Linux x86_64',
            'sha256sum': 'exec shasum -a 256 "$@"',
            'fixture-ymuxd': """
echo "$1" >> "$HOME/commands"
case "$1" in
    version) echo "ymuxd 0.9.0 (fixture)" ;;
    update-agents) exit 3 ;;
    status)
        if [ ! -f "$HOME/started" ]; then echo 'supervisor: pid 123'; exit 3; fi
        echo "host ws, ymux $RUNNING, protocol 1"
        exit "$STATUS" ;;
    stop) touch "$HOME/stopped" ;;
    ensure-running) test -f "$HOME/stopped" && touch "$HOME/started" ;;
esac
""",
        }
        for name, script in scripts.items():
            path = home / name
            path.write_text('#!/bin/sh\n' + script + '\n')
            path.chmod(0o700)
        result = subprocess.run(
            ['bash', Path(__file__).parents[1] / 'deploy-ymuxd.sh', *options, 'ws'],
            env=dict(os.environ, HOME=str(home), PATH=str(home) + ':' + os.environ['PATH'],
                     YMUXD_SSH='ssh-fixture', YMUXD_BINARY=str(home / 'fixture-ymuxd'),
                     RUNNING=running, STATUS=str(status)),
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
        return result, (home / 'commands').read_text().splitlines()

    def test_restart_stops_even_a_supervisor_without_a_server_and_checks_hello(self):
        result, commands = self.deploy('--restart')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands, ['version', 'update-agents', 'stop', 'ensure-running', 'status'])
        self.assertIn('host ws, ymux 0.9.0', result.stdout)

    def test_restart_rejects_wrong_version_or_failed_status(self):
        for kwargs in [dict(running='0.8.0'), dict(status=3)]:
            with self.subTest(kwargs=kwargs):
                result, _ = self.deploy('--restart', **kwargs)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('Startup hook', result.stdout)
