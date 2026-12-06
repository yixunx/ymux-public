#!/bin/bash
# UI stress probe (#121). Builds an offline stress workspace, opens it in the
# signed Dev app (debug build; run ./scripts/dev.sh first), types into the large
# goal's reply box while simulating agent activity, then checks consistency.
#
# usage: scripts/perf-probe.sh [out-dir] [seconds-per-phase] [-- fixture options]
# Fixture options: --entries N (10000) --agents N (50) --goals N (100).
# YMUX_PERF_SWITCH=1 runs the sidebar arrow-key switching probe instead (#138).
# Never touches production or the stable Dev data: the fixture is a temp copy.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-$(mktemp -d /tmp/ymux-perf.XXXXXX)}; seconds=${2:-8}
shift $(( $# > 2 ? 2 : $# )); [ "${1:-}" = "--" ] && shift
app=${YMUX_PERF_APP:-"$HOME/Applications/ymux Dev.app/Contents/MacOS/ymux"}
[ -x "$app" ] || { echo "Build the Dev app first: ./scripts/dev.sh" >&2; exit 1; }
data=$(swift run -c debug ymux-probe --perf-fixture "$@" | tee /dev/stderr | sed -n 's/^NATIVE_DATA //p')
[ -n "$data" ] || { echo "Fixture failed" >&2; exit 1; }
rm -rf "$out"; mkdir -p "$out"
YMUX_DATA_DIR="$data" YMUX_CAPTURE_OUT="$out" YMUX_PERF_PROBE="$seconds" "$app" > "$out/app.log" 2>&1 &
pid=$!
for _ in $(seq $(( seconds * 20 + 300 ))); do [ -f "$out/DONE" ] && break; kill -0 $pid 2>/dev/null || break; sleep 1; done
# The probe leaves synthetic running turns, which would stop a normal quit.
kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true
[ -f "$out/DONE" ] || { cat "$out/perf.txt" 2>/dev/null; echo "Probe did not finish; see $out/app.log" >&2; exit 1; }
cat "$out/perf.txt"
rm -rf "$(dirname "$data")"
! grep -q '^FAIL' "$out/perf.txt"
