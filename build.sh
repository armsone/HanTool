#!/bin/bash
# HanTool.app 빌드 스크립트
# 사용법: ./build.sh
#   SIGN_IDENTITY          : 서명 인증서 SHA1 (기본: 기존 Developer ID Application, 팀 T7B4EPLHPK)
#   SIGN_TIMESTAMP         : 1이면 보안 타임스탬프 포함(배포/공증용, 네트워크 필요)
#   BROWSER_RUNTIME_SOURCE : 브라우저 엔진 런타임(EngineRuntime) 경로 (기본: BrowserModule/.build/portable-engine/EngineRuntime)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_NAME="HanTool"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
EXECUTABLE_NAME="HanTool"
BUNDLE_ID="com.local.screentranslator"
SPARKLE_DIR="$ROOT_DIR/Vendor/Sparkle"
# 앱 본체 권한: Mail 선택 메시지 읽기용 Apple Events만(hardened runtime 유지, 라이브러리 검증 완화 없음)
ENTITLEMENTS="$ROOT_DIR/Resources/SMTranslator.entitlements"
SIGN_IDENTITY="${SIGN_IDENTITY:-56C14CF3A623A4C64AF71A3D63C248FEAB4D8DB8}"

# shellcheck source=update-config.env
source "$ROOT_DIR/update-config.env"

# 단계 기록: 호출자가 stderr를 버려도 마지막 실패 단계와 swift 오류 줄이 남는다(0600, 로컬 전용).
FAILURE_LOG="$BUILD_DIR/build-failure.log"
CURRENT_STEP="빌드 준비"
BUILD_OK=0
mkdir -p "$BUILD_DIR"
rm -f "$FAILURE_LOG"
step() {
  CURRENT_STEP="$1"
  echo "==> $1"
}
on_exit() {
  local status=$?
  if [ "$BUILD_OK" != 1 ]; then
    (umask 077; printf '마지막 실패 단계: %s (종료 %s)\n' "$CURRENT_STEP" "$status" >> "$FAILURE_LOG")
    [ "$status" -ne 0 ] || status=1
    exit "$status"
  fi
}
trap on_exit EXIT

# swiftc 단계는 입력·도구·옵션·의존·출력이 직전 성공과 모두 같을 때만 재사용한다(scripts/swift_cache.py).
SWIFT_CACHE_DIR="$BUILD_DIR/swift-cache"
SWIFT_BIN_DIR="$SWIFT_CACHE_DIR/bin"
# -enable-batch-mode는 객체 map이 있는 단계에만 쓴다(map 없이 쓰면 Swift 6.4.4에서 임시 객체가 사라져 링크 실패).
SWIFT_JOBS="$(sysctl -n hw.ncpu)"
SWIFT_CACHE=(python3 -I "$ROOT_DIR/scripts/swift_cache.py")
swift_step() {
  local name="$1"
  shift
  "${SWIFT_CACHE[@]}" --name "$name" --root "$ROOT_DIR" --cache-dir "$SWIFT_CACHE_DIR" --failure-log "$FAILURE_LOG" "$@"
}

if [ ! -d "$SPARKLE_DIR/Sparkle.framework" ]; then
  step "Sparkle 의존성 준비"
  "$ROOT_DIR/scripts/bootstrap-sparkle.sh"
fi

if [ ! -f "$ROOT_DIR/Resources/AppIcon.icns" ] || [ "$ROOT_DIR/Resources/AppIcon-source.png" -nt "$ROOT_DIR/Resources/AppIcon.icns" ]; then
  step "앱 아이콘 생성"
  "$ROOT_DIR/scripts/make-icon.sh"
fi

# 브라우저 엔진 런타임 사전 검증 (런타임 프리플라이트)
# 컴파일 및 스테이징 전 필수 확인: BrowserModule/.build/portable-engine/EngineRuntime 또는 BROWSER_RUNTIME_SOURCE
BROWSER_RUNTIME_SOURCE="${BROWSER_RUNTIME_SOURCE:-$ROOT_DIR/BrowserModule/.build/portable-engine/EngineRuntime}"
if [ ! -d "$BROWSER_RUNTIME_SOURCE" ]; then
  echo "오류: 브라우저 엔진 런타임을 찾을 수 없습니다: $BROWSER_RUNTIME_SOURCE" >&2
  exit 1
fi

BUILDER_SCRIPT="$ROOT_DIR/BrowserModule/scripts/build_portable_engine.py"
if [ ! -f "$BUILDER_SCRIPT" ]; then
  echo "오류: portable engine builder 스크립트가 없습니다: $BUILDER_SCRIPT" >&2
  exit 1
fi

step "브라우저 엔진 런타임 아티팩트 검증 (verify_artifact)"
python3 - "$BUILDER_SCRIPT" "$BROWSER_RUNTIME_SOURCE" <<'PY'
import sys, importlib.util
builder_path, runtime_path = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("build_portable_engine", builder_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
problems = mod.verify_artifact(runtime=runtime_path)
if problems:
    print(f"오류: EngineRuntime 아티팩트 검증 실패 ({runtime_path}):", file=sys.stderr)
    for p in problems:
        print(f"  - {p}", file=sys.stderr)
    sys.exit(1)
print(f"==> EngineRuntime 아티팩트 검증 성공 ({runtime_path})")
PY

HTD_ENGINE_BIN="$BROWSER_RUNTIME_SOURCE/htd-engine"
if [ ! -x "$HTD_ENGINE_BIN" ]; then
  echo "오류: EngineRuntime 실행 파일(htd-engine)이 없거나 실행 권한이 없습니다." >&2
  exit 1
fi
if ! lipo -archs "$HTD_ENGINE_BIN" | tr ' ' '\n' | grep -x "$(uname -m)" >/dev/null; then
  echo "오류: htd-engine 아키텍처가 현재 시스템($(uname -m))과 일치하지 않습니다." >&2
  exit 1
fi
if ! codesign --verify --strict "$HTD_ENGINE_BIN" 2>/dev/null; then
  echo "오류: htd-engine 코드 서명이 올바르지 않습니다." >&2
  exit 1
fi

BROWSER_EXPECTED_TEAM="${BROWSER_EXPECTED_TEAM:-T7B4EPLHPK}"
HTD_ENGINE_TEAM="$(codesign -dv "$HTD_ENGINE_BIN" 2>&1 | awk -F'=' '/^TeamIdentifier=/ {print $2}')"
if [ -z "$HTD_ENGINE_TEAM" ]; then
  echo "오류: htd-engine 코드 서명에서 TeamIdentifier를 확인할 수 없습니다." >&2
  exit 1
fi
if [ "$HTD_ENGINE_TEAM" != "$BROWSER_EXPECTED_TEAM" ]; then
  echo "오류: htd-engine TeamIdentifier 불일치 (기대값: $BROWSER_EXPECTED_TEAM, 실제값: $HTD_ENGINE_TEAM)" >&2
  exit 1
fi

# 독립 안정판 브라우저 엔진 런타임(StableEngineRuntime, 1.71.10) 사전 검증
# 현재 소스와의 비교(verify_artifact)는 제외하고, 기존 코드서명·팀·아키텍처·고정 SHA256만 검증한다.
STABLE_EXPECTED_SHA256="549ecfa63af4d08a50e8ae6e41f5ebc3bf50288abbb89b94cd69a478f776591f"
if [ -n "${STABLE_BROWSER_RUNTIME_SOURCE:-}" ]; then
  if [ ! -d "$STABLE_BROWSER_RUNTIME_SOURCE" ]; then
    echo "오류: 지정된 안정판 브라우저 엔진 런타임(STABLE_BROWSER_RUNTIME_SOURCE)을 찾을 수 없습니다: $STABLE_BROWSER_RUNTIME_SOURCE" >&2
    exit 1
  fi
elif [ -d "$ROOT_DIR/BrowserModule/.build/portable-engine/StableEngineRuntime" ]; then
  STABLE_BROWSER_RUNTIME_SOURCE="$ROOT_DIR/BrowserModule/.build/portable-engine/StableEngineRuntime"
elif [ -d "/Applications/HanTool.app/Contents/Resources/StableEngineRuntime" ]; then
  STABLE_BROWSER_RUNTIME_SOURCE="/Applications/HanTool.app/Contents/Resources/StableEngineRuntime"
elif [ -d "/Applications/HanTool.app/Contents/Resources/EngineRuntime" ]; then
  STABLE_BROWSER_RUNTIME_SOURCE="/Applications/HanTool.app/Contents/Resources/EngineRuntime"
else
  echo "오류: 안정판 브라우저 엔진 런타임(StableEngineRuntime 1.71.10)을 찾을 수 없습니다. BrowserModule/.build/portable-engine/StableEngineRuntime 또는 /Applications/HanTool.app/Contents/Resources/(Stable)EngineRuntime이 필요합니다." >&2
  exit 1
fi

STABLE_HTD_ENGINE_BIN="$STABLE_BROWSER_RUNTIME_SOURCE/htd-engine"
if [ ! -x "$STABLE_HTD_ENGINE_BIN" ]; then
  echo "오류: StableEngineRuntime 실행 파일(htd-engine)이 없거나 실행 권한이 없습니다: $STABLE_HTD_ENGINE_BIN" >&2
  exit 1
fi
if ! lipo -archs "$STABLE_HTD_ENGINE_BIN" | tr ' ' '\n' | grep -x "$(uname -m)" >/dev/null; then
  echo "오류: StableEngineRuntime htd-engine 아키텍처가 현재 시스템($(uname -m))과 일치하지 않습니다." >&2
  exit 1
fi
if ! codesign --verify --strict "$STABLE_HTD_ENGINE_BIN" 2>/dev/null; then
  echo "오류: StableEngineRuntime htd-engine 코드 서명이 올바르지 않습니다." >&2
  exit 1
fi
STABLE_HTD_ENGINE_TEAM="$(codesign -dv "$STABLE_HTD_ENGINE_BIN" 2>&1 | awk -F'=' '/^TeamIdentifier=/ {print $2}')"
if [ -z "$STABLE_HTD_ENGINE_TEAM" ]; then
  echo "오류: StableEngineRuntime htd-engine 코드 서명에서 TeamIdentifier를 확인할 수 없습니다." >&2
  exit 1
fi
if [ "$STABLE_HTD_ENGINE_TEAM" != "$BROWSER_EXPECTED_TEAM" ]; then
  echo "오류: StableEngineRuntime htd-engine TeamIdentifier 불일치 (기대값: $BROWSER_EXPECTED_TEAM, 실제값: $STABLE_HTD_ENGINE_TEAM)" >&2
  exit 1
fi
STABLE_HTD_ENGINE_SHA256="$(shasum -a 256 "$STABLE_HTD_ENGINE_BIN" | awk '{print $1}')"
if [ "$STABLE_HTD_ENGINE_SHA256" != "$STABLE_EXPECTED_SHA256" ]; then
  echo "오류: StableEngineRuntime htd-engine SHA256 불일치 (기대값: $STABLE_EXPECTED_SHA256, 실제값: $STABLE_HTD_ENGINE_SHA256)" >&2
  exit 1
fi
step "StableEngineRuntime 사전 검증 성공 ($STABLE_BROWSER_RUNTIME_SOURCE)"

step "빌드 디렉터리 정리"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$APP_BUNDLE/Contents/Frameworks"

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
if [ "$(uname -m)" = "arm64" ]; then
  SWIFT_TARGET="arm64-apple-macos15.0"
else
  SWIFT_TARGET="x86_64-apple-macos15.0"
fi

SWIFT_SOURCES=(
  "$ROOT_DIR"/Sources/*.swift
  "$ROOT_DIR"/Sources/InputMate/*.swift
  "$ROOT_DIR"/Sources/InputMateCore/*.swift
  "$ROOT_DIR"/Sources/BTN/*.swift
  "$ROOT_DIR"/Sources/BTNCore/*.swift
  "$ROOT_DIR"/Sources/CleanUSB/*.swift
)

CCMB_MODULE_DIR="$BUILD_DIR/Modules"
mkdir -p "$CCMB_MODULE_DIR"

# 본체·브라우저·서버 현황이 함께 쓰는 단일 팔레트/계정 테마 모듈
step "HTTThemeCore 정적 모듈 (target: $SWIFT_TARGET)"
swift_step HTTThemeCore \
  --output "$CCMB_MODULE_DIR/libHTTThemeCore.a" \
  --output "$CCMB_MODULE_DIR/HTTThemeCore.swiftmodule" \
  -- xcrun swiftc -j "$SWIFT_JOBS" \
  -O \
  -swift-version 5 \
  -target "$SWIFT_TARGET" \
  -sdk "$SDK_PATH" \
  -module-name HTTThemeCore \
  -parse-as-library \
  -emit-module \
  -emit-module-path "$CCMB_MODULE_DIR/HTTThemeCore.swiftmodule" \
  -emit-library \
  -static \
  -o "$CCMB_MODULE_DIR/libHTTThemeCore.a" \
  -framework AppKit \
  -framework SwiftUI \
  "$ROOT_DIR"/Sources/HTTThemeCore/*.swift
HTD_DEPS=(--dep "$CCMB_MODULE_DIR/HTTThemeCore.swiftmodule")
if compgen -G "$ROOT_DIR/CCMBModule/*.swift" > /dev/null; then
  step "HTTCCMB 정적 모듈 (target: $SWIFT_TARGET)"
  swift_step HTTCCMB \
    --output "$CCMB_MODULE_DIR/libHTTCCMB.a" \
    --output "$CCMB_MODULE_DIR/HTTCCMB.swiftmodule" \
    --dep "$CCMB_MODULE_DIR/HTTThemeCore.swiftmodule" \
    --dep "$SPARKLE_DIR/Sparkle.framework" \
    -- xcrun swiftc -j "$SWIFT_JOBS" \
    -O \
    -swift-version 5 \
    -target "$SWIFT_TARGET" \
    -sdk "$SDK_PATH" \
    -module-name HTTCCMB \
    -emit-module \
    -emit-module-path "$CCMB_MODULE_DIR/HTTCCMB.swiftmodule" \
    -emit-library \
    -static \
    -o "$CCMB_MODULE_DIR/libHTTCCMB.a" \
    -F "$SPARKLE_DIR" \
    -I "$CCMB_MODULE_DIR" \
    -framework Sparkle \
    -framework AppKit \
    -framework SwiftUI \
    -framework WebKit \
    -framework CloudKit \
    -framework ServiceManagement \
    -framework Network \
    -framework Security \
    "$ROOT_DIR"/CCMBModule/*.swift
  HTD_DEPS+=(--dep "$CCMB_MODULE_DIR/HTTCCMB.swiftmodule")
fi

HTD_MODULE_DIR="$BUILD_DIR/Modules"
if ! compgen -G "$ROOT_DIR/BrowserModule/Sources/*.swift" > /dev/null; then
  echo "오류: BrowserModule/Sources 소스 파일을 찾을 수 없습니다." >&2
  exit 1
fi
HTD_SOURCES=("$ROOT_DIR"/BrowserModule/Sources/*.swift)

step "HTTHTDCore 정적 모듈 (target: $SWIFT_TARGET)"
swift_step HTTHTDCore \
  --output "$HTD_MODULE_DIR/libHTTHTDCore.a" \
  --output "$HTD_MODULE_DIR/HTTHTDCore.swiftmodule" \
  "${HTD_DEPS[@]}" \
  --object-map "$BUILD_DIR/HTTHTDCore-Objects." \
  -- xcrun swiftc -j "$SWIFT_JOBS" -enable-batch-mode \
  -O \
  -swift-version 5 \
  -target "$SWIFT_TARGET" \
  -sdk "$SDK_PATH" \
  -module-name HTTHTDCore \
  -D HTT_HOST \
  -I "$CCMB_MODULE_DIR" \
  -parse-as-library \
  -emit-module \
  -emit-module-path "$HTD_MODULE_DIR/HTTHTDCore.swiftmodule" \
  -emit-library \
  -static \
  -o "$HTD_MODULE_DIR/libHTTHTDCore.a" \
  -framework AppKit \
  -framework SwiftUI \
  -framework WebKit \
  -framework AVKit \
  -framework AVFoundation \
  -framework Security \
  -framework Network \
  -framework UniformTypeIdentifiers \
  "${HTD_SOURCES[@]}"

# 본체·도우미·확장은 서로 의존하지 않으므로 병렬로 컴파일한다(바뀌지 않은 것은 재사용).
step "Swift 실행 파일 병렬 컴파일: 본체·브라우저 도우미·웹 앱 실행기·Safari 확장·깨우기 도우미 (target: $SWIFT_TARGET)"
SAFARI_APPEX="$APP_BUNDLE/Contents/PlugIns/SMTSafariExtension.appex"
BROWSER_DIR="$ROOT_DIR/BrowserExtension"
WAKE_HELPER_DIR="$APP_BUNDLE/Contents/Library/LoginItems/HTTWakeHelper.app"
SWIFT_PIDS=()
swift_step HanTool \
  --output "$SWIFT_BIN_DIR/HanTool/HanTool" \
  --install "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME" \
  --dep "$CCMB_MODULE_DIR/libHTTCCMB.a" \
  --dep "$CCMB_MODULE_DIR/HTTCCMB.swiftmodule" \
  --dep "$HTD_MODULE_DIR/libHTTHTDCore.a" \
  --dep "$HTD_MODULE_DIR/HTTHTDCore.swiftmodule" \
  --dep "$CCMB_MODULE_DIR/libHTTThemeCore.a" \
  --dep "$CCMB_MODULE_DIR/HTTThemeCore.swiftmodule" \
  --dep "$SPARKLE_DIR/Sparkle.framework" \
  -- xcrun swiftc -j "$SWIFT_JOBS" \
  -O \
  -swift-version 5 \
  -target "$SWIFT_TARGET" \
  -sdk "$SDK_PATH" \
  -F "$SPARKLE_DIR" \
  -I "$CCMB_MODULE_DIR" \
  -L "$CCMB_MODULE_DIR" \
  -lHTTCCMB \
  -I "$HTD_MODULE_DIR" \
  -L "$HTD_MODULE_DIR" \
  -lHTTHTDCore \
  -lHTTThemeCore \
  -framework Sparkle \
  -framework AppKit \
  -framework SwiftUI \
  -framework ScreenCaptureKit \
  -framework Vision \
  -framework Translation \
  -framework ServiceManagement \
  -framework Carbon \
  -framework WebKit \
  -framework CloudKit \
  -framework NaturalLanguage \
  -framework UniformTypeIdentifiers \
  -framework ApplicationServices \
  -framework SafariServices \
  -framework Network \
  -framework Security \
  -framework AVKit \
  -framework AVFoundation \
  -Xlinker -weak_framework -Xlinker FoundationModels \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -o "$SWIFT_BIN_DIR/HanTool/HanTool" \
  "${SWIFT_SOURCES[@]}" &
SWIFT_PIDS+=($!)
swift_step SMTBrowserHost \
  --output "$SWIFT_BIN_DIR/SMTBrowserHost/SMTBrowserHost" \
  --install "$APP_BUNDLE/Contents/Helpers/SMTBrowserHost" \
  -- xcrun swiftc -j "$SWIFT_JOBS" \
  -O \
  -swift-version 5 \
  -target "$SWIFT_TARGET" \
  -sdk "$SDK_PATH" \
  -module-name SMTBrowserHost \
  -framework AppKit \
  -framework Security \
  -o "$SWIFT_BIN_DIR/SMTBrowserHost/SMTBrowserHost" \
  "$BROWSER_DIR/NativeHost/main.swift" \
  "$ROOT_DIR/Sources/BrowserProtocol.swift" &
SWIFT_PIDS+=($!)
swift_step HanToolWebAppRunner \
  --output "$SWIFT_BIN_DIR/HanToolWebAppRunner/HanToolWebAppRunner" \
  --install "$APP_BUNDLE/Contents/Helpers/HanToolWebAppRunner" \
  -- xcrun swiftc -j "$SWIFT_JOBS" \
  -O \
  -swift-version 5 \
  -target "$SWIFT_TARGET" \
  -sdk "$SDK_PATH" \
  -module-name HanToolWebAppRunner \
  -framework AppKit \
  -framework WebKit \
  -o "$SWIFT_BIN_DIR/HanToolWebAppRunner/HanToolWebAppRunner" \
  "$ROOT_DIR/WebAppRunner/main.swift" \
  "$ROOT_DIR/BrowserModule/Sources/WebAppIcon.swift" \
  "$ROOT_DIR/Sources/HTTThemeCore/SystemSafariVersion.swift" &
SWIFT_PIDS+=($!)
swift_step SMTSafariExtension \
  --output "$SWIFT_BIN_DIR/SMTSafariExtension/SMTSafariExtension" \
  --install "$SAFARI_APPEX/Contents/MacOS/SMTSafariExtension" \
  -- xcrun swiftc -j "$SWIFT_JOBS" \
  -O \
  -swift-version 5 \
  -target "$SWIFT_TARGET" \
  -sdk "$SDK_PATH" \
  -parse-as-library \
  -application-extension \
  -module-name SMTSafariExtension \
  -framework Foundation \
  -framework AppKit \
  -framework SafariServices \
  -framework Translation \
  -framework Vision \
  -framework NaturalLanguage \
  -Xlinker -weak_framework -Xlinker FoundationModels \
  -Xlinker -e -Xlinker _NSExtensionMain \
  -o "$SWIFT_BIN_DIR/SMTSafariExtension/SMTSafariExtension" \
  "$ROOT_DIR/SafariExtension/SafariWebExtensionHandler.swift" \
  "$ROOT_DIR/Sources/BrowserEngineCore.swift" \
  "$ROOT_DIR/Sources/BrowserProtocol.swift" \
  "$ROOT_DIR/Sources/Models.swift" \
  "$ROOT_DIR/Sources/BundledFonts.swift" \
  "$ROOT_DIR/Sources/ImageTextRecognizer.swift" \
  "$ROOT_DIR/Sources/DocumentTextRecognizer.swift" \
  "$ROOT_DIR/Sources/AppleTranslationRefiner.swift" \
  "$ROOT_DIR/Sources/CurrencyAnnotation.swift" &
SWIFT_PIDS+=($!)
swift_step HTTWakeHelper \
  --output "$SWIFT_BIN_DIR/HTTWakeHelper/HTTWakeHelper" \
  --install "$WAKE_HELPER_DIR/Contents/MacOS/HTTWakeHelper" \
  -- xcrun swiftc -target "$SWIFT_TARGET" -sdk "$SDK_PATH" -swift-version 5 -framework AppKit \
    "$ROOT_DIR/WakeHelper/main.swift" \
    -o "$SWIFT_BIN_DIR/HTTWakeHelper/HTTWakeHelper" &
SWIFT_PIDS+=($!)
SWIFT_FAILED=0
for pid in "${SWIFT_PIDS[@]}"; do
  wait "$pid" || SWIFT_FAILED=1
done
[ "$SWIFT_FAILED" = 0 ] || exit 1

# 서명 전 로컬 심볼 제거(앱 용량 절감). 전역 심볼은 남기며, 심볼 해석용 원본은 번들 밖 build/에 둔다.
cp "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME" "$BUILD_DIR/HanTool.unstripped"
xcrun strip -x "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
cp "$SAFARI_APPEX/Contents/MacOS/SMTSafariExtension" "$BUILD_DIR/SMTSafariExtension.unstripped"
xcrun strip -x "$SAFARI_APPEX/Contents/MacOS/SMTSafariExtension"

# 브라우저 번역: Chrome·Whale 네이티브 메시징 도우미, 압축 해제용 확장, Safari 웹 확장(.appex)
APP_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$ROOT_DIR/Info.plist")"
APP_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$ROOT_DIR/Info.plist")"
HELPER_ID="com.local.screentranslator.browserhost"
SAFARI_ID="com.local.screentranslator.safari-extension"
SAFARI_ENTITLEMENTS="$ROOT_DIR/SafariExtension/SafariExtension.entitlements"

mkdir -p "$APP_BUNDLE/Contents/Helpers"


step "받아쓰기 도우미 복사 (whisper-cli)"
HANDY_DIR="$ROOT_DIR/ThirdParty/HandyDictation"
for f in whisper-cli LICENSE NOTICE; do
  if [ ! -f "$HANDY_DIR/$f" ]; then
    echo "오류: $HANDY_DIR/$f 가 없습니다. 받아쓰기 도우미를 준비하세요." >&2
    exit 1
  fi
done
# 정적 연결 확인: 시스템 라이브러리 외 동적 의존성이 있으면 중단
if otool -L "$HANDY_DIR/whisper-cli" | awk '/^[[:space:]]/{print $1}' | grep -v -E '^(/usr/lib/|/System/Library/)' | grep -q .; then
  echo "오류: whisper-cli가 시스템 외 동적 라이브러리에 의존합니다(정적 연결 필요)." >&2
  exit 1
fi
cp "$HANDY_DIR/whisper-cli" "$APP_BUNDLE/Contents/Helpers/whisper-cli"
chmod 755 "$APP_BUNDLE/Contents/Helpers/whisper-cli"
mkdir -p "$APP_BUNDLE/Contents/Resources/Licenses/HandyDictation"
cp "$HANDY_DIR/LICENSE" "$HANDY_DIR/NOTICE" "$APP_BUNDLE/Contents/Resources/Licenses/HandyDictation/"

step "TinyASR 받아쓰기 도우미 복사 (tinyasr-cli)"
TINYASR_DIR="$ROOT_DIR/ThirdParty/TinyASR"
TINY_MODEL="$TINYASR_DIR/tinyasr-ko.tzf.gz"
TINY_MODEL_SHA256="90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0"
if [ ! -f "$TINY_MODEL" ]; then
  curl -fL --proto '=https' -o "$TINY_MODEL.part" \
    "https://huggingface.co/TelegramMessenger/TinyASR/resolve/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models/ko.tzf.gz"
  mv "$TINY_MODEL.part" "$TINY_MODEL"
fi
if [ "$(shasum -a 256 "$TINY_MODEL" | awk '{print $1}')" != "$TINY_MODEL_SHA256" ]; then
  echo "오류: TinyASR 한국어 모델의 SHA-256이 고정값과 다릅니다: $TINY_MODEL" >&2
  exit 1
fi
for f in tinyasr-cli silero_vad.onnx.gz LICENSE NOTICE silero-vad-LICENSE; do
  if [ ! -f "$TINYASR_DIR/$f" ]; then
    echo "오류: $TINYASR_DIR/$f 가 없습니다. scripts/build-tinyasr.sh 로 준비하세요." >&2
    exit 1
  fi
done
if otool -L "$TINYASR_DIR/tinyasr-cli" | awk '/^[[:space:]]/{print $1}' | grep -v -E '^(/usr/lib/|/System/Library/)' | grep -q .; then
  echo "오류: tinyasr-cli가 시스템 외 동적 라이브러리에 의존합니다(정적 연결 필요)." >&2
  exit 1
fi
cp "$TINYASR_DIR/tinyasr-cli" "$APP_BUNDLE/Contents/Helpers/tinyasr-cli"
chmod 755 "$APP_BUNDLE/Contents/Helpers/tinyasr-cli"
mkdir -p "$APP_BUNDLE/Contents/Resources/TinyASR" "$APP_BUNDLE/Contents/Resources/Licenses/TinyASR"
cp "$TINYASR_DIR/silero_vad.onnx.gz" "$TINY_MODEL" "$APP_BUNDLE/Contents/Resources/TinyASR/"
cp "$TINYASR_DIR/LICENSE" "$TINYASR_DIR/NOTICE" "$TINYASR_DIR/silero-vad-LICENSE" "$APP_BUNDLE/Contents/Resources/Licenses/TinyASR/"

step "토렌트 도우미 빌드 (HTTTorrentHelper)"
TORRENT_ENGINE_DIR="$ROOT_DIR/BrowserModule/TorrentPeerEngine"
GO_CMD="${GO_BINARY:-go}"
if ! command -v "$GO_CMD" >/dev/null 2>&1; then
  echo "오류: Go 툴체인을 찾을 수 없습니다 ($GO_CMD). Go 1.26.0 이상이 필요합니다." >&2
  exit 1
fi
# 패치 적용 후의 실제 입력이 직전 성공과 같으면 build/go-cache의 검증된 산출물을 재사용한다(scripts/go_cache.py).
CGO_ENABLED=0 GO_BINARY="$ROOT_DIR/scripts/go_cache.py" HTT_REAL_GO="$(command -v "$GO_CMD")" \
  HTT_GO_ENGINE_DIR="$TORRENT_ENGINE_DIR" HTT_GO_CACHE_DIR="$BUILD_DIR/go-cache" HTT_ROOT="$ROOT_DIR" HTT_FAILURE_LOG="$FAILURE_LOG" \
  bash "$TORRENT_ENGINE_DIR/go-with-partial-receipts.sh" build -trimpath -ldflags="-s -w" -o "$APP_BUNDLE/Contents/Helpers/HTTTorrentHelper" .
OVERLAY_ARCHIVE="$ROOT_DIR/Vendor/VolunteerOverlay/HanToolOverlay-$(uname -m).tar.gz"
if [ "$(uname -m)" = arm64 ] && [ ! -s "$OVERLAY_ARCHIVE" ]; then
  echo "오류: 공개 중계 구성요소가 없습니다. BrowserModule/VolunteerOverlay/README.md에 따라 빌드하세요." >&2
  exit 1
fi
if [ -f "$OVERLAY_ARCHIVE" ]; then
  tar -xzf "$OVERLAY_ARCHIVE" -C "$APP_BUNDLE/Contents/Resources"
  ditto "$ROOT_DIR/BrowserModule/VolunteerOverlay/Notices" "$APP_BUNDLE/Contents/Resources/Licenses/VolunteerOverlay"
fi
# 토렌트 라이브러리 라이선스 복사
if [ -d "$APP_BUNDLE/Contents/Resources" ]; then
  mkdir -p "$APP_BUNDLE/Contents/Resources/Licenses"
  TORRENT_MOD_DIR=""
  if TORRENT_MOD_DIR_RESOLVED="$(cd "$TORRENT_ENGINE_DIR" && "$GO_CMD" list -m -f '{{.Dir}}' github.com/anacrolix/torrent 2>/dev/null)" && [ -n "$TORRENT_MOD_DIR_RESOLVED" ]; then
    TORRENT_MOD_DIR="$TORRENT_MOD_DIR_RESOLVED"
  fi
  if [ -z "$TORRENT_MOD_DIR" ] || [ ! -f "$TORRENT_MOD_DIR/LICENSE" ]; then
    echo "오류: anacrolix/torrent 라이선스 파일을 찾을 수 없습니다 ($TORRENT_MOD_DIR)." >&2
    exit 1
  fi
  cp "$TORRENT_MOD_DIR/LICENSE" "$APP_BUNDLE/Contents/Resources/Licenses/torrent-LICENSE.txt"
  for dependency in golang.zx2c4.com/wireguard gvisor.dev/gvisor; do
    dependency_dir="$(cd "$TORRENT_ENGINE_DIR" && "$GO_CMD" list -m -f '{{.Dir}}' "$dependency")"
    cp "$dependency_dir/LICENSE" "$APP_BUNDLE/Contents/Resources/Licenses/${dependency##*/}-LICENSE.txt"
  done
fi

step "독립 기법 실행기 6종 빌드 (htd-tech-addoncrop / fetchv / flixmate / max / downie / hantool)"
# 각 실행기는 공통 소스와 자기 폴더만으로 따로 컴파일되는 별도 프로그램이다(서로·앱에 링크하지 않음).
TECH_DIR="$APP_BUNDLE/Contents/Helpers/TechniqueExecutors"
mkdir -p "$TECH_DIR"
HTT_SWIFT_CACHE_DIR="$SWIFT_CACHE_DIR" HTT_FAILURE_LOG="$FAILURE_LOG" \
  "$ROOT_DIR/BrowserModule/TechniqueExecutors/build-executors.sh" "$TECH_DIR" "$SWIFT_TARGET" "$SDK_PATH"

step "브라우저 확장 파일 준비 (버전 $APP_VERSION)"
ICON_DIR="$BUILD_DIR/browser-icons"
rm -rf "$ICON_DIR"
mkdir -p "$ICON_DIR"
# 툴바용 그림은 A·가를 크게 하고 여백을 줄인 별도 원본을 쓴다. Dock 아이콘 원본은 유지한다.
BROWSER_ICON_SOURCE="$ICON_DIR/_source-cropped.png"
cp "$ROOT_DIR/Resources/BrowserToolbarIcon-source.png" "$BROWSER_ICON_SOURCE"
for size in 16 32 48 128; do
  sips -z "$size" "$size" "$BROWSER_ICON_SOURCE" --out "$ICON_DIR/icon$size.png" >/dev/null
done
rm -f "$BROWSER_ICON_SOURCE"
# stage_extension <대상 폴더> <manifest 원본>
stage_extension() {
  local dest="$1" manifest="$2"
  mkdir -p "$dest/icons" "$dest/fonts" "$dest/provider-logos"
  cp "$BROWSER_DIR/shared/fx.js" "$BROWSER_DIR/shared/background.js" "$BROWSER_DIR/shared/content.js" \
     "$BROWSER_DIR/shared/popup.html" "$BROWSER_DIR/shared/popup.js" "$BROWSER_DIR/shared/popup.css" \
     "$dest/"
  # 영상 화면 지연 로직은 한툴 브라우저와 공용이라 확장에는 autoshorts.js 앞에 이어 붙인다.
  cat "$ROOT_DIR/Resources/HanToolVideoSync.js" "$BROWSER_DIR/shared/autoshorts.js" > "$dest/autoshorts.js"
  # WKWebExtension은 외부 JS를 한국어 로케일에서 레거시 문자셋으로 읽어 한글이 깨지고 정규식이 오류를 낼 수 있다.
  # 복사본 JS의 비ASCII 문자만 \uXXXX(UTF-16)로 바꿔 인코딩과 무관하게 같은 의미로 읽히게 한다. 원본은 UTF-8 그대로다.
  python3 -I - "$dest/fx.js" "$dest/background.js" "$dest/content.js" "$dest/popup.js" <<'PY'
import sys
for path in sys.argv[1:]:
    text = open(path, encoding="utf-8").read()
    out = []
    for ch in text:
        cp = ord(ch)
        if cp < 128:
            out.append(ch)
        elif cp < 0x10000:
            out.append("\\u%04x" % cp)
        else:
            cp -= 0x10000
            out.append("\\u%04x\\u%04x" % (0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF)))
    open(path, "w", encoding="utf-8", newline="").write("".join(out))
PY
  cp "$ICON_DIR"/icon*.png "$dest/icons/"
  cp "$BROWSER_DIR/shared/icons/auto16.png" "$BROWSER_DIR/shared/icons/auto32.png" "$dest/icons/"
  # 팝업의 구글·DeepL 버튼 공식 로고(번들 안 로컬 파일, 네트워크로 받지 않음).
  cp "$BROWSER_DIR/shared/provider-logos/google-translate.png" "$BROWSER_DIR/shared/provider-logos/deepl-blue.svg" \
     "$BROWSER_DIR/shared/provider-logos/deepl-white.svg" "$BROWSER_DIR/shared/provider-logos/deepl-symbol-"*.svg "$dest/provider-logos/"
  # 고딕/명조/손글씨 글꼴(패키지 번들, 온라인 Google Fonts 의존 안 함). 라이선스(OFL)도 함께 접근 가능하게 둔다.
  cp "$ROOT_DIR/Resources/Fonts"/*.ttf "$dest/fonts/"
  cp "$ROOT_DIR/Resources/Fonts"/*-OFL.txt "$ROOT_DIR/Resources/Fonts"/*-LICENSE.txt "$dest/fonts/"
  sed "s/__SMT_VERSION__/$APP_VERSION/" "$manifest" > "$dest/manifest.json"
  plutil -convert json -o /dev/null "$dest/manifest.json"
}
stage_extension "$APP_BUNDLE/Contents/Resources/BrowserExtension/Chromium" "$BROWSER_DIR/chromium/manifest.json"

step "Safari 웹 확장(.appex) 구성"
mkdir -p "$SAFARI_APPEX/Contents/MacOS" "$SAFARI_APPEX/Contents/Resources"
cp "$ROOT_DIR/SafariExtension/Info.plist" "$SAFARI_APPEX/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$SAFARI_APPEX/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD" "$SAFARI_APPEX/Contents/Info.plist"
plutil -lint "$SAFARI_APPEX/Contents/Info.plist" >/dev/null
stage_extension "$SAFARI_APPEX/Contents/Resources" "$BROWSER_DIR/safari/manifest.json"

step "리소스/Info.plist/프레임워크 복사"
cp "$ROOT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
# 스피커 설정의 테스트 음악
for track in SpeakerFullMix SpeakerCheck SpeakerEqualLevel; do
  install -m 644 "$ROOT_DIR/Resources/$track.mp3" "$APP_BUNDLE/Contents/Resources/$track.mp3"
done
# Endpoint metadata is included only in operator-authorized distributions and sealed by app signing.
if [ -f "$ROOT_DIR/Resources/HanToolRelay.json" ]; then
  cp "$ROOT_DIR/Resources/HanToolRelay.json" "$APP_BUNDLE/Contents/Resources/HanToolRelay.json"
fi
# 외부 AI(AIBI 0.5.3) 공통 런타임과 제공사 레지스트리 — 메일 번역기 원본과 같은 파일
# 원화 환산 공용 파서(메일 서식 보기의 격리된 WKWebView 스크립트가 읽는 번들 파일 — 브라우저 확장과 같은 fx.js)
cp "$BROWSER_DIR/shared/fx.js" "$APP_BUNDLE/Contents/Resources/fx.js"
# 한툴 브라우저의 영상 화면 자동 맞추기(격리된 WKContentWorld에서 읽는 번들 파일)
install -m 644 "$ROOT_DIR/Resources/HanToolVideoSync.js" "$APP_BUNDLE/Contents/Resources/HanToolVideoSync.js"
cp "$ROOT_DIR/Resources/aibi-browser-runtime.js" "$ROOT_DIR/Resources/aibi-providers.json" "$APP_BUNDLE/Contents/Resources/"
# 화면 번역도 stage_extension이 BrowserExtension/Chromium/fonts에 넣은 원본 글꼴과 라이선스를 함께 쓴다.
if [ -d "$ROOT_DIR/Resources/InterfaceIcons" ]; then
  mkdir -p "$APP_BUNDLE/Contents/Resources/InterfaceIcons"
  cp -R "$ROOT_DIR/Resources/InterfaceIcons/"* "$APP_BUNDLE/Contents/Resources/InterfaceIcons/"
fi
if [ -f "$ROOT_DIR/Resources/GeminiLogo.png" ]; then
  cp "$ROOT_DIR/Resources/GeminiLogo.png" "$APP_BUNDLE/Contents/Resources/GeminiLogo.png"
fi
if [ -f "$ROOT_DIR/Resources/HanToolMacCare-SKILL.md" ]; then
  cp "$ROOT_DIR/Resources/HanToolMacCare-SKILL.md" "$APP_BUNDLE/Contents/Resources/HanToolMacCare-SKILL.md"
fi
if [ -d "$ROOT_DIR/ThirdParty/Mole" ]; then
  step "Mole 번들 리소스 복사"
  ditto "$ROOT_DIR/ThirdParty/Mole" "$APP_BUNDLE/Contents/Resources/Mole"
fi
if [ -d "$ROOT_DIR/ThirdParty/Xterm" ]; then
  step "Xterm 번들 리소스 복사"
  ditto "$ROOT_DIR/ThirdParty/Xterm" "$APP_BUNDLE/Contents/Resources/Xterm"
fi
# InputMate 수동 변환용 발음 사전과 고지(앱 Resources에만, 브라우저 확장에는 넣지 않는다).
HANEUL_DIR="$ROOT_DIR/ThirdParty/HaneulKeyboard"
cp "$HANEUL_DIR/phonetic_dictionary.json" "$APP_BUNDLE/Contents/Resources/phonetic_dictionary.json"
mkdir -p "$APP_BUNDLE/Contents/Resources/Licenses/HaneulKeyboard"
cp "$HANEUL_DIR/LICENSE" "$HANEUL_DIR/NOTICE" "$HANEUL_DIR/ACKNOWLEDGEMENTS.md" "$HANEUL_DIR/HaneulKeyboard-MIT-legacy.txt" "$APP_BUNDLE/Contents/Resources/Licenses/HaneulKeyboard/"
ditto "$SPARKLE_DIR/Sparkle.framework" "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"

step "Sparkle 한국어 업데이트 문자열 적용"
SPARKLE_STRINGS="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework/Resources/ko.lproj/Sparkle.strings"
if [ ! -f "$SPARKLE_STRINGS" ]; then
  echo "오류: Sparkle 한국어 문자열 파일이 없습니다: $SPARKLE_STRINGS" >&2
  exit 1
fi
python3 -I - "$SPARKLE_STRINGS" <<'PY'
import plistlib, sys

path = sys.argv[1]
with open(path, "rb") as f:
    raw = f.read()
data = plistlib.loads(raw)

data["You’re up to date!"] = "현재 최신 버전을 사용하고 있습니다."

prefix = "%@ %@ is currently the newest version available."
for key in list(data):
    if key.startswith(prefix):
        data[key] = ""

fmt = plistlib.FMT_BINARY if raw.startswith(b"bplist00") else plistlib.FMT_XML
with open(path, "wb") as f:
    plistlib.dump(data, f, fmt=fmt)
PY

# 브라우저 엔진 런타임 및 에셋 복사
# 사전 검증된 EngineRuntime을 서명 상태 유지하며 루트 Resources로 복사
step "검증된 브라우저 엔진 런타임(EngineRuntime) 복사"
ditto "$BROWSER_RUNTIME_SOURCE" "$APP_BUNDLE/Contents/Resources/EngineRuntime"
step "검증된 안정판 브라우저 엔진 런타임(StableEngineRuntime) 복사"
ditto "$STABLE_BROWSER_RUNTIME_SOURCE" "$APP_BUNDLE/Contents/Resources/StableEngineRuntime"

# BrowserModule/Engine의 모든 *.py 및 *.mjs 복사 (폴백 및 진단용)
if [ -d "$ROOT_DIR/BrowserModule/Engine" ]; then
  step "BrowserModule/Engine 스크립트 복사 (*.py, *.mjs)"
  for item in "$ROOT_DIR/BrowserModule/Engine"/*.py "$ROOT_DIR/BrowserModule/Engine"/*.mjs; do
    [ -e "$item" ] || continue
    cp "$item" "$APP_BUNDLE/Contents/Resources/"
  done
fi

# BrowserModule/Resources의 큐레이션된 브라우저 에셋 복사 (Root Info/icons/entitlements 덮어쓰기 금지)
if [ -d "$ROOT_DIR/BrowserModule/Resources" ]; then
  step "BrowserModule/Resources 브라우저 에셋 복사"
  for f in "$ROOT_DIR/BrowserModule/Resources"/*; do
    [ -e "$f" ] || continue
    fname="$(basename "$f")"
    # aibi-browser-runtime.js, aibi-providers.json은 위에서 복사한 루트 Resources 원본이 기준이므로 덮어쓰지 않는다.
    if [ "$fname" != "Info.plist" ] && [ "$fname" != "AppIcon.icns" ] && [ "$fname" != "SMTranslator.entitlements" ] && [ "$fname" != "aibi-browser-runtime.js" ] && [ "$fname" != "aibi-providers.json" ]; then
      cp -R "$f" "$APP_BUNDLE/Contents/Resources/"
    fi
  done
fi
for asset in aibi-browser-runtime.js aibi-providers.json; do
  if ! cmp -s "$ROOT_DIR/Resources/$asset" "$APP_BUNDLE/Contents/Resources/$asset"; then
    echo "오류: 번들 $asset 내용이 원본 Resources/$asset 와 다릅니다." >&2
    exit 1
  fi
done

PLIST="$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL $SPARKLE_FEED_URL" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :BarobogiBuildStamp $APP_BUILD" "$PLIST" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :BarobogiBuildStamp string $APP_BUILD" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :HTDBuildStamp $APP_BUILD" "$PLIST" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :HTDBuildStamp string $APP_BUILD" "$PLIST"
PUBLIC_KEY_FILE="$ROOT_DIR/Resources/UpdatePublicKey.txt"
if [ -f "$PUBLIC_KEY_FILE" ]; then
  PUBLIC_KEY="$(tr -d '[:space:]' < "$PUBLIC_KEY_FILE")"
  if [[ ! "$PUBLIC_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
    echo "오류: Resources/UpdatePublicKey.txt가 EdDSA 공개키(base64 44자) 형식이 아닙니다." >&2
    exit 1
  fi
  /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $PUBLIC_KEY" "$PLIST"
  step "SUPublicEDKey 포함 (공개키)"
else
  echo "경고: Resources/UpdatePublicKey.txt 없음 — 자동 업데이트가 비활성 상태로 빌드됩니다." >&2
fi
plutil -lint "$PLIST" >/dev/null

SIGN_ARGS=(--force --sign "$SIGN_IDENTITY" --options runtime)
if [ "${SIGN_TIMESTAMP:-0}" = "1" ]; then
  SIGN_ARGS+=(--timestamp)
else
  SIGN_ARGS+=(--timestamp=none)
fi

step "엔진 런타임 사본 재서명 (타임스탬프 통일)"
# 공증(apple)이 요구하는 secure timestamp는 이 단계에서 번들 사본에 한 번에 붙인다.
# 원본 소스 런타임(BROWSER_RUNTIME_SOURCE)은 ditto 복사본이라 영향을 받지 않는다.
RUNTIME_COPY="$APP_BUNDLE/Contents/Resources/EngineRuntime"
if [ -d "$RUNTIME_COPY" ]; then
  RT_SIGN_IDENTITY="$SIGN_IDENTITY" RT_SIGN_DIR="$RUNTIME_COPY" RT_SIGN_TIMESTAMP="${SIGN_TIMESTAMP:-0}" python3 -I - <<'PY'
import os, subprocess, sys

root = os.path.realpath(os.environ["RT_SIGN_DIR"])
identity = os.environ["RT_SIGN_IDENTITY"]
sign_args = ["codesign", "--force", "--sign", identity, "--options", "runtime"]
if os.environ.get("RT_SIGN_TIMESTAMP") == "1":
    sign_args.append("--timestamp")

seen_inodes = set()
count = 0
for dirpath, _, files in os.walk(root):
    for name in sorted(files):
        path = os.path.join(dirpath, name)
        if os.path.islink(path):
            continue
        try:
            with open(path, "rb") as f:
                magic = f.read(4)
        except OSError:
            continue
        if magic not in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"):
            continue
        st = os.stat(path)
        inode_key = (st.st_dev, st.st_ino)
        if inode_key in seen_inodes:
            continue
        seen_inodes.add(inode_key)
        r = subprocess.run(sign_args + [path], capture_output=True, text=True)
        if r.returncode != 0:
            print(f"오류: 엔진 런타임 재서명 실패: {path}\n{r.stderr}", file=sys.stderr)
            sys.exit(1)
        count += 1
print(f"엔진 런타임 사본 {count}개 파일 재서명 완료")
PY
else
  echo "경고: Resources/EngineRuntime 없음 — 재서명 생략" >&2
fi

# 두 엔진 런타임의 같은 파일은 하드링크로 한 벌만 보관한다(앱 용량 절감). 재서명이 링크를 끊으므로 재서명 뒤에 실행한다.
# - 일반 파일: 경로·내용·권한이 완전히 같을 때. com.apple.provenance(시스템이 붙이는 속성) 외의 확장 속성이 있으면 제외한다.
# - Mach-O: 서명을 뺀 내용과 식별자·플래그·팀·런타임 버전·entitlements가 모두 같고 서명만 다를 때, 재서명한 EngineRuntime 쪽을 함께 쓴다.
# - 버전·내용이 다른 파일(htd-engine 등)은 각자 둔다. _internal/tools 실행 파일은 공유하지 않는다(링크 수 검사와의 호환 미확인).
# - 심볼릭 링크는 쓰지 않으며 원본 런타임·설치본은 건드리지 않는다. 링크 뒤 파일 목록·권한·SHA-256을 확인하고 어긋나면 중단한다.
step "두 엔진 런타임 동일 파일 하드링크 공유"
python3 -I - "$APP_BUNDLE" "$APP_BUNDLE/Contents/Resources/EngineRuntime" "$APP_BUNDLE/Contents/Resources/StableEngineRuntime" <<'PY'
import hashlib, os, shutil, stat, subprocess, sys, tempfile

bundle, run_a, run_b = (os.path.realpath(p) for p in sys.argv[1:4])
for run in (run_a, run_b):
    if os.path.islink(run) or not os.path.isdir(run) or not run.startswith(bundle + os.sep):
        raise SystemExit("오류: 앱 번들 밖이거나 올바르지 않은 런타임 경로입니다: " + run)

def sha256(path):
    d = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            d.update(chunk)
    return d.hexdigest()

def with_xattrs(root):
    """확장 속성이 하나라도 붙은 파일의 상대경로 집합(xattr 명령). 이런 파일은 공유하지 않는다."""
    res = subprocess.run(["/usr/bin/xattr", "-r", root], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, check=True)
    lines = res.stdout.decode("utf-8", "surrogateescape").splitlines()
    pairs = (line.rsplit(": ", 1) for line in lines if ": " in line)
    return {os.path.relpath(path, root) for path, name in pairs if name != "com.apple.provenance"}

def manifest(root):
    """상대경로 -> (종류, 권한, 크기, SHA-256 또는 링크 대상). 링크 공유와 무관하게 내용만 기록한다."""
    out = {}
    for cur, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            full = os.path.join(cur, name)
            rel = os.path.relpath(full, root)
            st = os.lstat(full)
            if stat.S_ISLNK(st.st_mode):
                out[rel] = ("l", 0, 0, os.readlink(full))
            elif stat.S_ISDIR(st.st_mode):
                out[rel] = ("d", st.st_mode & 0o7777, 0, "")
            elif stat.S_ISREG(st.st_mode):
                out[rel] = ("f", st.st_mode & 0o7777, st.st_size, sha256(full))
            else:
                raise SystemExit("오류: 지원하지 않는 파일 형식: " + full)
    return out

MACHO = (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca")

def is_macho(path):
    with open(path, "rb") as f:
        return f.read(4) in MACHO

def signature_free(path, work):
    """(서명 속성, 서명을 뺀 SHA-256). 원본은 두고 번들 밖 임시 사본에서만 서명을 뺀다."""
    def codesign(*args):
        return subprocess.run(["/usr/bin/codesign", *args], stdin=subprocess.DEVNULL, capture_output=True, check=True)
    codesign("--verify", "--strict", path)
    info = codesign("-d", "--verbose=4", "--all-architectures", path).stderr.decode("utf-8", "replace")
    props = []
    for line in info.splitlines():
        if line.startswith(("Identifier=", "TeamIdentifier=", "Runtime Version=")):
            props.append(line)
        elif line.startswith("CodeDirectory "):
            props.extend(part for part in line.split() if part.startswith("flags="))
    props.append(codesign("-d", "--all-architectures", "--entitlements", "-", "--xml", path).stdout)
    copy = os.path.join(work, "macho")
    shutil.copyfile(path, copy)
    codesign("--remove-signature", copy)
    digest = sha256(copy)
    os.remove(copy)
    return props, digest

before = (manifest(run_a), manifest(run_b))
skip_xattr = with_xattrs(run_a) | with_xattrs(run_b)

replaced = set()
shared = shared_bytes = 0
with tempfile.TemporaryDirectory() as work:
    for rel, entry in sorted(before[0].items()):
        other = before[1].get(rel)
        if entry[0] != "f" or other is None or other[0] != "f" or other[1] != entry[1]:
            continue   # 한쪽에만 있거나 종류·권한이 다르면 공유하지 않는다
        if rel.startswith("_internal/tools/") or rel in skip_xattr:
            continue
        pa, pb = os.path.join(run_a, rel), os.path.join(run_b, rel)
        sa, sb = os.lstat(pa), os.lstat(pb)
        if sa.st_dev != sb.st_dev or sa.st_ino == sb.st_ino:
            continue
        if getattr(sa, "st_flags", 0) != getattr(sb, "st_flags", 0):
            continue
        if sa.st_nlink != 1 or sb.st_nlink != 1:
            continue   # 이미 다른 곳과 연결된 파일은 건드리지 않는다
        if entry != other:
            if not (is_macho(pa) and is_macho(pb)) or signature_free(pa, work) != signature_free(pb, work):
                continue
        tmp = pb + ".htd-share-tmp"
        os.link(pa, tmp)
        os.replace(tmp, pb)
        replaced.add(rel)
        shared += 1
        shared_bytes += sb.st_size

after = (manifest(run_a), manifest(run_b))
expected_b = {rel: (before[0][rel] if rel in replaced else entry) for rel, entry in before[1].items()}
if after[0] != before[0] or after[1] != expected_b:
    raise SystemExit("오류: 하드링크 공유 전후 런타임 파일 목록 또는 내용이 달라져 빌드를 중단합니다.")
for run, files in ((run_a, after[0]), (run_b, after[1])):
    for rel, entry in files.items():
        if entry[0] == "f" and os.lstat(os.path.join(run, rel)).st_nlink != (2 if rel in replaced else 1):
            raise SystemExit("오류: 예상하지 못한 하드링크가 있습니다: " + rel)
print(f"    공유 {shared}개, {shared_bytes}바이트 (파일 목록·권한·SHA-256 확인)")
PY

step "Sparkle 내부 구성요소 서명 (안쪽부터)"
FW="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
codesign "${SIGN_ARGS[@]}" "$FW/Versions/B/XPCServices/Installer.xpc"
codesign "${SIGN_ARGS[@]}" --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
codesign "${SIGN_ARGS[@]}" "$FW/Versions/B/Autoupdate"
codesign "${SIGN_ARGS[@]}" "$FW/Versions/B/Updater.app"
codesign "${SIGN_ARGS[@]}" "$FW"

step "브라우저 도우미·토렌트 도우미·Safari 확장 서명"
# 도우미: 권한 없음(hardened runtime). 앱 엔진은 이 식별자 + 같은 팀 서명만 연결을 받는다.
codesign "${SIGN_ARGS[@]}" --identifier "$HELPER_ID" "$APP_BUNDLE/Contents/Helpers/SMTBrowserHost"
OVERLAY_RUNTIME="$APP_BUNDLE/Contents/Resources/HanToolOverlay"
if [ -d "$OVERLAY_RUNTIME" ]; then
  while IFS= read -r -d '' binary; do
    codesign "${SIGN_ARGS[@]}" "$binary"
  done < <(find "$OVERLAY_RUNTIME" -type f \( -name '*.so' -o -name '*.dylib' \) -print0)
  codesign "${SIGN_ARGS[@]}" --identifier "com.local.screentranslator.volunteer-overlay" "$OVERLAY_RUNTIME/HanToolOverlay"
fi
codesign "${SIGN_ARGS[@]}" --identifier "com.local.screentranslator.webapp-runner" "$APP_BUNDLE/Contents/Helpers/HanToolWebAppRunner"
codesign "${SIGN_ARGS[@]}" --identifier "com.local.screentranslator.whisper-cli" "$APP_BUNDLE/Contents/Helpers/whisper-cli"
codesign "${SIGN_ARGS[@]}" --identifier "com.local.screentranslator.tinyasr-cli" "$APP_BUNDLE/Contents/Helpers/tinyasr-cli"
# 독립 기법 실행기: 권한 없음(hardened runtime), 각각 자기 식별자로 서명
for tech_bin in "$APP_BUNDLE/Contents/Helpers/TechniqueExecutors"/htd-tech-*; do
  [ -f "$tech_bin" ] || continue
  codesign "${SIGN_ARGS[@]}" --identifier "com.local.screentranslator.$(basename "$tech_bin")" "$tech_bin"
done

TORRENT_HELPER_ID="com.local.screentranslator.torrent-helper"
if [ -f "$APP_BUNDLE/Contents/Helpers/HTTTorrentHelper" ]; then
  codesign "${SIGN_ARGS[@]}" --identifier "$TORRENT_HELPER_ID" "$APP_BUNDLE/Contents/Helpers/HTTTorrentHelper"
fi
# Safari 확장: 앱 샌드박스만(앱 그룹·임시 예외 없음)
plutil -lint "$SAFARI_ENTITLEMENTS" >/dev/null
codesign "${SIGN_ARGS[@]}" --entitlements "$SAFARI_ENTITLEMENTS" --identifier "$SAFARI_ID" "$SAFARI_APPEX"

# 잠자기 깨어남 헬퍼 (SMAppService.loginItem)
mkdir -p "$WAKE_HELPER_DIR/Contents/MacOS"
cp "$ROOT_DIR/WakeHelper/Info.plist" "$WAKE_HELPER_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$WAKE_HELPER_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD" "$WAKE_HELPER_DIR/Contents/Info.plist"
codesign "${SIGN_ARGS[@]}" --identifier "com.local.screentranslator.wake-helper" "$WAKE_HELPER_DIR"

step "Mole 내장 Mach-O 도우미 서명"
for mole_bin in "$APP_BUNDLE/Contents/Resources/Mole/bin/analyze-go" "$APP_BUNDLE/Contents/Resources/Mole/bin/status-go"; do
  if [ -f "$mole_bin" ]; then
    codesign "${SIGN_ARGS[@]}" "$mole_bin"
  fi
done

step "앱 서명 (identity: $SIGN_IDENTITY, identifier: $BUNDLE_ID, entitlements: Apple Events)"
plutil -lint "$ENTITLEMENTS" >/dev/null
codesign "${SIGN_ARGS[@]}" --entitlements "$ENTITLEMENTS" --identifier "$BUNDLE_ID" "$APP_BUNDLE"

codesign --verify --deep --strict "$APP_BUNDLE"
step "빌드 완료: $APP_BUNDLE"
BUILD_OK=1
