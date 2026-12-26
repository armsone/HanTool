# 바로보기 시리즈 — 원화 환산 기능 적용 결과

시작: 2026-10-17 11:21 KST. 구현·빌드·설치 마감: 12:05:20 KST. 약 44분(벽시계 기준, 시작 초·단조시계 초기값은 미기록). 사용자 지시로 완료 보고 뒤 현재 채팅을 보관한다.

범위는 요청된 환율 안내 기능이다. Mac·iPhone/iPad·Windows 브라우저 확장 세 제품을 대상으로 했으며, Android 대응 프로젝트는 현재 작업 폴더에서 발견하지 않았다. 기존 제품 전체 재동기화나 공개 릴리즈가 아니다. 사용자 승인 시안대로 기존 번역을 유지하면서 텍스트 금액 오른쪽에는 작고 옅은 괄호, 이미지 속 금액 바로 아래에는 작은 반투명 말풍선을 추가했다.

## 실제 적용 상태

| 대상 | 버전 변경 | 소스·산출물 확인 | 설치·실행 | 남은 확인 |
|---|---|---|---|---|
| Mac / Safari·Chromium 번들 | 0.7.97 → 0.8.0 (202610171137) | 최종 build.sh 종료0, 기존 서명 사용, 앱·Safari appex·양쪽 manifest 버전 일치, 번들 fx.js 3곳과 최종 소스 일치 | /Applications/Barobogi.app 기존 앱 종료·데이터 폴더를 건드리지 않는 번들 교체·재실행, PID30043 확인 | 실제 화면/메일/각 브라우저의 표시와 네트워크 단절·복귀 동작, Chromium 확장 새 호스트 권한/리로드 여부 |
| iPhone / iPad / 사진 확장 | 0.8.13(44) → 0.9.0(45) | 최종 기기용 xcodebuild 성공, 앱·사진 appex 모두0.9.0(45) | 연결된 iPhone17Pro 기존 앱 종료·정상 교체 설치·재실행, 설치 버전0.9.0(45) 확인 | iPad 실기기 및 화면별 말풍선 위치·카메라·사진 확장 오프라인 사용 |
| Windows Chrome·Whale | 0.3.0 → 0.4.0 | 최종 패키징 build.sh 종료0, ZIP 안 manifest 및 background/content/currency.js가 최종 소스와 일치 | 현재 Mac 환경에서 Windows 실기기 설치·실행은 하지 않음 | 실제 Windows Chrome·Whale 렌더링·설치 |

## 기능별 실제 동기화 표

아래 `source-only`는 기능 소스와 빌드가 준비됐다는 뜻이다. 실제 동작과 렌더링까지 세 제품이 같음을 입증한 `synchronized` 판정은 하지 않는다.

| 기능 | 기준 | Mac 구현 | iOS 구현 | Windows 구현 | 근거·최종 판정 |
|---|---|---|---|---|---|
| 통화 식별·원화 계산 | 승인 시안 및 사용자 각국 통화 요청 | CurrencyAnnotation.swift / shared/fx.js | CurrencyParser.swift / CurrencyRates.swift | extension/currency.js | 코드·기호·일부 통화명, 숫자 로케일·배수, 각 스냅샷 자기 KRW/외화 환율, 법정통화 필터; source-only |
| 온라인 갱신·오프라인 캐시 | 마지막 유효값 보관, 국내 페이지 의존 제거 | ExchangeRateStore.swift / fx.js Store | CurrencyRates.swift | background.js FX 구간 | 고정 익명 API, 주·보조 출처별 날짜/캐시,15분 제한 및 재접속, 잘못된 숫자/날짜·과거 응답 방어; source-only |
| 텍스트 옆 작은 괄호 | 원래 번역 유지, 조언 같은 보조 표시 | ContentView / FormattedMailView / extension content.js | TextResultView / WebBrowserView ArticlePatch | content.js | 기존 번역·원문 전환 유지. Mac의 같은 블록으로 갈라진 $/숫자도 처리. source-only |
| 이미지 속 금액 아래 말풍선 | 첨부 승인 이미지 | TranslationPatchesView / browser content.js / formatted mail | ImageResultView / CameraScreen / WebBrowserView | content.js OCR overlay | OCR 글자 상자 우선, 금액만 있는 영역도 표시, 확대·스크롤·원문 전환 연동. 모든 실제 화면은 미확인; source-only |
| 제공사·기준일·저장값 안내 | 참고 환율의 근거 공개 | 앱/오버레이/브라우저 화면에 링크·날짜 | FXStatusLine | fx-status | 주 공급자 링크·시각, 보조 일별 날짜, 저장 환율 표시; source-only |
| 기존 번역·개인정보 경계 | 현재 로컬 번역/동의 흐름 유지 | 메일 외부 연결/CSP 유지 | 앱·확장 공유 소스, 환율만 새 저장 키 | 모델 Worker 네트워크 격리 유지 | 별도 읽기 담당자 1회 경계 확인, 발견된 문제 보완. 실제 개인정보 트래픽 계측은 하지 않음 |

Matchup/ledger gate는 iOS–Android 대응 쌍이 없는 이번 구성에서는 해당 검증을 실행하지 않았다. 별도의 화면 캡처를 만들지 않았으며 렌더링 검증 완료를 주장하지 않는다.

## 환율과 접속 방식

- 주 데이터: [Exchangerate.dev API](https://exchangerate.dev/docs/api-reference). 무료 익명 자료는15분 지연 참고 환율이며 초 단위 실시간 시세가 아니다. 보이는 화면에 `Rates by Exchangerate.dev` 링크를 포함한다. 받은 시각과 제공사 관측 시각을 구분한다.
- 보조 데이터: [Fawaz Ahmed Currency API](https://github.com/fawazahmed0/exchange-api). jsDelivr → Cloudflare Pages 대체 주소. 주 데이터가 성공해도 빠진 법정통화를 위해 일별 스냅샷을 따로 저장한다. 서로 다른 자료의 KRW와 외화 환율을 섞지 않는다.
- 현재 환경에서 api.exchangerate.dev와 jsDelivr 실제 HTTP200 및 KRW·JPY·PHP 포함을 확인했다. primary 응답143개 키, CDN 응답339개 키(가상자산·귀금속 포함 원본; 앱은 법정통화만)였다. Cloudflare Pages와 Frankfurter 조회는 HTTP403이었다. Frankfurter는 제품에 넣지 않았다. 특정 국가의 모든 통신망에서 접속을 보장하지는 않는다.
- [네이버 공개 API 목록](https://developers.naver.com/docs/common/openapiguide/apilist.md)에서 공식 환율 API를 확인하지 못했다. 네이버 페이지를 긁는 방식은 넣지 않았다.
- 환율 조회는 고정 URL의 익명 GET이다. 글·메일·이미지·방문 URL·금액을 환율 서비스에 보내지 않고 환산은 기기에서 한다. 연결 실패/무효 응답에도 유효 저장값을 비우지 않는다. 최초 유효 데이터가 없을 때는 금액을 만들지 않고 한번 받아야 한다는 안내를 표시한다.
- 기존 기기 내 번역과 지원 언어팩은 유지한다. Google/DeepL 같은 웹 번역까지 오프라인으로 바뀐 것은 아니다. 사진 확장은 앱 그룹이 없어 앱 본체와 별도 캐시를 쓰므로 확장 자체도 최초 한번 연결이 필요하다.

## 검증·오류와 처리

| 단계 | 확인된 문제 | 조치·결과 | 잔여 |
|---|---|---|---|
| 사전 경로 | wrapper --help는 지원 인자가 아니어서 exit2 | 현재 skill의 실행 규격과 --capabilities 사용, 실제 작업 응답 성공 | 없음 |
| 파일 탐색 | 존재하지 않는 README glob으로 zsh 오류 | rg 검색으로 기존 성공 빌드 명령 확인 | 없음 |
| 환율 조사 | Cloudflare Pages·Frankfurter403 | 동작하는 주 endpoint+jsDelivr 확인;403은 잡고 기존 캐시 유지, Frankfurter 미사용 | 국가별 실접속 미확인 |
| Windows 첫 구현 | 공식 headless15분 제한, task_success=false | 저장된 부분을 유지하고 같은 Gemini 경로로 이어서 구현 완료 | 없음 |
| 누락 기능 | 주 응답만 사용하면 일부 법정통화 미지원, 일부 ISO 일괄 제외, 웹 금액 위치 어림 | 주·보조 별도 스냅샷, ISO 사용 보완, iOS DOM Range·Mac 가격 glyph 및 inline 형제 노드 처리 | 복잡한 가격 배치/아래 한계는 실제 화면 미확인 |
| 읽기 경계 확인 | Windows 과거 환율 덮어쓰기·Number(true)·base 누락 허용 | 담당자가 관측일별 선택, 엄격 양수 유한 숫자·USD/result 필수 검증 추가 | 없음(코드/문법/최종 패키지 기준) |
| 읽기 경계 확인 | Mac 잘못된 날짜·시각 없는 응답의 캐시 덮어쓰기 | 실제 날짜 왕복, 관측 시각 필수, 미래 상한 보완. Windows도 같은 날짜 경계 보완 | 없음(코드·문법·빌드 기준) |
| iOS 통합 | NSNumber의 `is Bool` 브리징으로 정상1 환율이 제외될 수 있음 | CFBoolean typeID로 실제 불리언만 제외, 관측일/일별 날짜 검증 보강 | 없음(최종 빌드 기준) |
| iOS 자체 타입 확인 | 처음 iOS17 타깃으로 기존 iOS18 API 오류 | 프로젝트에 맞는 타깃으로 자체 타입 확인, 기기용 최종 빌드 성공 | 없음 |
| iPhone PID 조회 | NSURL에 CONTAINS, 존재하지 않는 field로 filter 오류2건 | JSON 출력에서 정확한 Barobogi 경로 PID만 읽어 정상 종료·설치·실행 | 없음 |
| 보고 시각 | 한 중간 보고를12:00으로 앞서 표기 | 즉시 실제11:59로 정정 | 없음 |
| 보호 파일 확인 | Sources/-는 초기 해시 목록에 없어 단순 비교가 false | 미기록을 변경으로 해석하지 않음; 파일은 존치, 수정시각2026-10-11 04:37:37. 나머지 지정6개 파일은 초기 해시와 같음 | 해당 파일 초기 내용 해시는 미기록 |

테스트 코드/테스트 러너/계측 도구는 새로 쓰거나 실행하지 않았다. 작업자는 자기 편집부의 문법·타입 확인과 일부 파서/저장소 표본 실행을 수행했다. 전체 빌드는 소스 보완 후 필요한 경우에만 반복했고, 플랫폼별 전체 빌드를 동시에 실행하지 않았다. 기존 Swift 경고가 남지만 최종 빌드 컴파일 오류는 없다. 이전 Windows0.1/0.2/0.3 ZIP의 SHA 보존도 패키징 스크립트가 확인했다.

## 담당·모델·사용량 근거

- TM이 범위를 나누고 Claude 협업·Gemini 협업·프로젝트 동기화·Ponytail·Exa 조사·자리비움 스킬을 적용했다. Jev 자문1회는 tm_review를 추천했고, TM은 Apple/공유JS 역할 적합성으로 Claude Sonnet, Windows 주 구현은 Gemini를 선택했다. 새 논리 업무로 다시 횟수를 늘리지 않았다.
- Claude 요청 모델과 실제 응답 모델: `claude-sonnet-5-5`, low. iOS/사진 확장, Mac/브라우저/메일, 작은 검증 보정을 맡았다. 결과 응답에 모델과 사용량이 들어왔다.
- Gemini 요청 모델: `gemini-4-argon-low`, low. Windows 구현·저장 경계 수정. 실제 모델명은 최종 JSON이 별도 제공하지 않아 요청 모델과 실제 모델을 동일하다고 추가 단정하지 않는다. 실행기 `task_success:true`와 저장 결과를 확인했다. 첫 시간 제한 실행은 성공으로 세지 않았다.
- 계정별 남은 사용량 시작→종료 수치가 실행 경로에 제공되지 않아 감소량·작업별 차감량은 계산하지 않았다. 캐시 토큰/출력 토큰은 작업 응답 수치이며 구독의 남은 사용량이나 청구액으로 변환하지 않았다. 별도 Codex 읽기 담당자1명이 세 제품의 새 네트워크·캐시·권한 경계만 확인했다.

사용량 응답 원본에서 필요한 수치만 [사용량 근거 JSON](evidence/2026-10-17-usage.json)에 보관했다. Jev 남은 자문 횟수는 이 작업 시작691 → 종료690(이번 자문1회)으로 확인했다. 이는 Claude/Gemini 구독 잔여량이 아니다.

## 산출물

- [Windows Chrome0.4.0](/Users/armsone/git/Barobogi-Win/output/Barobogi-Windows-Chrome-0.4.0.zip): 23,933,296 bytes, SHA256 `beee634024a29e043133093e5f74ffc67391a81413100916613f5f7f707f772f`.
- [Windows Whale0.4.0](/Users/armsone/git/Barobogi-Win/output/Barobogi-Windows-Whale-0.4.0.zip): 23,933,283 bytes, SHA256 `7d95f061af6edf69acca59f74ca901f29a47db6ad513d20069223370d13820d2`.
- 설치 Mac: `/Applications/Barobogi.app`. 이전 앱 번들만 작업 임시 폴더의 `install/Barobogi-before-0.8.0.app`에 보관해 원복 여지를 남겼다. 사용자 데이터 폴더는 교체 대상으로 삼지 않았다.
- [Mac 최종 빌드 로그](evidence/2026-10-17-mac-build.log), [iOS 최종 빌드 로그](evidence/2026-10-17-ios-build.log), [Windows 최종 패키징 로그](evidence/2026-10-17-windows-build.log).
- 구현 상세: `/Users/armsone/git/Barobogi-MacOS/FX-IMPLEMENTATION.md`, `/Users/armsone/git/Barobogi-iOS/FX-IMPLEMENTATION.md`, `/Users/armsone/git/Barobogi-Win/FX-IMPLEMENTATION.md`.

## 남은 항목과 다음 확인

요청된 소스 구현·빌드·가능 기기 설치는 마쳤다. 아래는 실제 기능/화면 판단에 남아 있는 확인으로, 완료했다고 주장하지 않는다.

1. 실제 Windows Chrome·Whale 설치·렌더링, Mac 각 브라우저의 확장 리로드/권한 확인, iPad 실기기 사용은 미확인이다. 다음 확인은 각 브라우저에 해당 패키지/번들0.4.0/0.8.0을 로드해 실제 콘텐츠를 여는 것이다.
2. 모든 화면의 말풍선 위치와 온라인→오프라인→재연결의 실제 동작은 계측하지 않았다. iOS 실시간 카메라는 DataScanner 항목 상자만 있어 위치 어림이 남는다. 글자 상자 없는 Mac OCR 문단도 일부 어림, 위첨자 센트 등 복잡한 가격 마크업은 제한이 있다.
3. 기호만으로 통화 국가를 확정할 수 없는 ¥/peso 등은 건너뛰며, 달러 기본 해석과 일부 낱말형 코드 오탐 방지는 각 구현 문서에 적었다. 임의 나라로 모두 환산된다고 보장하지 않는다.
4. 사진 확장은 본체와 별도 캐시다. 사진 앱 확장 안에서도 최초 한번 환율을 받아야 오프라인 환산이 된다.

커밋·푸시·TestFlight·홈페이지·공개 릴리즈는 수행하지 않았다. Mac 현재 HEAD는 `644db9caf36591edcdbfa007f684724f10435ff7`이고 이번 변경은 dirty worktree라 이 해시가 기능 변경을 대표하지 않는다. iOS와 Windows는 Git 저장소가 아니므로 커밋 해시가 없다. 검증된 동기화 HEAD를 기록하지 않았다.

`/Users/armsone/git/Barobogi-MacOS=644db9caf36591edcdbfa007f684724f10435ff7 (dirty)`

`/Users/armsone/git/Barobogi-iOS=non-Git`

`/Users/armsone/git/Barobogi-Win=non-Git`
