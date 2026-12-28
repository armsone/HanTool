#!/bin/bash
# Builds the six independent technique executables (htd-tech-*). Each one is compiled on its own from the shared
# Common/ sources plus its own directory; none links against another executable or against the app.
# Usage: build-executors.sh <output-dir> [swift-target] [sdk-path]
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${1:?output directory}"
SDK_PATH="${3:-$(xcrun --sdk macosx --show-sdk-path)}"
if [ -n "${2:-}" ]; then
  TARGET="$2"
elif [ "$(uname -m)" = "arm64" ]; then
  TARGET="arm64-apple-macos15.0"
else
  TARGET="x86_64-apple-macos15.0"
fi
mkdir -p "$OUT"
# Each executable is cached separately (scripts/swift_cache.py): it is rebuilt only when Common/, its own
# directory, the options or the toolchain change, or its cached binary is missing or altered. The cache keeps
# the unsigned binary; only the copy in <output-dir> gets signed.
ROOT_DIR="$(cd "$HERE/../.." && pwd)"
CACHE_DIR="${HTT_SWIFT_CACHE_DIR:-$ROOT_DIR/build/swift-cache}"
FAILURE_LOG="${HTT_FAILURE_LOG:-$ROOT_DIR/build/build-failure.log}"
mkdir -p "$CACHE_DIR" "$(dirname "$FAILURE_LOG")"
JOBS="$(sysctl -n hw.ncpu)"
PIDS=()
# The six builds are independent, so they run in parallel. No -enable-batch-mode: without an output file map
# it loses temporary objects and fails to link.
build_one() {
  local dir="$1" name="$2"; shift 2
  local cached="$CACHE_DIR/bin/$name/$name"
  python3 -I "$ROOT_DIR/scripts/swift_cache.py" --name "$name" --root "$ROOT_DIR" --cache-dir "$CACHE_DIR" \
    --failure-log "$FAILURE_LOG" --output "$cached" --install "$OUT/$name" \
    -- xcrun swiftc -j "$JOBS" -O -swift-version 5 -target "$TARGET" -sdk "$SDK_PATH" -parse-as-library \
    -module-name "TX_${dir}" \
    "$HERE"/Common/*.swift "$HERE/$dir"/*.swift \
    -framework Foundation "$@" \
    -o "$cached" &
  PIDS+=($!)
}
build_one Addoncrop htd-tech-addoncrop
build_one FetchV    htd-tech-fetchv
build_one Flixmate  htd-tech-flixmate
build_one Max       htd-tech-max -framework AppKit -framework WebKit
build_one Downie    htd-tech-downie
build_one HanTool   htd-tech-hantool
FAILED=0
for pid in "${PIDS[@]}"; do
  wait "$pid" || FAILED=1
done
[ "$FAILED" = 0 ] || exit 1
