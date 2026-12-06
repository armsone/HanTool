#!/bin/bash
# HanTool paired Mole runner: runs clean then optimize in a single PTY session
# so sudo's per-TTY ticket is requested once when needed.

set -euo pipefail

if [[ "$EUID" -eq 0 ]]; then
    printf '%s\n' 'Run HanTool paired care without sudo; it requests administrator access when needed.' >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MOLE_BIN="$SCRIPT_DIR/../mole"

if [[ ! -x "$MOLE_BIN" ]]; then
    printf '%s\n' 'Bundled Mole executable not found.' >&2
    exit 1
fi

if ! /usr/bin/sudo -n true 2>/dev/null; then
    printf '%s\n' '관리자 권한 확인이 필요합니다. 한 번만 비밀번호를 입력하세요.'
    if ! /usr/bin/sudo -v; then
        printf '%s\n' '관리자 권한 확인이 취소되었거나 실패했습니다.' >&2
        exit 1
    fi
fi

"$MOLE_BIN" clean

if ! /usr/bin/sudo -n true 2>/dev/null; then
    printf '%s\n' '관리자 권한이 만료되었습니다. optimize를 실행하지 않고 종료합니다.' >&2
    exit 1
fi

"$MOLE_BIN" optimize
