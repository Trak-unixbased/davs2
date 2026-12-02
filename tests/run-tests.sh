#!/usr/bin/env bash
# =============================================================================
# run-tests.sh - bit-exactness and thread-safety regression test of davs2
#
# Decodes the reference AVS2 streams of tests/data (Random Access, Low Delay P
# and All Intra configurations, SAO + ALF enabled) with 1, 2, 4, 8 and 12
# threads, several times each, and compares the MD5 of the decoded YUV with
# the expected values. The expected values were checked to be identical to
# the reconstruction of the xavs2 encoder.
#
# Usage  : tests/run-tests.sh [path/to/davs2] [repetitions]
# Env    : RUNNER="qemu-aarch64-static -L /usr/aarch64-linux-gnu" (cross builds)
# Exit   : 0 when every decode is bit-exact, 1 otherwise
# =============================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DAVS2="${1:-$HERE/../build/linux/davs2}"
REPEAT="${2:-3}"
RUNNER="${RUNNER:-}"
DATA="$HERE/data"

[ -x "$DAVS2" ] || { echo "run-tests.sh: decoder '$DAVS2' not found" >&2; exit 1; }
command -v md5sum >/dev/null 2>&1 || { echo "run-tests.sh: md5sum not found" >&2; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/davs2-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
while read -r md5 stream; do
    [ -n "$stream" ] || continue
    for threads in 1 2 4 8 12; do
        for rep in $(seq 1 "$REPEAT"); do
            out="$TMP/out.yuv"
            rm -f "$out"
            if timeout 300 $RUNNER "$DAVS2" -i "$DATA/$stream" -o "$out" -t "$threads" >"$TMP/log" 2>&1; then
                got="$(md5sum < "$out" | cut -d' ' -f1)"
            else
                got="decoder-exit-$?"
            fi
            if [ "$got" = "$md5" ]; then
                pass=$((pass + 1))
            else
                fail=$((fail + 1))
                echo "FAIL: $stream threads=$threads run=$rep (got $got, expected $md5)"
                tail -3 "$TMP/log" | sed 's/^/      /'
            fi
        done
    done
    echo "  $stream: done"
done < "$DATA/expected.md5"

echo "davs2 regression test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
