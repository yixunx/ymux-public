import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('run_tests', Path(__file__).parents[1] / 'run-tests.py')
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)

TESTS = ['CoreTests.A/testOne', 'CoreTests.A/testTwo', 'CoreTests.B/testThree', 'AppTests.C/testFour']


class ChunkTests(unittest.TestCase):
    def test_every_test_is_in_one_chunk_of_its_own_bundle(self):
        tests = [f'{bundle}.Suite{n % 7}/test{n}' for bundle in ('CoreTests', 'AppTests') for n in range(200)]
        seconds = {test: (i * 37 % 100) / 10 for i, test in enumerate(tests)}
        chunks = r.chunks(tests, seconds)
        self.assertCountEqual([test for chunk in chunks for test in chunk], tests)
        lengths = [sum(seconds[test] for test in chunk) for chunk in chunks]
        self.assertEqual(lengths, sorted(lengths, reverse=True), 'the longest first')
        for chunk, length in zip(chunks, lengths):
            self.assertEqual(len({r.bundle_name(test) for test in chunk}), 1)
            self.assertTrue(length <= r.CHUNK_SECONDS + 1e-6 or len(chunk) == 1)


class RunTests(unittest.TestCase):
    """`main` with a stand-in for xctest: `outcomes` gives each test's result in its first, second, … run."""

    def run_main(self, outcomes, *options, crash=''):
        calls = []
        def run_chunk(folder, tests, hang=r.HANG_SECONDS):
            calls.append(tests)
            found = {}
            for test in tests:
                results = outcomes.get(test, ['passed'])
                status = results[min(sum(test in call for call in calls), len(results)) - 1]
                if status != 'missing':
                    found[test] = (status, 0.1)
            return found, 'output' + (crash if len(calls) == 1 else '')
        with tempfile.TemporaryDirectory() as tmp:
            for bundle in ('CoreTests', 'AppTests'):
                (Path(tmp) / f'{bundle}.xctest').mkdir()
            def run(args, **kwargs):
                return subprocess.CompletedProcess(args, 0, '\n'.join(['Building…', *TESTS]) if 'list' in args else tmp + '\n')
            record, out, code = Path(tmp) / 'record.json', io.StringIO(), 0
            with patch.object(r, 'run_chunk', side_effect=run_chunk), patch.object(r.subprocess, 'run', side_effect=run), \
                    patch.object(sys, 'argv', ['run-tests.py', '--record', str(record), *options]), contextlib.redirect_stdout(out):
                try:
                    r.main()
                except SystemExit as error:
                    code = error.code
            return code, calls, out.getvalue(), json.loads(record.read_text()) if record.exists() else None

    def test_all_pass(self):
        code, calls, out, record = self.run_main({TESTS[0]: ['skipped']})
        self.assertEqual(code, 0)
        self.assertCountEqual([test for call in calls for test in call], TESTS)
        self.assertIn('4 tests, 1 skipped, 0 failed', out)
        self.assertEqual((record['tests'], record['alone']), (4, []))

    def test_a_failure_that_repeats_alone_fails_the_run(self):
        code, _, out, record = self.run_main({TESTS[1]: ['failed']})
        self.assertEqual(code, 1)
        self.assertIn('Failed: ' + TESTS[1], out)
        self.assertIsNone(record)

    def test_a_test_must_pass_every_rerun_and_is_named(self):
        code, calls, out, record = self.run_main({TESTS[1]: ['failed', 'passed']})
        self.assertEqual(code, 0)
        self.assertEqual(calls.count([TESTS[1]]), r.RERUNS)
        self.assertEqual(record['alone'], [TESTS[1]])
        self.assertIn('Passed only when run alone (fix these tests): ' + TESTS[1], out)
        self.assertEqual(self.run_main({TESTS[1]: ['failed', 'passed', 'passed', 'failed']})[0], 1)

    def test_a_test_that_reported_nothing_is_not_a_pass(self):
        self.assertEqual(self.run_main({TESTS[3]: ['missing']})[0], 1)
        code, _, _, record = self.run_main({TESTS[3]: ['missing', 'passed']})
        self.assertEqual((code, record['alone']), (0, [TESTS[3]]))

    def test_a_crashed_process_fails_the_run_even_if_its_tests_pass_alone(self):
        crash = '\nrun-tests: a test process crashed (SIGSEGV) in ' + TESTS[3] + '; see …\n'
        code, _, out, record = self.run_main({TESTS[3]: ['missing', 'passed']}, crash=crash)
        self.assertEqual((code, record), (1, None))
        self.assertIn(crash.strip(), out)


class ProcessTests(unittest.TestCase):
    def chunk(self, script, tests=('S.A/one', 'S.A/two'), **options):
        real = subprocess.Popen
        with patch.object(r.subprocess, 'Popen', side_effect=lambda args, **kwargs: real(['/bin/sh', '-c', script], **kwargs)):
            return r.run_chunk(Path('/'), list(tests), **options)

    ONE = "echo \"Test Case '-[S.A one]' passed (0.5 seconds).\";"
    TWO = "echo \"Test Case '-[S.A two]' failed (1.5 seconds).\";"

    def test_results_are_read_from_the_output(self):
        self.assertEqual(self.chunk(self.ONE + self.TWO + 'exit 1')[0], {'S.A/one': ('passed', 0.5), 'S.A/two': ('failed', 1.5)})

    def test_a_process_that_dies_leaves_its_later_tests_without_a_result(self):
        started = "echo \"Test Case '-[S.A two]' started.\";"
        found, output = self.chunk(self.ONE + started + 'kill -KILL $$')
        self.assertEqual(found, {'S.A/one': ('passed', 0.5)})
        self.assertIn('run-tests: a test process crashed (SIGKILL) in S.A/two;', output)

    def test_a_process_that_fails_after_every_test_passed_is_not_trusted(self):
        self.assertEqual(self.chunk(self.ONE + 'exit 1', tests=['S.A/one'])[0], {})

    def test_a_silent_process_is_stopped(self):
        found, output = self.chunk(self.ONE + 'exec sleep 30', hang=0.2)
        self.assertEqual(found, {'S.A/one': ('passed', 0.5)})
        self.assertIn('no output', output)
        self.assertNotIn('crashed', output)


if __name__ == '__main__':
    unittest.main()
