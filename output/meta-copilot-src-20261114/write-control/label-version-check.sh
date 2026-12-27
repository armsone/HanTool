#!/bin/zsh
# 릴리스 후보 고정(FREEZE) 근거 확인 (write-control): 버전 / 후보 소스 해시 / Claude 미검증 2블록 제외 확인 / 후보 트리 해시 / 공개 최신 태그
# UI 자동화 없음. 작업 트리·사용자 인덱스 변경 없음(임시 인덱스만 사용). 쓰기: write-control 안 후보 패치 1개.
set -u
ROOT=/Users/armsone/git/HanTool
CK="$ROOT/output/meta-copilot-src-20261114/write-control"
G=/opt/homebrew/bin/git
PB=/usr/libexec/PlistBuddy
VARIANT="$CK/AssistantWebSession.swift.build-without-claude-pending.write"
AWS=BrowserModule/Sources/AssistantWebSession.swift
sha() { /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'; }
cd "$ROOT" || exit 2

echo "NOW_STAMP $(/bin/date +%Y%m%d%H%M)"
echo "INSTALLED $($PB -c 'Print :CFBundleShortVersionString' /Applications/HanTool.app/Contents/Info.plist)/$($PB -c 'Print :CFBundleVersion' /Applications/HanTool.app/Contents/Info.plist)"
echo "INSTALLED_MAIN_SHA $(sha /Applications/HanTool.app/Contents/MacOS/HanTool)"
echo "SRC_MAIN $($PB -c 'Print :CFBundleShortVersionString' Info.plist)/$($PB -c 'Print :CFBundleVersion' Info.plist)"
echo "SRC_EXT $($PB -c 'Print :CFBundleShortVersionString' SafariExtension/Info.plist)/$($PB -c 'Print :CFBundleVersion' SafariExtension/Info.plist)"
echo "HEAD $($G rev-parse HEAD) BRANCH $($G rev-parse --abbrev-ref HEAD)"

# 후보 = 컴파일 입력인 수정 파일 + 추적 안 된 Swift 3개. 문서/로그/output/Sources/- 제외.
FILES=( ${(f)"$($G diff --name-only HEAD)"} BrowserModule/Sources/BrowserTabStrip.swift BrowserModule/Sources/SidebarUsageView.swift Sources/ClipboardPasteCoordinator.swift )
echo "CANDIDATE_FILE_COUNT ${#FILES}"
for f in $FILES; do echo "SRC_SHA $(sha "$f") $f"; done
echo "AWS_LIVE_SHA $(sha "$AWS")"
echo "AWS_VARIANT_SHA $(sha "$VARIANT")"
/usr/bin/diff "$VARIANT" "$AWS" > "$CK/release-aws-exclusion.diff"
if /usr/bin/cmp -s "$CK/release-aws-exclusion.diff" "$ROOT/output/meta-copilot-src-20261114/claude-pending.patch"; then echo "AWS_EXCLUSION_EQUALS_CLAUDE_PENDING 1"; else
  /usr/bin/cmp -s "$CK/release-aws-exclusion.diff" "$CK/variant-vs-worktree.diff" && echo "AWS_EXCLUSION_EQUALS_REVIEWED_VARIANT_DIFF 1" || echo "AWS_EXCLUSION_DIFFERS 1"; fi
echo "AWS_EXCLUSION_DIFF_LINES $(/usr/bin/wc -l < "$CK/release-aws-exclusion.diff")"

# 임시 인덱스로 후보 트리 계산(사용자 인덱스 무변경)
export GIT_INDEX_FILE="$CK/.release-candidate.index"
/bin/rm -f "$GIT_INDEX_FILE"
$G read-tree HEAD
for f in $FILES; do [ "$f" = "$AWS" ] || $G add -- "$f"; done
BLOB=$($G hash-object -w "$VARIANT")
$G update-index --cacheinfo 100644,"$BLOB","$AWS"
TREE=$($G write-tree)
echo "CANDIDATE_TREE $TREE"
$G diff --cached --stat HEAD | /usr/bin/tail -1
$G diff --cached HEAD > "$CK/release-candidate.patch"
echo "CANDIDATE_PATCH_SHA $(sha "$CK/release-candidate.patch")"
$G diff --cached HEAD -- CCMBModule/CCMBController.swift | /usr/bin/grep -n 'monospacedDigitSystemFont\|baseFont'
/bin/rm -f "$GIT_INDEX_FILE"
unset GIT_INDEX_FILE

echo "FEED $($PB -c 'Print :SUFeedURL' Info.plist 2>/dev/null)"
TAG=$(/usr/bin/curl -fsS --max-time 10 -H 'Accept: application/vnd.github+json' \
  https://api.github.com/repos/armsone/HanTool/releases/latest 2>/dev/null \
  | /usr/bin/sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | /usr/bin/head -1)
echo "PUBLIC_LATEST_TAG ${TAG:-unknown}"
/bin/df -h "$ROOT" | /usr/bin/tail -1
