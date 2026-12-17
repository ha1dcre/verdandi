#!/bin/bash
# auv3_e2e_test.sh: build and run auv3_e2e_test.mm against the real auv3_bridge on a private
# jack server (dummy driver), so a running Verdandi is not touched.
# usage: macos/tests/auv3_e2e_test.sh [jack period]   (needs macos/build.sh first)

set -eu
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
BREW="${HOMEBREW_PREFIX:-/opt/homebrew}"
# the dev build (build/macos/auv3_bridge) links homebrew's jack; the server must match it
JACK="$BREW/opt/jack"
PERIOD="${1:-256}"
OUT="${TMPDIR:-/tmp}/verdandi-auv3-e2e"
mkdir -p "$OUT"

flags=(-std=c++17 -fobjc-arc -O2 -Wall -I "$REPO/macos/auv3" -I "$REPO/matron/src/clocks" -I "$BREW/include"
       -framework AudioToolbox -framework AVFoundation -framework CoreAudioKit -framework AppKit -framework Foundation)
clang++ "${flags[@]}" "$REPO/macos/tests/auv3_lifecycle_test.mm" -o "$OUT/auv3_lifecycle_test"
"$OUT/auv3_lifecycle_test"
clang++ "${flags[@]}" "$REPO/macos/tests/auv3_e2e_test.mm" -L "$JACK/lib" -ljack -Wl,-rpath,"$JACK/lib" \
    -o "$OUT/auv3_e2e_test"

export JACK_DEFAULT_SERVER="verdandi-e2e-$$"
"$JACK/bin/jackd" -n "$JACK_DEFAULT_SERVER" -d dummy -r 48000 -p "$PERIOD" > "$OUT/jackd.log" 2>&1 &
JACKD=$!
BRIDGE=
cleanup() {
    [ -n "$BRIDGE" ] && kill "$BRIDGE" 2> /dev/null || true
    kill "$JACKD" 2> /dev/null || true
    wait 2> /dev/null || true
}
trap cleanup EXIT
# the first start after a build can be slow (macOS scans the new binaries)
for _ in $(seq 50); do
    "$REPO/build/macos/jack_lsp" > /dev/null 2>&1 && break
    sleep 0.2
done
NORNS_AUV3_PORT=10290 NORNS_HOST_CLOCK_PORT=10292 "$REPO/build/macos/auv3_bridge" > "$OUT/bridge.log" 2>&1 &
BRIDGE=$!
sleep 0.5
status=0
"$OUT/auv3_e2e_test" 10290 10292 || status=$?
echo "--- bridge log"
cat "$OUT/bridge.log"
exit $status
