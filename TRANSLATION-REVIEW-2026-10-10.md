# 바로보기 번역 개선 검토 및 작업 기록

- 작성일: 2026-10-10, 한국 시각
- 대상: Barobogi-MacOS
- 범위: 이 대화에서 진행한 번역 비교, 웹 번역 연동, 오프라인 번역 가능성 조사와 구현 상태
- 현재 상태: **사용자 요청으로 중단. 재개 지시 전까지 추가 구현·빌드·설치를 하지 않는다.**
- 이 문서는 작업 기록이며 기능 완료나 공개 릴리스를 의미하지 않는다.

## 1. 요청과 결정의 흐름

1. 기존 번역이 느리거나 의미를 잘못 잡는 문제를 검토하고, DeepL을 선택 가능한 번역으로 추가할 수 있는지 조사했다.
2. 기본 번역은 현재 방식으로 유지하고, 전문적인 번역이 필요할 때 버튼을 눌러 현재 페이지에만 다른 번역기를 적용하는 방향을 정했다.
3. macOS 기본 번역, Apple Intelligence 직접 번역, Google, DeepL을 비교했다. 특히 `TypeSafe A raises Series AI`가 출시인지 투자 유치인지 확인했다.
4. 사용자는 API 없이 백그라운드 웹 번역을 활용하는 AIBI 방식으로 현재 페이지 Google 번역을 적용하도록 요청했다.
5. 처음 제안한 문단당 4,000자 기준은 사용자 임의의 숫자였으며, 이후 **4,000자 고정 기준을 버리고 문맥과 실제 서비스 제한을 기준으로 처리**하도록 수정했다.
6. TranslateGemma 4B 등 로컬 번역 모델과 Google Translate 앱의 오프라인 언어 파일 재사용 가능성을 검토했다.
7. 사용자가 번역 수준 개선을 일단 멈추고 추후 다시 진행하겠다고 지시했다. 16:56에 관련 작업 프로세스와 임시 페이지 서버 종료를 확인했다.

## 2. 문제 문장의 의미와 실제 비교

원문은 [TypeSafe의 Series AI 블로그 글](https://typesafe.ai/blog/series-ai)에 있는 문장이다.

> TypeSafe A raises Series AI

해당 글의 문맥에서 `raises`는 **투자를 유치한다**는 뜻이다. 제품 출시라는 해석은 맞지 않는다. 다만 입력 문장 자체의 `A`와 `AI` 배치가 일반적인 투자 발표 제목과 달라, 단독 문장만 처리하면 오류가 생길 수 있다. 의도적으로 배치한 표현인지에 대해서는 확정하지 않았다.

### 실제 실행에서 얻은 번역

| 경로 | 관찰된 출력 | 의미 판단 |
| --- | --- | --- |
| macOS 기본 번역, lowLatency 요청 | TypeSafe A가 시리즈 AI를 출시합니다 | 투자 유치를 출시로 잘못 해석 |
| macOS 기본 번역, highFidelity 요청 | TypeSafe A가 시리즈 AI를 육성한다 | 문맥과 맞지 않음 |
| Apple Intelligence 기반 Foundation Models 직접 번역 | TYPE SAFE A가 시리즈 AI를 연산한다 | 문맥과 맞지 않음 |
| Google 웹 번역 | TypeSafe A가 시리즈 AI 투자를 유치했습니다. | 투자 유치 의미를 반영 |
| DeepL 웹 번역 | TypeSafe A, 시리즈 AI 투자 유치 | 투자 유치 의미를 반영 |

- 기본 번역 두 경로에서 관찰된 시간은 각각 약 0.803초와 2.219초, Foundation Models 직접 번역은 약 2.423초였다. 단일 실행 관찰값이며 일반적인 성능 순위를 뜻하지 않는다.
- highFidelity는 요청한 설정이다. 실행 결과에서 실제 내부 엔진의 정체까지 확인할 수 있었던 것은 아니다.
- 문맥 검토 결과와 자동 번역 결과는 구분해야 한다. 문장의 투자 발표 문맥을 함께 제공하는 것이 의미 판단에 중요하다.
- 이 결과는 짧은 문장 하나에 대한 비교이며, Apple Intelligence나 다른 번역기의 전반적인 한국어 품질을 평가한 것은 아니다.

## 3. Google과 DeepL의 백그라운드 웹 번역 비교

### 비교 조건

- 짧은 입력: 위 문장, JavaScript 기준 27자.
- 긴 입력: 컴퓨팅 역사에 관한 공개 합성 영어 문단, 3,885자. ASCII로 구성하여 JavaScript 길이와 문자 수가 일치했다.
- 화면 안의 유효한 크기 1,100×800 호스트에 WKWebView를 붙이고 불투명 덮개 아래에서 번역을 실행했다.
- 최초 화면 밖 호스트를 사용한 비교는 유효한 검증으로 채택하지 않았다.
- 구현·웹 비교 담당의 실제 응답 모델은 Claude Sonnet 5였다.

### 결과와 해석

| 항목 | Google | DeepL |
| --- | --- | --- |
| 짧은 문장 | 투자 유치로 번역 | 투자 유치로 번역 |
| 3,885자 입력 확인 | 전체 입력 일치 | 전체 입력 일치 |
| 긴 결과 길이 | 2,075자 | 첫 저장 결과 761자, 반복 관찰 약 761~768자 |
| 원문 마지막 문장 대응 | 확인 | 결과가 중간에서 끝남 |
| 서비스 한도 경고 | 관찰되지 않음 | 관찰되지 않음 |

이번 조건에서는 Google이 전체 문단을 반환했고 DeepL은 일부만 반환했다. **DeepL의 정확한 글자 수 제한이 원인이라고 확정하지 않았다.** 같은 현상이 반복되었지만 경고나 원인을 명확히 보여 주는 증거는 없었다.

Google 약 1초, DeepL 약 2.1~3.6초로 기록된 값은 입력 일치 확인 후 결과 안정화까지의 대기 시간이다. 입력·지우기·초기 로딩을 모두 포함한 체감 시간은 아니며 캐시 영향도 분리하지 않았다. 따라서 일반적인 속도 벤치마크로 인용하지 않는다.

### 당시 남겨 둔 임시 근거

- `/private/tmp/barobogi-web-compare/result.md`: 비교 조건, 결과, 팀장 판정.
- `/private/tmp/barobogi-web-compare/output/Google-긴문단.txt`: Google 결과.
- `/private/tmp/barobogi-web-compare/output/DeepL-긴문단.txt`: DeepL 결과.
- `/private/tmp/barobogi-web-compare/long_source.txt`: 긴 비교 원문.

위 경로는 임시 폴더라 운영체제 정리 후 없어질 수 있다. 핵심 수치와 한계는 이 문서에 옮겼다.

## 4. 구현 방향과 중단 당시 상태

### 유지할 제품 동작

- 기본은 기존 macOS 번역 및 기존 보정 흐름을 유지한다.
- 사용자가 버튼을 눌렀을 때 현재 페이지에만 Google 번역을 적용한다.
- 페이지 이동·중지 시 현재 페이지의 선택 상태를 정리한다.
- 웹 번역에는 필요한 텍스트만 전달한다. 페이지 전체 HTML이나 이미지 OCR을 자동으로 함께 보내는 방향은 채택하지 않았다.
- 문단 문맥을 보존하고, 실제 입력 제한을 넘는 경우에만 문장 경계 등 안전한 위치에서 나눈다.

### 초기 구현에 반영된 내용

- 브라우저 팝업에 현재 페이지 Google 번역과 중지 동작을 추가했다.
- 현재 페이지 번역기 선택 상태, 관련 메시지, 번역 캐시 구분과 페이지 이동 시 해제 처리를 추가했다.
- 브라우저에서 웹 번역 경로를 사용할 수 있도록 연결을 변경했다.
- 초기 수정본은 제품 버전 **0.7.10**, 빌드 번호 **202610101639**로 빌드 및 서명했다.
- **이 채팅에서 수정본을 교체 설치하거나 커밋·푸시·릴리스하지 않았다.**

### 후속 검토에서 발견한 문제

1. 백그라운드 번역 중 별도 진행 창이 나타나는 문제.
2. Google 텍스트 전송 동의로 가는 설정 화면이 숨겨져 있어 동의를 진행하기 어려운 문제.
3. 4,000자 고정 기준과 긴 텍스트 누락 가능성.
4. 일부 번역 조각이 실패했을 때 빈 문자열로 처리되어 원문이 빠질 수 있는 문제.
5. 텍스트 노드별 처리로 문단 문맥이 나뉘는 문제.
6. 기본 자동 번역과 Google 선택 상태의 우선순위 및 중지 후 복원 처리.
7. 현재 탭·현재 문서에 대한 사용자 선택 검증과 Safari 지원 상태 표시.

위 문제에 대한 보완 작업을 시작했지만, **중단 시점의 수정 전체가 검증·완료되었다고 판정하지 않았다.** 후속 작업 중 빌드 완료 알림도 있었으나 그것만으로 기능 완료를 의미하지 않는다. 재개 시 현재 소스와 다른 채팅의 변경을 먼저 확인해야 한다.

관련 파일은 `Sources/WebTranslatorEngine.swift`, `Sources/BrowserIntegration.swift`, `Sources/AISettingsView.swift`와 `BrowserExtension/shared/`의 팝업·메시지·페이지 처리 파일들이다. 이 파일에는 기존 변경과 다른 작업의 변경도 섞여 있으므로 현재 차이 전체를 이 채팅의 변경으로 간주하지 않는다.

### 다른 채팅과의 관할

다른 채팅은 원문 제거, 배경 복원, 글꼴·크기·위치와 이미지 표시 문제를 담당한다. 공유 `content.js`와 빌드 경로가 겹쳐 동시 편집·빌드를 피하도록 조율했다. 그 채팅이 전달한 0.7.11 빌드·설치 계획은 이 채팅의 완료 결과가 아니다. 현재 설치 버전은 재개 시 별도로 확인한다.

## 5. Google Translate 앱의 오프라인 파일을 재사용할 수 있는가

### 확인한 내용

Google Translate iPhone 앱이 받은 언어 파일을 다른 앱이 추출하여 직접 불러오는 **공식 지원 경로는 확인하지 못했다.** 파일의 암호화 여부나 내부 형식을 확인한 것은 아니며, 기술적으로 절대 불가능하다고 결론 낸 것도 아니다.

대신 Google의 **ML Kit 기기 내 번역**은 공식 문서에서 Google Translate 앱의 오프라인 모드와 같은 모델을 사용한다고 명시한다. 직접 파일을 가져오는 대신 SDK가 필요한 언어 모델을 다운로드·관리하는 방식이다. [Google ML Kit 번역 개요](https://developers.google.com/ml-kit/language/translation)

- iOS·Android 앱에서 공식적으로 제공된다.
- 한국어를 지원한다. [지원 언어](https://developers.google.com/ml-kit/language/translation/translation-language-support)
- 번역은 기기 안에서 처리한다. 최초 언어 모델 다운로드는 필요하다.
- 언어 모델은 약 30MB 수준으로 안내된다. 실제 전체 메모리·저장공간은 앱 구성과 언어 수에 따라 달라진다.
- 단순하고 일상적인 번역 용도가 중심이며, 웹 Google Translate와 같은 품질이라고 보장하지 않는다.
- 영어가 아닌 두 언어 사이의 번역은 영어를 거치는 구조로 품질 차이가 생길 수 있다.

**현재 바로보기는 네이티브 macOS 앱이다.** iOS SDK가 네이티브 Mac 또는 Mac Catalyst에서 그대로 지원된다는 보장은 확인하지 못했다. iPhone·Android 확장 시에는 유망하지만, 현재 Mac 앱에 곧바로 적용 가능한 해법으로 확정하지 않았다.

참고 원문:

- [ML Kit iOS 번역](https://developers.google.com/ml-kit/language/translation/ios)
- [ML Kit 안내](https://developers.google.com/ml-kit/guides)
- [ML Kit 알려진 문제](https://developers.google.com/ml-kit/known-issues)
- [Google Translate iOS 오프라인 언어 다운로드](https://support.google.com/translate/answer/6142473?co=GENIE.Platform%3DiOS&hl=en)

## 6. Chrome의 기기 내 Translator API 실제 확인

Google은 Chrome의 웹페이지와 확장 프로그램에서 사용할 수 있는 Translator API를 제공한다. 언어 모델을 기기에 받아 사용하는 공식 경로이며 한국어도 지원 범위에 포함된다. [Translator API](https://developer.chrome.com/docs/ai/translator-api), [확장 프로그램의 AI 기능](https://developer.chrome.com/docs/extensions/ai)

### 이 Mac에서 관찰한 결과

- 설치된 Chrome: **154.0.8037.98**.
- 여유 공간: 약 **257GiB**. 낮은 여유 공간이나 오래된 버전만으로 원인을 설명할 상황은 아니었다.
- 자체 임시 페이지에서 영어→한국어 `Translator.availability()` 결과: **unavailable**.
- 실제 생성 요청: **NotSupportedError: Unable to create translator for the given source and target language.**
- 영어→스페인어와 영어→일본어도 **unavailable**.
- 정확한 원인은 확정하지 못했다. 특정 한국어 모델만의 문제라고 볼 수는 없었다.
- Chrome 설정·플래그·정책을 변경하거나 모델 다운로드 성공을 확인한 것은 아니다.

따라서 Chrome 오프라인 API는 후보로 남겼으며, 정상 동작이 확인된 Google 웹 번역을 대체하지 않았다. 네이티브 WKWebView와 Chrome의 실행 환경도 다르므로 Chrome API 지원을 Mac 앱의 지원으로 간주하지 않는다.

임시 확인 페이지 서버 `127.0.0.1:18765`는 중단 시 종료했다. 당시 페이지 소스와 화면 기록은 `/private/tmp/barobogi-offline-check/`에 남겼지만 임시 자료다.

추가 공식 자료:

- [Chrome 기기 내 AI API](https://developer.chrome.com/docs/ai/built-in-apis)
- [Google 공식 번역·언어 감지 데모](https://chrome.dev/web-ai-demos/translation-language-detection-api-playground/)

## 7. TranslateGemma 4B 등 로컬 모델 검토

[TranslateGemma 4B](https://huggingface.co/google/translategemma-4b-it)는 Google의 번역 전용 공개 가중치 모델이다. 공식 설명은 55개 언어와 약 2,000토큰 입력 길이, 출발·도착 언어를 지정하는 전용 형식을 안내한다. Gemma 이용 조건이 적용된다. [Google 공식 소개](https://blog.google/innovation-and-ai/technology/developers-tools/translategemma/)

- 문맥을 보존하는 한국어 로컬 번역 후보로 검토했다.
- 사용자가 제시한 커뮤니티 4비트 GGUF 약 2.6GB 정보는 이 작업에서 실제 파일 다운로드로 확인하지 않았다.
- 모델을 설치하거나 실제 번역·속도·메모리를 측정하지 않았다.
- Google 웹 번역과 같은 품질이라고 확인한 것도 아니다.
- Qwen3 4B는 번역과 일반 작업을 함께 하는 대안으로 언급되었지만 실제 비교하지 않았다.

현재는 다운로드 크기만으로 적합성을 판단하기보다 실제 기기에서 문맥 정확도, 초기 로딩, 처리 시간과 메모리를 함께 확인해야 하는 후보 상태다.

## 8. 재개 시 우선순위

이 목록은 후속 제안이며, 중단 지시를 해제하거나 자동 실행하는 지시가 아니다.

1. 다른 채팅의 완료 결과와 현재 설치 버전, 미커밋 변경을 확인하여 작업 기준을 고정한다.
2. 진행 중이던 Google 페이지 선택 번역 보완의 실제 반영 범위를 확인한다.
3. 원문 누락 방지, 전송 동의 접근, 현재 페이지 한정 적용과 중지 후 복원을 먼저 마무리한다.
4. 문단 문맥을 유지하면서 실제 서비스 제한에서만 나누도록 처리한다. 임의의 4,000자 고정값은 사용하지 않는다.
5. 사용자가 다시 검증을 요청하면 실제 기사 문단을 대상으로 의미 정확도·누락·체감 속도를 확인한다.
6. 로컬 번역은 Chrome API 사용 불가 원인을 해결할 가치가 있는지와 TranslateGemma의 실제 실행 비용을 비교한다.
7. iPhone·Android에서는 ML Kit를 별도 후보로 검토한다. Mac 지원 여부는 공식 지원과 실제 빌드 근거로 판단한다.

## 9. 상태 구분

| 항목 | 이 대화에서 확인한 상태 |
| --- | --- |
| 문장 의미 | 투자 유치로 판단 |
| Google·DeepL 웹 번역 실행 | 짧은 문장과 긴 합성 문단에서 확인 |
| 초기 Google 버튼 소스 변경 | 반영 |
| 초기 0.7.10 빌드·서명 | 확인 |
| 후속 보완 | 수정 진행 후 중단, 전체 완료 판정 없음 |
| 이 채팅의 교체 설치·실행 | 수행하지 않음 |
| 실제 브라우저 확장 버튼 전체 흐름 | 완료 검증 없음 |
| Chrome 오프라인 번역 | 실제 실행 불가 확인, 원인 미확정 |
| ML Kit·TranslateGemma 설치 및 성능 측정 | 수행하지 않음 |
| 커밋·푸시·공개 릴리스 | 수행하지 않음 |
| 번역 개선 작업 | 사용자 요청으로 중단 |

기존 사용자 변경과 다른 채팅의 작업은 보존한다. 이 기록 작성은 문서 정리만 수행하며 번역 개선 작업의 재개를 뜻하지 않는다.
