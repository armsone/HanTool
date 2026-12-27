#!/bin/zsh
# 일회용 공개 확인 단계 (write-control): 공개 릴리스 v1.33.9 자산을 새 임시 폴더로 1회 받아 해시 비교
# → 받은 DMG를 자체 마운트 지점에 읽기 전용으로 붙여 앱 본체/확장 해시·버전·서명 확인 → 분리·임시 폴더 삭제
# → 업데이트 피드(latest) 와 홈페이지 자동 배포 API 확인. 업로드·수정 없음. UI 자동화 없음.
set -u
VERSION=1.33.9
BUILD=202611142152
DMG_SHA=ee6d8d4c8e6dcf32d634a330ad389ec8c4679e650ad3e281b436e405f8cb855e
DMG_SIZE=145394727
APPCAST_SHA=084851622bf74478cce19065d09d875dad2a16427a6ef704549830e294195e28
RJSON_SHA=b2408b2e63ad017b1368ba01f42d0672597cd5b95b61a2e5d3c28b5d7d8e2858
MAIN_SHA=95fbc363fd65044d91a6ffc66c2daf53a351331a2d2958bc99ffc2b5760c2e7b
EXT_SHA=c4978e9835f37e04e196139567936892db1e843575d2f314ec73ab239281cdd1
BASE="https://github.com/armsone/HanTool/releases"
EXT_REL=Contents/PlugIns/SMTSafariExtension.appex
PB=/usr/libexec/PlistBuddy
C=(/usr/bin/curl -fsSL --retry 2 --max-time 600)
sha(){ /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'; }

DL="$(/usr/bin/mktemp -d /private/tmp/hantool-verify-dl.XXXXXX)"
MNT="$(/usr/bin/mktemp -d /private/tmp/hantool-verify-mnt.XXXXXX)"
ATTACHED=0
finish(){
  [ "$ATTACHED" = 1 ] && /usr/bin/hdiutil detach "$MNT" -quiet
  /bin/rm -rf "$DL"; /bin/rmdir "$MNT" 2>/dev/null
  [ -e "$DL" ] || [ -e "$MNT" ] && echo "CLEANUP_LEFTOVER" || echo "CLEANUP_OK 1"
}
trap finish EXIT INT TERM HUP

# 1) GitHub 최신 릴리스
LATEST=$("${C[@]}" -H 'Accept: application/vnd.github+json' https://api.github.com/repos/armsone/HanTool/releases/latest \
  | /usr/bin/sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | /usr/bin/head -1)
echo "GITHUB_LATEST_TAG $LATEST match=$([ "$LATEST" = "v$VERSION" ] && echo 1 || echo 0)"

# 2) 공개 자산 1회 다운로드 + 해시
"${C[@]}" -o "$DL/HanTool-$VERSION.dmg" "$BASE/download/v$VERSION/HanTool-$VERSION.dmg" || { echo "DMG_DOWNLOAD_FAIL"; exit 2; }
"${C[@]}" -o "$DL/appcast.xml" "$BASE/latest/download/appcast.xml" || { echo "APPCAST_DOWNLOAD_FAIL"; exit 2; }
"${C[@]}" -o "$DL/release.json" "$BASE/latest/download/release.json" || { echo "RJSON_DOWNLOAD_FAIL"; exit 2; }
D=$(sha "$DL/HanTool-$VERSION.dmg"); S=$(/usr/bin/stat -f %z "$DL/HanTool-$VERSION.dmg")
echo "DL_DMG sha256=$D size=$S match=$([ "$D" = "$DMG_SHA" ] && [ "$S" = "$DMG_SIZE" ] && echo 1 || echo 0)"
A=$(sha "$DL/appcast.xml"); echo "DL_APPCAST_LATEST sha256=$A match=$([ "$A" = "$APPCAST_SHA" ] && echo 1 || echo 0)"
R=$(sha "$DL/release.json"); echo "DL_RELEASE_JSON_LATEST sha256=$R match=$([ "$R" = "$RJSON_SHA" ] && echo 1 || echo 0)"
/usr/bin/grep -E 'sparkle:(version|shortVersionString)>|enclosure url' "$DL/appcast.xml" | /usr/bin/sed -E 's/sparkle:edSignature="[^"]*"/sparkle:edSignature="(present)"/'

# 3) 받은 DMG 확인
/usr/bin/xcrun stapler validate "$DL/HanTool-$VERSION.dmg" 2>&1 | /usr/bin/tail -1
/usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$DL/HanTool-$VERSION.dmg" -quiet && ATTACHED=1
[ "$ATTACHED" = 1 ] || { echo "MOUNT_FAIL"; exit 3; }
MA="$MNT/HanTool.app"
M=$(sha "$MA/Contents/MacOS/HanTool"); E=$(sha "$MA/$EXT_REL/Contents/MacOS/SMTSafariExtension")
echo "DL_APP_MAIN_SHA $M match=$([ "$M" = "$MAIN_SHA" ] && echo 1 || echo 0)"
echo "DL_APP_EXT_SHA $E match=$([ "$E" = "$EXT_SHA" ] && echo 1 || echo 0)"
echo "DL_APP_VERSION $($PB -c 'Print :CFBundleShortVersionString' "$MA/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$MA/Contents/Info.plist") ext $($PB -c 'Print :CFBundleShortVersionString' "$MA/$EXT_REL/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$MA/$EXT_REL/Contents/Info.plist")"
/usr/bin/codesign --verify --deep --strict "$MA" 2>&1 && echo "DL_APP_CODESIGN_OK 1" || echo "DL_APP_CODESIGN_OK 0"
/usr/bin/codesign -dv "$MA" 2>&1 | /usr/bin/grep -E '^TeamIdentifier='
/usr/bin/codesign -dv "$MA/$EXT_REL" 2>&1 | /usr/bin/grep -E '^TeamIdentifier=' | /usr/bin/sed 's/^/EXT_/'
/usr/sbin/spctl --assess --type execute -vv "$MA" 2>&1 | /usr/bin/grep -E 'accepted|rejected|source='
/usr/bin/hdiutil detach "$MNT" -quiet && ATTACHED=0 && echo "DETACHED 1"

# 4) 홈페이지 자동 배포 정보 (수정 없음, 읽기만)
echo "SITE_API $("${C[@]}" 'https://hanstree.com/api/releases?app=SMTranslator-MacOS' | /usr/bin/head -c 1200)"
LOC=$(/usr/bin/curl -sS -o /dev/null --max-time 30 -w '%{http_code} %{redirect_url}' 'https://hanstree.com/api/release-download?app=SMTranslator-MacOS')
echo "SITE_DOWNLOAD_REDIRECT $LOC"
