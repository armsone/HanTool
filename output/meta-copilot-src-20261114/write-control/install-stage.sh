#!/bin/zsh
# 일회용 설치 단계 (write-control): 기존 PID 정상 종료 확인 → 앱/설정/데이터/로그인 저장소 백업 → 교체 → 해시/서명 확인 → /usr/bin/open 재실행
# UI 자동화 없음. 종료는 상태 메뉴 "한툴 종료"로 이미 끝났어야 함(여기서 kill 하지 않음, kill -0 읽기만).
set -u
ROOT=/Users/armsone/git/HanTool
CK="$ROOT/output/meta-copilot-src-20261114/write-control"
OLD_PID=12049
OLD_MAIN_SHA=33c2542aeb009067721db956b1f2945d456a124e07ceb9b6347a5b868a85b004
OLD_EXT_SHA=f802beaf490fb84ee37e6768128ed6a6cecc6fe83bcb868c9152c6f3e7e8b39f
NEW_MAIN_SHA=0769506ba99b05c20d01a2a5c385918d79676908b2a4cdb7f082caf84799dfb8
NEW_EXT_SHA=907d835da5451ceb9de3553b20e7d4003f4ad878505b62d9a61055015adde513
# 공개 v1.33.10 DMG(downloaded-public-HanTool-1.33.10.dmg, sha256 56629898…e50be)를 읽기 전용 마운트한 앱으로 설치
SRC_APP="/Volumes/HanTool 1.33.10/HanTool.app"
DST_APP=/Applications/HanTool.app
BK="$CK/pre-public-1.33.10-backup-1.33.9-33c2542a"
REPL="$CK/pre-public-1.33.10-replaced-33c2542a.app"
PB=/usr/libexec/PlistBuddy
sha() { /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'; }
EXE=$($PB -c 'Print :CFBundleExecutable' "$SRC_APP/Contents/Info.plist")
EXT_REL=Contents/PlugIns/SMTSafariExtension.appex
EXTEXE=$($PB -c 'Print :CFBundleExecutable' "$SRC_APP/$EXT_REL/Contents/Info.plist")
mainpids() { /bin/ps -axo pid=,comm= | /usr/bin/awk -v p="$DST_APP/Contents/MacOS/$EXE" '$2==p {print $1}'; }

# 1) 기존 앱이 정상 종료되었는지 (kill -0 은 신호를 보내지 않는 존재 확인)
if /bin/kill -0 $OLD_PID 2>/dev/null; then echo "OLD_PID_ALIVE $OLD_PID"; exit 10; fi
[ -z "$(mainpids)" ] || { echo "MAIN_RUNNING $(mainpids)"; exit 10; }
echo "OLD_PID_EXITED $OLD_PID"

# 2) 설치본이 예상 이전 후보인지(사용자 변경 시 덮어쓰지 않음), 산출물이 빌드 결과인지
[ "$(sha "$DST_APP/Contents/MacOS/$EXE")" = "$OLD_MAIN_SHA" ] || { echo "INSTALLED_CHANGED $(sha "$DST_APP/Contents/MacOS/$EXE")"; exit 11; }
[ "$(sha "$DST_APP/$EXT_REL/Contents/MacOS/$EXTEXE")" = "$OLD_EXT_SHA" ] || { echo "INSTALLED_EXT_CHANGED"; exit 11; }
echo "SOURCE_VERSION $($PB -c 'Print :CFBundleShortVersionString' "$SRC_APP/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$SRC_APP/Contents/Info.plist")"
[ "$(sha "$SRC_APP/Contents/MacOS/$EXE")" = "$NEW_MAIN_SHA" ] || { echo "ARTIFACT_CHANGED"; exit 11; }
[ "$(sha "$SRC_APP/$EXT_REL/Contents/MacOS/$EXTEXE")" = "$NEW_EXT_SHA" ] || { echo "ARTIFACT_EXT_CHANGED"; exit 11; }
[ -e "$BK" -o -e "$REPL" ] && { echo "BACKUP_EXISTS"; exit 12; }
/usr/bin/codesign --verify --deep --strict "$SRC_APP" 2>/dev/null || { echo "ARTIFACT_SIGN_BAD"; exit 11; }

# 3) 백업: 앱 + 설정 + 데이터 + WebKit 로그인 저장소 (읽기 복사, 원본 변경 없음)
L=~/Library
/bin/mkdir -p "$BK/data/Application Support" "$BK/data/Preferences" "$BK/data/WebKit" "$BK/data/HTTPStorages"
/usr/bin/ditto "$DST_APP" "$BK/HanTool.app" || { echo "BACKUP_APP_FAIL"; exit 13; }
/bin/cp -p "$L/Preferences/com.local.screentranslator.plist" "$BK/data/Preferences/" || { echo "BACKUP_PREFS_FAIL"; exit 13; }
for d in HttpsDown HTT; do
  [ -d "$L/Application Support/$d" ] && { /usr/bin/ditto "$L/Application Support/$d" "$BK/data/Application Support/$d" || { echo "BACKUP_DATA_FAIL $d"; exit 13; }; }
done
[ -d "$L/WebKit/com.local.screentranslator" ] && { /usr/bin/ditto "$L/WebKit/com.local.screentranslator" "$BK/data/WebKit/com.local.screentranslator" || { echo "BACKUP_WEBKIT_FAIL"; exit 13; }; }
[ -d "$L/HTTPStorages/com.local.screentranslator" ] && { /usr/bin/ditto "$L/HTTPStorages/com.local.screentranslator" "$BK/data/HTTPStorages/com.local.screentranslator" || { echo "BACKUP_HTTPSTORAGE_FAIL"; exit 13; }; }
[ "$(sha "$BK/HanTool.app/Contents/MacOS/$EXE")" = "$OLD_MAIN_SHA" ] || { echo "BACKUP_APP_BAD"; exit 13; }
[ "$(sha "$BK/HanTool.app/$EXT_REL/Contents/MacOS/$EXTEXE")" = "$OLD_EXT_SHA" ] || { echo "BACKUP_EXT_BAD"; exit 13; }
echo "BACKUP_OK $BK"

# 4) 교체 (기존 번들은 지우지 않고 체크포인트로 이동)
/bin/mv "$DST_APP" "$REPL" || { echo "MOVE_OLD_FAIL"; exit 14; }
if ! /usr/bin/ditto "$SRC_APP" "$DST_APP"; then
  /bin/rm -rf "$DST_APP"; /bin/mv "$REPL" "$DST_APP"; echo "COPY_FAIL_ROLLED_BACK"; exit 14
fi
IM=$(sha "$DST_APP/Contents/MacOS/$EXE"); IE=$(sha "$DST_APP/$EXT_REL/Contents/MacOS/$EXTEXE")
echo "INSTALLED_MAIN_SHA $IM match=$([ "$IM" = "$NEW_MAIN_SHA" ] && echo 1 || echo 0)"
echo "INSTALLED_EXT_SHA $IE match=$([ "$IE" = "$NEW_EXT_SHA" ] && echo 1 || echo 0)"
echo "INSTALLED_VERSION $($PB -c 'Print :CFBundleShortVersionString' "$DST_APP/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$DST_APP/Contents/Info.plist")"
echo "INSTALLED_EXT_VERSION $($PB -c 'Print :CFBundleShortVersionString' "$DST_APP/$EXT_REL/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$DST_APP/$EXT_REL/Contents/Info.plist")"
/usr/bin/codesign --verify --deep --strict "$DST_APP" 2>&1 && echo "CODESIGN_OK 1" || echo "CODESIGN_OK 0"
/usr/bin/codesign -dv "$DST_APP" 2>&1 | /usr/bin/grep -E '^(TeamIdentifier|Timestamp)='

# 5) 일반 재실행
/usr/bin/open -a "$DST_APP"
NEW=""
for i in {1..30}; do NEW=$(mainpids); [ -n "$NEW" ] && break; /bin/sleep 1; done
[ -n "$NEW" ] || { echo "RELAUNCH_NOT_SEEN"; exit 15; }
echo "NEW_PID $NEW"
/bin/ps -o pid=,comm= -p "$NEW"
