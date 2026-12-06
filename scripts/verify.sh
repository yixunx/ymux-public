#!/bin/bash
# Runs `swift test` and the script tests on a clean checkout and records the commit they
# passed on (dist/verified/<commit>.json), so `release.sh` doesn't run them again for that
# commit or a version-only commit after it. `--parallel` runs `swift test --parallel`.
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 scripts/distribute.py verify "$@"
