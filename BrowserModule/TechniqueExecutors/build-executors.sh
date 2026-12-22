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
build_one() {
  local dir="$1" name="$2"; shift 2
  echo "==> $name"
  xcrun swiftc -O -swift-version 5 -target "$TARGET" -sdk "$SDK_PATH" -parse-as-library \
    -module-name "TX_${dir}" \
    "$HERE"/Common/*.swift "$HERE/$dir"/*.swift \
    -framework Foundation "$@" \
    -o "$OUT/$name"
}
build_one Addoncrop htd-tech-addoncrop
build_one FetchV    htd-tech-fetchv
build_one Flixmate  htd-tech-flixmate
build_one Max       htd-tech-max -framework AppKit -framework WebKit
build_one Downie    htd-tech-downie
build_one HanTool   htd-tech-hantool
