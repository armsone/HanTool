#!/bin/zsh
# 일회용 빌드 단계 (write-control, 격리 후보 전용): 후보 트리 확인 → 무시된 캐시(Sparkle/EngineRuntime) 읽기 전용 연결
# → 격리 트리에서 build.sh 1회(SIGN_TIMESTAMP=1) → 후보 트리 재확인 → 산출물 해시/서명/버전. 원본 작업 트리는 읽기만 한다.
# UI 자동화 없음.
set -u
ROOT=/Users/armsone/git/HanTool
ISO=/private/tmp/hantool-1.33.10-release
CK="$ROOT/output/meta-copilot-src-20261114/write-control"
LOCK="$ISO/.hantool-isolated-build.lock"
LOG="$CK/build-isolated-run-1.33.10.log"
APP="$ISO/build/HanTool.app"
GIT=/opt/homebrew/bin/git
TREE=34396af4aaaf000c46b7cd085361ed86507e3d0d
HEADC=d2ce4a5aeb3b3877d02c2a33849ba7853d8b7ce4
sha(){ /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'; }

check_tree() {
  [ "$($GIT -C "$ISO" rev-parse HEAD)" = "$HEADC" ] || { echo "HEAD_UNEXPECTED"; return 1; }
  [ "$($GIT -C "$ISO" write-tree)" = "$TREE" ] || { echo "TREE_MISMATCH $($GIT -C "$ISO" write-tree)"; return 1; }
  $GIT -C "$ISO" diff --quiet || { echo "WORKTREE_NE_INDEX"; $GIT -C "$ISO" diff --stat; return 1; }
  [ -z "$($GIT -C "$ISO" ls-files --others --exclude-standard)" ] || { echo "UNTRACKED_PRESENT"; $GIT -C "$ISO" ls-files --others --exclude-standard; return 1; }
  return 0
}

/bin/mkdir "$LOCK" 2>/dev/null || { echo "LOCK_BUSY $LOCK"; exit 3; }
trap '/bin/rmdir "$LOCK" 2>/dev/null' EXIT INT TERM HUP

check_tree || exit 4
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ISO/Info.plist")" = 1.33.10 ] || { echo "VERSION_UNEXPECTED"; exit 4; }
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ISO/Info.plist")" = 202611142359 ] || { echo "BUILD_UNEXPECTED"; exit 4; }
echo "PRECHECK_OK tree=$TREE"

# 무시된 캐시: 원본의 기존 Sparkle.framework를 링크로 읽기 전용 재사용(새로 내려받지 않음). Vendor/ 는 .gitignore 대상.
[ -d "$ROOT/Vendor/Sparkle/Sparkle.framework" ] || { echo "SPARKLE_CACHE_MISSING"; exit 5; }
/bin/mkdir -p "$ISO/Vendor"
[ -e "$ISO/Vendor/Sparkle" ] || /bin/ln -s "$ROOT/Vendor/Sparkle" "$ISO/Vendor/Sparkle"
RUNTIME="$ROOT/BrowserModule/.build/portable-engine/EngineRuntime"
[ -x "$RUNTIME/htd-engine" ] || { echo "RUNTIME_CACHE_MISSING"; exit 5; }
# 체크아웃 시각 때문에 추적 중인 AppIcon.icns를 다시 만들지 않도록 수정 시각만 맞춘다(내용은 HEAD blob 그대로).
if [ "$ISO/Resources/AppIcon-source.png" -nt "$ISO/Resources/AppIcon.icns" ]; then
  /usr/bin/touch "$ISO/Resources/AppIcon.icns"; echo "ICON_MTIME_ALIGNED"
fi
check_tree || exit 4

(cd "$ISO" && SIGN_TIMESTAMP=1 BROWSER_RUNTIME_SOURCE="$RUNTIME" ./build.sh) >"$LOG" 2>&1
RC=$?
echo "BUILD_EXIT $RC" | /usr/bin/tee -a "$LOG"
/usr/bin/grep -c '앱 아이콘 생성' "$LOG" | /usr/bin/sed 's/^/ICON_REGEN_LINES /'
/usr/bin/tail -3 "$LOG"
check_tree && echo "POSTBUILD_TREE_OK $TREE" || echo "POSTBUILD_TREE_BAD"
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
/usr/bin/codesign -dv "$APP" 2>&1 | /usr/bin/grep -E '^(Identifier|TeamIdentifier|Timestamp)='
/usr/bin/codesign -dv "$EXT" 2>&1 | /usr/bin/grep -E '^(Identifier|TeamIdentifier)=' | /usr/bin/sed 's/^/EXT_/'
