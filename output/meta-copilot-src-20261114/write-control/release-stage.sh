#!/bin/zsh
# 일회용 포장 단계 (write-control): 설치·확인된 격리 후보 산출물을 재빌드 없이 DMG로 포장
# → DMG 서명 → 기존 notarytool 프로필로 공증·staple → 기존 키체인 계정으로 appcast EdDSA 서명 → release.json
# → 자체 생성 DMG를 읽기 전용 마운트해 내용 확인 후 분리. 게시(업로드)는 하지 않는다. UI 자동화 없음.
# scripts/package-update.sh 의 build 이후 절차와 같다(키를 내보내거나 출력하지 않음).
set -u
export PATH="/usr/local/bin:/opt/homebrew/bin:$PATH"
ROOT=/Users/armsone/git/HanTool
ISO=/private/tmp/hantool-1.33.10-release
CK="$ROOT/output/meta-copilot-src-20261114/write-control"
APP="$ISO/build/HanTool.app"
GIT=/opt/homebrew/bin/git
TREE=34396af4aaaf000c46b7cd085361ed86507e3d0d
MAIN_SHA=0769506ba99b05c20d01a2a5c385918d79676908b2a4cdb7f082caf84799dfb8
EXT_SHA=907d835da5451ceb9de3553b20e7d4003f4ad878505b62d9a61055015adde513
VERSION=1.33.10
BUILD=202611142359
SIGN_IDENTITY=56C14CF3A623A4C64AF71A3D63C248FEAB4D8DB8
NOTARY_PROFILE=smtranslator-notary
EXT_REL=Contents/PlugIns/SMTSafariExtension.appex
REL="$ISO/build/release/v$VERSION"
DMG="$REL/HanTool-$VERSION.dmg"
PB=/usr/libexec/PlistBuddy
sha(){ /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'; }
size(){ /usr/bin/stat -f %z "$1"; }

# 0) 후보·산출물 확인 (재빌드 없음)
[ "$($GIT -C "$ISO" write-tree)" = "$TREE" ] || { echo "TREE_MISMATCH"; exit 4; }
$GIT -C "$ISO" diff --quiet || { echo "WORKTREE_NE_INDEX"; exit 4; }
[ "$(sha "$APP/Contents/MacOS/HanTool")" = "$MAIN_SHA" ] || { echo "ARTIFACT_MAIN_CHANGED"; exit 4; }
[ "$(sha "$APP/$EXT_REL/Contents/MacOS/SMTSafariExtension")" = "$EXT_SHA" ] || { echo "ARTIFACT_EXT_CHANGED"; exit 4; }
/usr/bin/codesign --verify --deep --strict "$APP" 2>/dev/null || { echo "ARTIFACT_SIGN_BAD"; exit 4; }
ACCOUNT="$(/usr/bin/tr -d '[:space:]' < "$ISO/Resources/UpdateSigningAccount.txt")"
[ -n "$ACCOUNT" ] || { echo "SIGNING_ACCOUNT_MISSING"; exit 4; }
NODE="$(command -v node || true)"
[ -n "$NODE" ] || { [ -x /opt/homebrew/Cellar/node/26.13.0_2/bin/node ] && NODE=/opt/homebrew/Cellar/node/26.13.0_2/bin/node; }
[ -n "$NODE" ] || { echo "NODE_MISSING"; exit 4; }
[ -e "$REL" ] && { echo "RELEASE_DIR_EXISTS $REL"; exit 4; }
echo "PRECHECK_OK tree=$TREE main=$MAIN_SHA"

# 1) DMG
/bin/mkdir -p "$REL"
STAGING="$(/usr/bin/mktemp -d /private/tmp/hantool-dmg.XXXXXX)"
MNT="$(/usr/bin/mktemp -d /private/tmp/hantool-dmg-mnt.XXXXXX)"
ATTACHED=0
finish(){
  [ "$ATTACHED" = 1 ] && /usr/bin/hdiutil detach "$MNT" -quiet
  /bin/rm -rf "$STAGING"; /bin/rmdir "$MNT" 2>/dev/null
}
trap finish EXIT INT TERM HUP
/usr/bin/ditto "$APP" "$STAGING/HanTool.app" || { echo "STAGE_COPY_FAIL"; exit 5; }
/bin/ln -s /Applications "$STAGING/Applications"
/usr/bin/hdiutil create -volname "HanTool $VERSION" -srcfolder "$STAGING" -format UDZO "$DMG" >/dev/null || { echo "HDIUTIL_FAIL"; exit 5; }
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG" || { echo "DMG_SIGN_FAIL"; exit 5; }
echo "DMG_SIGNED $(sha "$DMG")"

# 2) 공증·staple (기존 프로필)
/usr/bin/xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1 | /usr/bin/grep -E '^\s*(id|status):|Processing complete|Error|error' | /usr/bin/head -6
/usr/bin/xcrun stapler staple "$DMG" 2>&1 | /usr/bin/tail -1
/usr/bin/xcrun stapler validate "$DMG" 2>&1 | /usr/bin/tail -1
/usr/sbin/spctl --assess --type open --context context:primary-signature -vv "$DMG" 2>&1 | /usr/bin/head -3

# 3) appcast (staple 이후 최종 바이트로 서명)
"$ROOT/Vendor/Sparkle/bin/generate_appcast" --account "$ACCOUNT" \
  --download-url-prefix "https://github.com/armsone/HanTool/releases/download/v$VERSION/" \
  -o "$REL/appcast.xml" "$REL" >/dev/null 2>&1 || { echo "APPCAST_FAIL"; exit 6; }
echo "APPCAST_ITEMS $(/usr/bin/grep -c '<item>' "$REL/appcast.xml")"
/usr/bin/grep -E 'sparkle:(version|shortVersionString|minimumSystemVersion|hardwareRequirements)>|enclosure url' "$REL/appcast.xml" | /usr/bin/sed -E 's/sparkle:edSignature="[^"]*"/sparkle:edSignature="(present)"/'

# 4) release.json (홈페이지 규칙 도구)
"$NODE" /Users/armsone/git/NasFinder.com/build/release-metadata.mjs \
  --artifact "SMTranslator-MacOS=$DMG" --version "$VERSION" --build "$BUILD" \
  --minimum-os "macOS 15.4+ (Apple Silicon)" --output "$REL/release.json" || { echo "RELEASE_JSON_FAIL"; exit 6; }

# 5) 자체 생성 DMG 읽기 전용 마운트 확인
/usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$DMG" -quiet && ATTACHED=1
[ "$ATTACHED" = 1 ] || { echo "MOUNT_FAIL"; exit 7; }
MA="$MNT/HanTool.app"
echo "DMG_APP_MAIN_SHA $(sha "$MA/Contents/MacOS/HanTool") match=$([ "$(sha "$MA/Contents/MacOS/HanTool")" = "$MAIN_SHA" ] && echo 1 || echo 0)"
echo "DMG_APP_EXT_SHA $(sha "$MA/$EXT_REL/Contents/MacOS/SMTSafariExtension") match=$([ "$(sha "$MA/$EXT_REL/Contents/MacOS/SMTSafariExtension")" = "$EXT_SHA" ] && echo 1 || echo 0)"
echo "DMG_APP_VERSION $($PB -c 'Print :CFBundleShortVersionString' "$MA/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$MA/Contents/Info.plist") ext $($PB -c 'Print :CFBundleShortVersionString' "$MA/$EXT_REL/Contents/Info.plist")/$($PB -c 'Print :CFBundleVersion' "$MA/$EXT_REL/Contents/Info.plist")"
/usr/bin/codesign --verify --deep --strict "$MA" 2>&1 && echo "DMG_APP_CODESIGN_OK 1" || echo "DMG_APP_CODESIGN_OK 0"
/usr/bin/codesign -dv "$MA" 2>&1 | /usr/bin/grep -E '^TeamIdentifier='
/usr/sbin/spctl --assess --type execute -vv "$MA" 2>&1 | /usr/bin/head -3
echo "DMG_TOP $(/bin/ls "$MNT" | /usr/bin/tr '\n' ' ')"
/usr/bin/hdiutil detach "$MNT" -quiet && ATTACHED=0 && echo "DETACHED 1"

# 6) 산출물 요약
for f in "$DMG" "$REL/appcast.xml" "$REL/release.json"; do echo "ASSET $(/usr/bin/basename "$f") size=$(size "$f") sha256=$(sha "$f")"; done
/bin/cat "$REL/release.json"
