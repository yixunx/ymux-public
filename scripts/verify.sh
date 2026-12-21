#!/bin/bash
# Runs the Mac tests (scripts/run-tests.py), the debug build without phone access and the script
# tests on a clean checkout, and records the commit they passed on (dist/verified/<commit>.json),
# so `release.sh` doesn't run them again for that commit or a version-only commit after it.
# Meanwhile it compiles the release's binaries, so `release.sh` has only to package and publish.
# `--linux` adds the Linux tests, `--serial` runs plain `swift test`, `--tests-only` compiles no release.
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 scripts/distribute.py verify "$@"
