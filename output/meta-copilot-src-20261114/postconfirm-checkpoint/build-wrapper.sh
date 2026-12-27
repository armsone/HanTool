#!/bin/bash
# 검토된 빌드 변형으로 1회 빌드: 잠금 → 해시 확인 → 백업 → 교체 → build.sh → trap 복원 → 해시 확인
set -uo pipefail
ROOT=/Users/armsone/git/HanTool
CK="$ROOT/output/meta-copilot-src-20261114/postconfirm-checkpoint"
LIVE="$ROOT/BrowserModule/Sources/AssistantWebSession.swift"
VARIANT="$CK/AssistantWebSession.swift.build-without-claude-pending.postconfirm"
LOCK="$ROOT/.hantool-postconfirm-build.lock"
LIVE_SHA=88bb43bd809b84969881105716f25c55e8dfb503e6d755b9b2b8cff704454e42
VAR_SHA=94da3b67a5cc819a974dd72c45d239bb656b9f8b4818e059248d655e918217f8
AIS_SHA=55ac412459a61ac9cb283a84a319a4f922c6cbbc38b88bef52a38296ccde029a
DOCK_SHA=0762d06a7881db1b984ae847c6e05ddd9494e1aef6eed078b97f6676f5106dc1
sha() { shasum -a 256 "$1" | awk '{print $1}'; }

mkdir "$LOCK" 2>/dev/null || { echo "LOCK_BUSY $LOCK"; exit 3; }
SWAPPED=0
cleanup() {
  if [ "$SWAPPED" = 1 ]; then
    cp -p "$CK/buildtime/AssistantWebSession.swift.live" "$LIVE"
    echo "RESTORED $(sha "$LIVE")"
  fi
  rmdir "$LOCK"
}
trap cleanup EXIT INT TERM HUP

[ "$(sha "$LIVE")" = "$LIVE_SHA" ] || { echo "LIVE_CHANGED $(sha "$LIVE")"; exit 4; }
[ "$(sha "$VARIANT")" = "$VAR_SHA" ] || { echo "VARIANT_MISMATCH"; exit 4; }
[ "$(sha "$ROOT/BrowserModule/Sources/AIService.swift")" = "$AIS_SHA" ] || { echo "AIS_CHANGED"; exit 4; }
[ "$(sha "$ROOT/BrowserModule/Sources/GlobalAssistantDock.swift")" = "$DOCK_SHA" ] || { echo "DOCK_CHANGED"; exit 4; }

mkdir -p "$CK/buildtime"
cp -p "$LIVE" "$CK/buildtime/AssistantWebSession.swift.live"
[ "$(sha "$CK/buildtime/AssistantWebSession.swift.live")" = "$LIVE_SHA" ] || { echo "BACKUP_BAD"; exit 5; }

SWAPPED=1
cp "$VARIANT" "$LIVE"
echo "SWAPPED $(sha "$LIVE")"
(cd "$ROOT" && ./build.sh)
RC=$?
echo "BUILD_EXIT $RC"
echo "BUILT_SRC_HASH_AT_END $(sha "$LIVE")"
exit $RC
