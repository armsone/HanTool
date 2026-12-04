#!/bin/bash
set -euo pipefail
engine_dir=$(cd "$(dirname "$0")" && pwd)
cd "$engine_dir"
go_cmd=${GO_BINARY:-go}
export GOWORK=off
module=github.com/anacrolix/torrent
version=$("$go_cmd" list -mod=readonly -m -f '{{.Version}}' "$module")
if [[ "$version" != v1.63.0 ]]; then
  echo "부분 수신 복원 패치와 의존성 버전이 다릅니다 ($version)." >&2
  exit 1
fi
"$go_cmd" mod download "$module"
upstream=$("$go_cmd" list -mod=readonly -m -f '{{.Dir}}' "$module")
work=$(mktemp -d "${TMPDIR:-/tmp}/hantool-receipt-build.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
cp -R "$engine_dir" "$work/engine"
cp -R "$upstream" "$work/engine/patched-torrent"
chmod -R u+w "$work/engine/patched-torrent"
/usr/bin/patch -s -F 0 -p1 -d "$work/engine/patched-torrent" < "$engine_dir/patches/anacrolix-torrent-v1.63.0.patch"
cd "$work/engine"
"$go_cmd" mod edit -replace "$module=./patched-torrent"
"$go_cmd" "$@"
