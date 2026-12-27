#!/bin/zsh
# 일회용 빌드 단계 (preclick): 잠금 → 해시 확인 → 백업 → 검토된 변형으로 교체 → build.sh 1회 → trap 복원 → 산출물 해시/서명/버전
# UI 자동화 없음. 이전 postconfirm build-wrapper.sh 와 같은 절차.
set -u
ROOT=/Users/armsone/git/HanTool
CK="$ROOT/output/meta-copilot-src-20261114/preclick-checkpoint"
LIVE="$ROOT/BrowserModule/Sources/AssistantWebSession.swift"
VARIANT="$CK/AssistantWebSession.swift.build-without-claude-pending.preclick"
LOCK="$ROOT/.hantool-preclick-build.lock"
LOG="$CK/build-run.log"
APP="$ROOT/build/HanTool.app"
LIVE_SHA=11948180b886097e2965bf350bd8ab0aa91d1043db2dd0930c9bee79f2199c7f
VAR_SHA=d9c375b994a79ae95224f84bb43bfb799a4fc1a4e9eb4ddfeb464150dd0484aa
AIS_SHA=1bb4e0931e05c8b32c6955962bb17bc3ef6682ce24d2da5edd987f1035a4e7ff
DOCK_SHA=0762d06a7881db1b984ae847c6e05ddd9494e1aef6eed078b97f6676f5106dc1
sha() { /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'; }

/bin/mkdir "$LOCK" 2>/dev/null || { echo "LOCK_BUSY $LOCK"; exit 3; }
SWAPPED=0
cleanup() {
  if [ "$SWAPPED" = 1 ]; then
    /bin/cp -p "$CK/buildtime/AssistantWebSession.swift.live" "$LIVE"
    R=$(sha "$LIVE"); echo "RESTORED $R"
    [ "$R" = "$LIVE_SHA" ] && echo "RESTORE_MATCH 1" || echo "RESTORE_MATCH 0"
    SWAPPED=0
  fi
  /bin/rmdir "$LOCK" 2>/dev/null
}
trap cleanup EXIT INT TERM HUP

[ "$(sha "$LIVE")" = "$LIVE_SHA" ] || { echo "LIVE_CHANGED $(sha "$LIVE")"; exit 4; }
[ "$(sha "$VARIANT")" = "$VAR_SHA" ] || { echo "VARIANT_MISMATCH"; exit 4; }
[ "$(sha "$ROOT/BrowserModule/Sources/AIService.swift")" = "$AIS_SHA" ] || { echo "AIS_CHANGED"; exit 4; }
[ "$(sha "$ROOT/BrowserModule/Sources/GlobalAssistantDock.swift")" = "$DOCK_SHA" ] || { echo "DOCK_CHANGED"; exit 4; }

/bin/mkdir -p "$CK/buildtime"
/bin/cp -p "$LIVE" "$CK/buildtime/AssistantWebSession.swift.live"
[ "$(sha "$CK/buildtime/AssistantWebSession.swift.live")" = "$LIVE_SHA" ] || { echo "BACKUP_BAD"; exit 5; }

SWAPPED=1
/bin/cp "$VARIANT" "$LIVE"
echo "SWAPPED $(sha "$LIVE")" | /usr/bin/tee "$LOG"
(cd "$ROOT" && ./build.sh) >>"$LOG" 2>&1
RC=$?
echo "BUILD_EXIT $RC" | /usr/bin/tee -a "$LOG"
echo "BUILT_SRC_HASH_AT_END $(sha "$LIVE")" | /usr/bin/tee -a "$LOG"
cleanup >>"$LOG" 2>&1
/usr/bin/tail -2 "$LOG"
[ "$RC" = 0 ] || exit $RC

PB=/usr/libexec/PlistBuddy
EXT="$APP/Contents/PlugIns/SMTSafariExtension.appex"
echo "VERSION $($PB -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
echo "EXT_VERSION $($PB -c 'Print :CFBundleShortVersionString' "$EXT/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$EXT/Contents/Info.plist")"
MAINEXE=$($PB -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")
EXTEXE=$($PB -c 'Print :CFBundleExecutable' "$EXT/Contents/Info.plist")
echo "MAIN_EXE_SHA $(sha "$APP/Contents/MacOS/$MAINEXE")"
echo "EXT_EXE_SHA $(sha "$EXT/Contents/MacOS/$EXTEXE")"
/usr/bin/codesign --verify --deep --strict "$APP" 2>&1 && echo "CODESIGN_OK 1" || echo "CODESIGN_OK 0"
/usr/bin/codesign -dv "$APP" 2>&1 | /usr/bin/grep -E '^(Identifier|TeamIdentifier)='
