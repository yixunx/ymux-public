#!/usr/bin/env python3
"""Runs every XCTest of the debug build in a few long-lived test processes at once.

`swift test --parallel` starts a process per test (over 2,300), which costs more than most
tests do; `swift test` runs them one after another, mostly waiting. This splits the list
from `swift test list` into chunks of about equal length, each from one test target (from the last run's durations) and
hands them to `--jobs` xctest processes. It fails unless every listed test reported a result.

A test process that crashes fails the run, as it does with `swift test`, however its tests do
alone: a crash is a bug even when it takes other tests beside it.

A test that fails here, or that its process didn't get to, runs again alone, `RERUNS` times in a row, and
must pass each time: tests with real timers can miss their limits on a busy Mac. They're named at the
end ("Passed only when run alone"), and `--record` writes them to a JSON file; fix those tests.
"""
import argparse
import collections
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
RERUNS = 3
CHUNK_SECONDS = 12  # A chunk's length; a longer test is a chunk of its own.
UNKNOWN_SECONDS = 0.3
HANG_SECONDS = 300  # A process that prints nothing for this long is stopped, and its tests count as failed.
RESULT = re.compile(r"Test Case '-\[(\S+) (\S+)\]' (passed|failed|skipped) \(([\d.]+) seconds\)")
STARTED = re.compile(r"Test Case '-\[(\S+) (\S+)\]' started")
CRASHED = re.compile(r"^run-tests: a test process crashed.*", re.M)


def bundle_name(test):
    """The build makes a bundle per test target, which a test's name starts with."""
    return test.split(".")[0] + ".xctest"


def chunks(tests, seconds, target=CHUNK_SECONDS):
    """Tests in chunks of about `target` seconds, longest chunk first; a suite's tests stay together where they fit."""
    result, current, length = [], [], 0.0
    for test in sorted(tests):
        cost = seconds.get(test, UNKNOWN_SECONDS)
        if current and (length + cost > target or bundle_name(test) != bundle_name(current[0])):
            result.append((length, current)); current, length = [], 0.0
        current.append(test); length += cost
    if current:
        result.append((length, current))
    return [names for _, names in sorted(result, key=lambda c: -c[0])]


def run_chunk(folder, tests, hang=HANG_SECONDS):
    """Runs `tests` in one xctest process. Returns ({test: (status, seconds)}, output); a test without a result isn't in it."""
    process = subprocess.Popen(["xcrun", "xctest", "-XCTest", ",".join(tests), str(folder / bundle_name(tests[0]))], cwd=ROOT, stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    last, lines, stopped = [time.monotonic()], [], threading.Event()

    def watch():
        while process.poll() is None:
            if time.monotonic() - last[0] > hang:
                lines.append(f"run-tests: no output for {hang} s; stopped the process\n")
                stopped.set()
                process.kill()
                return
            time.sleep(1)
    threading.Thread(target=watch, daemon=True).start()
    results, started = {}, None
    for raw in process.stdout:
        last[0] = time.monotonic()
        line = raw.decode(errors="replace")
        lines.append(line)
        if match := STARTED.search(line):
            started = f"{match[1]}/{match[2]}"
        if match := RESULT.search(line):
            results[f"{match[1]}/{match[2]}"] = (match[3], float(match[4]))
    if process.wait() < 0 and not stopped.is_set():
        where = "after" if started in results else "in"
        lines.append(f"\nrun-tests: a test process crashed ({signal.Signals(-process.returncode).name}) {where} {started}; see ~/Library/Logs/DiagnosticReports/xctest-*.ips\n")
    if process.wait() != 0 and all(status != "failed" for status, _ in results.values()) and len(results) == len(tests):
        # Every test passed but the process failed (a crash at exit): don't trust any of them.
        results = {}
    return results, "".join(lines)


def failure_output(output, test):
    """The part of a process's output from `test`'s start to its result (or the end, if it died there)."""
    kept, inside = [], False
    for line in output.splitlines():
        if (match := STARTED.search(line)) and f"{match[1]}/{match[2]}" == test:
            inside = True
        if inside:
            kept.append(line)
        if inside and (match := RESULT.search(line)) and f"{match[1]}/{match[2]}" == test:
            break
    return "\n".join(kept[-60:])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--jobs", type=int, default=max(2, (os.cpu_count() or 4)))
    parser.add_argument("--skip-build", action="store_true", help="use the test bundle already built")
    parser.add_argument("--record", type=Path, help="write {tests, seconds, alone} as JSON here")
    parser.add_argument("--filter", help="only tests whose name matches this regular expression")
    args = parser.parse_args()
    started = time.monotonic()
    if not args.skip_build:
        subprocess.run(["swift", "build", "--build-tests"], cwd=ROOT, check=True)
    built = time.monotonic()
    listed = subprocess.run(["swift", "test", "list", "--skip-build"], cwd=ROOT, check=True, text=True, stdout=subprocess.PIPE).stdout
    tests = [line.strip() for line in listed.splitlines() if re.fullmatch(r"\w+\.\w+/\w+", line.strip())]
    if args.filter:
        tests = [test for test in tests if re.search(args.filter, test)]
    if not tests:
        sys.exit("error: no tests")
    folder = Path(subprocess.run(["swift", "build", "--show-bin-path"], cwd=ROOT, check=True, text=True, stdout=subprocess.PIPE).stdout.strip())
    if missing := {bundle_name(test) for test in tests if not (folder / bundle_name(test)).is_dir()}:
        sys.exit(f"error: no {', '.join(sorted(missing))} in {folder}")
    timings = folder / "ymux-test-seconds.json"
    try:
        seconds = {k: float(v) for k, v in json.loads(timings.read_text()).items()}
    except (OSError, ValueError, AttributeError):
        seconds = {}
    queue = collections.deque(chunks(tests, seconds))
    results, outputs, crashes, lock = {}, {}, [], threading.Lock()

    def work():
        while True:
            with lock:
                if not queue:
                    return
                chunk = queue.popleft()
            found, output = run_chunk(folder, chunk)
            with lock:
                results.update(found)
                crashes.extend(CRASHED.findall(output))
                for test in chunk:
                    if found.get(test, ("", 0))[0] in ("", "failed"):
                        outputs[test] = output
    workers = [threading.Thread(target=work) for _ in range(args.jobs)]
    [w.start() for w in workers]; [w.join() for w in workers]
    ran = time.monotonic()
    timings.write_text(json.dumps({**seconds, **{test: length for test, (_, length) in results.items()}}))
    suspects = [test for test in tests if results.get(test, ("missing", 0))[0] not in ("passed", "skipped")]
    broken = []
    for test in suspects:
        print(f"\n--- {test}: {results.get(test, ('no result', 0))[0]} with others running\n{failure_output(outputs.get(test, ''), test)}", flush=True)
        for _ in range(RERUNS):
            found, output = run_chunk(folder, [test])
            if found.get(test, ("", 0))[0] not in ("passed", "skipped"):
                broken.append(test)
                print(f"\n--- {test}: failed alone too\n{failure_output(output, test) or output[-3000:]}", flush=True)
                break
    alone = [test for test in suspects if test not in broken]
    skipped = sum(status == "skipped" for status, _ in results.values())
    print(f"\n{len(tests)} tests, {skipped} skipped, {len(broken)} failed: build {built - started:.0f} s, tests {ran - built:.0f} s"
          f" in {args.jobs} processes, reruns {time.monotonic() - ran:.0f} s", flush=True)
    if alone:
        print("Passed only when run alone (fix these tests): " + ", ".join(alone), flush=True)
    if broken:
        print("Failed: " + ", ".join(broken), flush=True)
    for crash in crashes:
        print(crash, flush=True)
    if broken or crashes:
        sys.exit(1)
    if args.record:
        args.record.write_text(json.dumps({"tests": len(tests), "seconds": round(time.monotonic() - started), "alone": alone}) + "\n")


if __name__ == "__main__":
    main()
