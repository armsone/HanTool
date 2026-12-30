# 외부 의존성

| 이름 | 버전 | 용도 | 출처 | SHA256 (tar.xz) | 라이선스 |
|---|---|---|---|---|---|
| Sparkle | 2.10.0 | 자동 업데이트 (SPUStandardUpdaterController) | https://github.com/sparkle-project/Sparkle/releases/download/2.10.0/Sparkle-2.10.0.tar.xz | c2bf58aa8387266ac179357b1415d6f2635f044da8be41042af32425dae6da0c | MIT 등 (Sparkle-LICENSE) |

- `scripts/bootstrap-sparkle.sh`가 위 URL/SHA256을 검증한 뒤 `Vendor/Sparkle/`(git 무시)에 풉니다.
- 앱 번들에는 `Contents/Frameworks/Sparkle.framework`로 심볼릭 링크를 보존(ditto)해 포함되고,
  내부 XPC/Autoupdate/Updater.app → 프레임워크 → 앱 순서로 같은 Developer ID로 재서명됩니다.

| tinyasr | commit c2e03f26442a | 받아쓰기 TinyASR 한국어 도우미(`Contents/Helpers/tinyasr-cli`) | https://github.com/dkaraush/tinyasr | 소스에서 `scripts/build-tinyasr.sh`로 빌드 | Apache-2.0 (TinyASR/LICENSE) |
| TinyASR 한국어 모델 | 리비전 0b8ad96c (37,771,646바이트) | 앱 리소스 내장 기본 받아쓰기 모델 | https://huggingface.co/TelegramMessenger/TinyASR | 90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0 | Apache-2.0 (YODAS v3 CC BY 3.0 학습, TinyASR/NOTICE) |
| Silero VAD | tinyasr 저장소 배포본 | TinyASR 음성 구간 검출 | https://github.com/snakers4/silero-vad | 4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13 (gz) | MIT (TinyASR/silero-vad-LICENSE) |

## 번들 데이터

| 이름 | 버전 | 용도 | 출처 | SHA256 | 라이선스 |
|---|---|---|---|---|---|
| Public Suffix List | 2026-11-17_16-14-34_UTC (commit 09c1b150f33c6145a73afcf7db0fb872fc54b4d1) | 저장된 로그인을 `www.` 사이트에 제안할 때 같은 운영자 경계(co.kr·github.io·surge.sh 등 공용 접미사 제외) 판정 | https://publicsuffix.org/list/public_suffix_list.dat | 809adae1a2cb1621b70165c11e0d14412d3f104f40a4ebed9a99e23c54f78d71 | MPL-2.0 |

- 원본 그대로 `BrowserModule/Resources/public_suffix_list.dat`에 두고, 빌드가 앱 `Contents/Resources/`로 복사합니다.
- `PublicSuffixList.bundledSHA256`과 해시가 다르거나 파일이 없거나 파싱에 실패하면 목록을 쓰지 않고 `www` 제안을 모두 차단합니다(fail closed).
- 갱신: 위 URL에서 새로 받아 파일을 교체하고 `shasum -a 256` 값을 `PublicSuffixList.bundledSHA256`, 이 표, THIRD-PARTY-NOTICES.txt에 함께 반영합니다.

## 내부 구성 요소(외부 의존성 아님)

| 이름 | 버전 | 용도 | 출처 |
|---|---|---|---|
| AIBI 공통 런타임·제공사 레지스트리 | 0.5.3 | 외부 AI(ChatGPT·Claude·Gemini) 웹 로그인 번역 | 같은 소유자의 AIBI 프로젝트. `MailTranslator-MacOS/Resources`의 파일과 바이트 단위로 동일한 복사본(`Resources/aibi-browser-runtime.js`, `Resources/aibi-providers.json`) |

- 호스트 한정 수정(Barobogi `Sources/AIBIMacEngine.swift`만, 런타임·레지스트리 파일은 그대로): 실행 웹 보기의 모든 페이지 스크립트(초안 확인·런타임 주입·프롬프트 입력·전송·관찰)를
  실행 세대·작업 취소·현재 웹 보기·로드 완료·공식 실행 origin(인증 경로 제외) 확인 뒤에만 실행하고, 스크립트 첫 줄에서 실제 location을 같은 허용 목록으로 다시 확인한다.
  이 수정은 정본 AIBI나 MailTranslator-MacOS에 반영된 것이 아니며, 두 저장소와 동작이 같다는 뜻이 아니다.
