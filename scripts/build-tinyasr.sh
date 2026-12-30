#!/bin/bash
# ThirdParty/TinyASR/tinyasr-cli 를 고정 커밋의 공식 tinyasr 소스에서 다시 만든다(평소 build.sh는 만들어 둔 파일을 복사만 한다).
# 필요: git, clang(Xcode), cargo 1.95.0 이상. CARGO 로 프로젝트 build/ 아래 임시 도구를 지정할 수 있다.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMIT=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
WORK="$ROOT_DIR/build/tinyasr-build"
OUT="$ROOT_DIR/ThirdParty/TinyASR"
CARGO="${CARGO:-cargo}"
export MACOSX_DEPLOYMENT_TARGET=15.0

[ -d "$WORK/src/.git" ] || git clone https://github.com/dkaraush/tinyasr "$WORK/src"
git -C "$WORK/src" checkout --quiet --detach "$COMMIT"
(cd "$WORK/src" && "$CARGO" build --release --features c-api --target aarch64-apple-darwin)
xcrun clang -O2 -Wall -Wextra -arch arm64 -mmacosx-version-min=15.0 -I "$WORK/src/include" \
  "$OUT/tinyasr-cli.c" "$WORK/src/target/aarch64-apple-darwin/release/libtinyasr.a" -lz -Wl,-dead_strip \
  -o "$OUT/tinyasr-cli"
strip -x "$OUT/tinyasr-cli"
codesign --force --sign - "$OUT/tinyasr-cli"
shasum -a 256 "$OUT/tinyasr-cli"
