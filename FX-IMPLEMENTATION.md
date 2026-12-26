# 원화 환산(KRW) 주석 구현 보고 — Barobogi Mac 0.8.0

범위: `/Users/armsone/git/Barobogi-MacOS` 한 곳(Mac 네이티브 + Safari/Chrome/Whale 확장). 기존 번역 엔진·동의·원문/번역 전환·스크롤/확대/취소 흐름은 그대로 두고, 환산은 번역과 별도 경로로 얹었다. 빌드·설치·테스트·커밋은 하지 않았다.

## 바뀐 파일

신규
- `BrowserExtension/shared/fx.js` — 공용 파서 + 환율 저장소(배경 전용 부분 포함). 확장 배경/내용 스크립트/팝업, Mac 메일 서식 보기(WKWebView 사용자 스크립트)가 같은 파일을 쓴다.
- `Sources/CurrencyAnnotation.swift` — Swift 파서(Foundation/CoreGraphics만; Safari .appex도 컴파일), 금액 칸 계산·말풍선 배치.
- `Sources/ExchangeRateStore.swift` — 메인 앱 환율 저장소(`@Observable`), SwiftUI 도우미, 하단 출처 줄.

수정
- 확장: `background.js`(환율 저장소·`fxRates`/`fxStatus` 메시지·OCR `fx` 통과·갱신 트리거), `content.js`(텍스트 인라인 주석, 이미지 말풍선), `popup.html/css/js`(하단 출처 줄), `chromium/manifest.json`(고정 호스트 3개), `safari/manifest.json`(스크립트 순서 `fx.js`→`background.js`).
- 네이티브: `BrowserEngineCore.swift`(OCR 응답에 `fx` 후보 추가), `Models.swift`·`CaptureService.swift`(OCRLine에 글자 상자), `TranslationPatchesView.swift`·`OverlayPanelController.swift`·`OverlayView.swift`(화면 번역 말풍선·출처 링크), `AppViewModel.swift`, `ContentView.swift`(메일 텍스트 주석·메일 이미지 말풍선·하단 줄), `FormattedMailView.swift`·`HTMLSanitizer.swift`(서식 메일), `AppModel.swift`, `AppDelegate.swift`.
- 빌드/버전: `build.sh`(fx.js 확장·앱 번들 스테이징, appex 소스 목록에 `CurrencyAnnotation.swift`), `Info.plist`·`SafariExtension/Info.plist` 0.7.97 → **0.8.0**, 빌드 스탬프 `202610171137`(매니페스트는 `__SMT_VERSION__` 치환).
- 건드리지 않음: README.md, MailToolbarButton.swift, WindowGeometry.swift, PRODUCT-SPEC-iPhone*.md, `Sources/-`, TRANSLATION-REVIEW-2026-10-10.md, output/.

## 동작

환율
- 기본 `https://api.exchangerate.dev/v1/latest?base=USD`(`result=="success"`, `base=="USD"`, 유한한 양수 환율, KRW 필수, 코드 5개 이상). 제공사 관측 시각(`data_updated_at`→`effective_at`→`timestamp`)과 우리가 받은 시각(`fetchedAt`)을 따로 저장. "실시간"이라고 표기하지 않고 "약 15분 지연 · 참고용"으로 표시.
- 대체 1: jsDelivr fawazahmed0 `usd.min.json`, 대체 2: `latest.currency-api.pages.dev`(날짜 `YYYY-MM-DD`, 소문자 코드 → 대문자 정규화, 제공사·날짜 표시). 가상자산·귀금속은 ISO 4217 법정 통화 목록으로 걸러 제외.
- 교차 환산 `금액 × KRW ÷ 통화`(USD=1). 내장/고정 환율 없음.
- 검증된 값만 저장(확장: `storage.local`, 앱: `UserDefaults`). 실패/불량 응답은 저장분을 지우거나 덮어쓰지 않음. 일별 대체 데이터가 이미 가진 기본 제공사 환율보다 오래되었으면 덮어쓰지 않음.
- 갱신: 실행·앞으로 올 때(앱 활성화, 탭 활성화/보임)·연결 복귀·번역 시작 때. 마지막 시도 후 15분 안이면 건너뜀(캐시 없으면 60초). 연결 복귀(`online`/`NWPathMonitor`)는 최근 실패와 무관하게 즉시 재시도. 동시 요청은 하나로 합침. 엔드포인트별 6초 제한, 기본 2회·대체 각 1회 시도. 번역은 기다리지 않고 저장 환율을 즉시 쓴 뒤 도착하면 주석을 갈아 끼움(확장: 배경이 `fxUpdate`를 탭에 보냄, 앱: `exchangeRatesDidUpdate`).
- 요청은 익명 GET만(쿠키·자격증명·Referrer 없음). 페이지 글자·이미지·URL·식별자는 보내지 않음. 환율을 받은 적이 없으면 금액을 만들지 않고 "환율을 한 번 받아야 원화 환산을 사용할 수 있습니다"만 표시.
- 표시: 하단 작은 줄 "저장 환율 · 기준 …(제공사 기준 시각) · 약 15분 지연 · 참고용", 툴팁에 제공사·기준·받은 시각(제공사 시각과 다름)·저장 여부. 기본 제공사 데이터일 때만 `Rates by Exchangerate.dev` 링크(`https://exchangerate.dev`, `ATTRIBUTION_URL`/`attributionURL` 한 곳에서 변경). 위치: 확장 팝업 하단, 메인 창 하단 줄(`ExchangeRateStatusLine`), 화면 번역 창은 마우스를 받는 머리글 상태 줄 오른쪽(패널 아래쪽은 클릭 통과라 링크를 둘 수 없음; 자리가 120pt 이상 남을 때만 표시).

파서(JS `fx.js` = Swift `CurrencyParser`, 같은 규칙)
- 통화: ISO 코드는 금액 앞/뒤 어디든(명시 코드가 기호보다 우선, `USD $100`·`$100 CAD`). 기호(€ £ ¥ ₱ ₹ ฿ ₫ ₽ ₺ ₪ US$ CA$ A$ NZ$ HK$ NT$ S$ R$ MX$ Rp RM zł Kč …), 이름(영/한/일/중: 엔·円·ドル·달러·필리핀 페소·euro·pounds sterling·baht·yuan …).
- 숫자: `1,234.56`, `1.234,56`, `1 234,56`(NBSP·좁은 NBSP·얇은 공백), `1'234`, 인도식 묶음, 전각 숫자, `万/億/千/萬/亿/兆`, `만/억/천/조`(`2万5千円`, `5만 엔`), 영어 million/bn/k(통화 기호/코드가 앞에 있을 때만). `1,000 JPY`=1000, `1.234,56 EUR`=1234.56. 천 단위/소수가 정말 모호한 `1.000 USD`(영어권)는 건너뜀.
- 건너뜀: 날짜·버전(`2026-10-17`, `1.2.3`), 통화 단서 없는 숫자, KRW(₩/원/KRW), 이미 "(약 …원)"이 뒤따르는 금액, `$10-20`처럼 범위의 앞쪽, 영어 낱말과 겹치는 코드(`ALL TOP TRY MAD PEN …`)는 금액 뒤에서만 인식. 같은 금액을 두 번 붙이지 않음(멱등).
- 모호 표기: `$`는 영/한/일/중(본토)/독/프/이/네덜란드어 문맥 또는 국가 단서 없을 때만 USD(문서화된 가정), `.ca/.au/.nz/.hk/.sg/.tw/.mx…`·`en-AU` 등 지역 단서가 있으면 그 통화, 필리핀 문서의 `$`는 건너뜀. `¥`는 일본어(문서/글자/가나/`.jp`)면 JPY, 중국어 간체/`.cn`이면 CNY, 단서 없으면 건너뜀. `元/위안`은 문맥으로 CNY/TWD/HKD. 맨 `peso/페소/ペソ`는 `.ph/.mx/…` 국가 단서가 있을 때만(PHP는 `₱`·`PHP`·`필리핀 페소`일 때 확정), `rupee`·`franc`도 국가 단서 필요. 단서 없으면 건너뜀(잘못된 나라로 환산 안 함).
- 표기: `약 N원`(≥100은 정수, 1~100은 소수 1자리, 1 미만은 2자리, 0.01 미만은 표시 안 함).

표면별
- 확장 텍스트: 번역된(또는 번역하지 않은) 텍스트 노드의 금액 바로 뒤에 `<smt-fx>(약 N원)</smt-fx>`(0.82em, 회색 `#8e8e93`, 선택 불가, `notranslate`). 노드를 쪼개므로 수집·원문 복원·글꼴 변경·다듬기 직전에 걷고 끝나면 다시 붙임(MutationObserver 기록은 버려 무한 반복 없음). 글자 없는 가격 노드(`$1,200`)도 직접 훑어 포함. 원문 보기에서는 주석이 없음.
- 확장 이미지: 네이티브가 번역 대상이 아닌 줄(숫자만 있는 가격 등)의 위치·원문·글자 상자를 `images[].fx`로 보내고(번역문/가림 조각 없음), 번역된 줄은 기존 `o/g/gl`을 씀. 내용 스크립트가 같은 파서로 금액별 칸을 구해(글자 상자가 원문과 글자 수·종류까지 맞으면 그 구간, 아니면 줄 상자 글자 수 비율) 금액 바로 아래 작은 반투명 흰색 둥근 말풍선을 덮개 상자 안에 둠. 경계에서는 안쪽으로 밀고 위쪽→하단 가장자리 순으로 금액을 가리지 않는 자리를 고르며, 같은 줄의 여러 금액은 각자 아래에 겹치지 않게 둠. 덮개와 함께 이동/확대/스크롤 재배치되고 원문 전환·이동 시 제거됨.
- Mac 화면 번역: OCR 줄에 글자 상자를 보관하고 번역 여부와 무관하게 모든 줄에서 금액을 찾아 `TranslationPatchesView` 안에 말풍선을 놓음(패치와 같은 뷰라 원문 보기·영역 이동·새 캡처 때 함께 사라짐; 새 패치가 와도 말풍선이 위로 올라옴). 새 환율 도착 시 다시 계산.
- Mac 메일: 일반 본문은 `TranslatedTextView`가 번역문에 작은 회색 주석을 붙임. 서식 본문(`FormattedMailWebView`)은 외부 연결 차단 규칙·CSP·`allowsContentJavaScript=false`를 그대로 두고, 번들 `fx.js` 파서를 격리된 앱 world 스크립트에 앞붙이고 환율 표만 `apply` 페이로드로 주입(웹 보기는 아무것도 가져오지 않음). 글자 없는 가격 칸(`$`와 숫자가 별도 요소여도 같은 블록이면 합쳐서)도 처리, 이미지 OCR 영역의 말풍선(`mt-fxb`)도 지원. 메일 이미지(SwiftUI `ImageBlockView`)도 말풍선.

## 완료 보완(수락 마무리)

- 전체 법정 통화 보조 스냅샷: 주 응답(exchangerate.dev)이 성공해도 jsDelivr(→Cloudflare) 일별 스냅샷을 함께 받아(15분 게이트 그대로, 노드별 요청 없음) 주 응답에 없는 통화(IRR·CUP·SYP·KPW·XCG·ZWG 등)에만 쓴다. 그 통화는 보조 스냅샷 자신의 KRW와 환율로 환산(주 KRW 혼용 없음). 출처별·날짜별로 따로 저장(`FXRates.cache.v1`/`FXRates.daily.v1`, 확장 `smt_fx_cache_v1`/`smt_fx_daily_v1`), 실패·불량·더 오래된 응답은 마지막 유효값을 덮어쓰지 않음. 보조 통화를 실제로 쓰면 상태 줄이 "혼합 출처 · 주 기준 … · 일부 통화 일별 YYYY-MM-DD"로 표시. `XCG`를 법정 통화 목록에 추가. 구버전이 주 슬롯에 저장한 일별 응답은 읽을 때 일별 슬롯으로 옮겨 읽음.
- 명시 ISO 코드: `ALL TOP PEN MAD COP CUP SOS BAM AMD` 등 금액 앞/뒤 어디서든 사용(전면 제외 폐지). 비금액 문맥만 건너뜀: `PHP 5~8(.x)`(프로그래밍 버전), `TOP/ALL/TRY … 3·5·10·20·25·50·100 + 낱말`, 코드 뒤에 대문자 시작 낱말이 오는 낱말형 코드(`5 AMD Ryzen`). 날짜·일반 숫자·가상자산·귀금속·KRW 불변, `$/¥/peso` 문맥 규칙 불변. JS와 Swift 동일 규칙.
- 이미지 가격 칸: 글자 상자는 순서대로 맞는 것만 쓰고 빠진 글자는 이웃 상자 사이를 보간(`CurrencyBubbleLayout.alignedGlyphBoxes`, 맞은 글자 60% 미만이면 줄 단위로 대체). 글자 상자도 없으면 줄바꿈이 있는 문단은 금액이 든 줄만 잘라 계산(문단 전체 비례 추정 제거). 번역 조각이 없는 통화만 있는 OCR 줄도 같은 경로(`images[].fx`, 서식 메일 `r[9]`, 화면 번역/메일 SwiftUI)를 탐. 번역문·가격은 그대로.
- 출처 링크 `Rates by Exchangerate.dev`(https://exchangerate.dev): 웹 페이지는 주석/말풍선이 있는 동안 우하단 고정 10px 클릭 링크(`smt-fx-credit`, 원문 보기·주석 없음이면 제거); 메인 창(서식 메일 포함)은 하단 줄에서 상태 문구가 먼저 줄고 링크는 항상 남음(10px); 화면 번역 창 머리글은 120pt 조건을 없애 좁아도 숨기지 않음(상태 문구가 줄어듦). 툴팁에만 두지 않음. 주 제공사 데이터가 있을 때(혼합 포함)만 표시.
- 갈라진 가격 `<span>$</span><span>99</span>`: 숫자만 있는 짧은 텍스트 노드를 후보로 삼아 같은 블록(인라인 조상 통과, 안쪽 블록 제외, ≤40 노드·≤400자)의 텍스트 노드를 이어 읽고, 둘 이상의 노드에 걸친 금액만 마지막 노드 뒤에 Range 기하(보이는 띠)를 확인한 뒤 `smt-fx`를 붙임. 단일 노드 금액은 기존 경로가 처리(중복 없음). DOM 원본은 기존 `fxMarks`로 복원/취소/이동 때 되돌림. innerHTML 스캔 없음.

## 가정·한계
- 출처 링크 주소 `https://exchangerate.dev`는 TM이 확인한 값 그대로(상수 한 곳).
- 번역으로 가격이 이미지의 다른 위치로 옮겨지면 말풍선은 원본 OCR 금액 칸 아래에 놓인다. 번역문이 가격을 빼먹으면 이미지 속 원래 가격은 그대로 보이지 않을 수 있음(기존 마스킹 정책 유지).
- 글자 상자도 줄바꿈도 없는 단일 문단은 줄 상자 글자 수 비율 추정이다. 세로쓰기 줄은 비율로 나눔.
- 서식 메일 웹 보기는 모든 내비게이션을 막으므로 그 안에는 클릭 링크를 둘 수 없다: 같은 창 하단 줄(항상 보임)의 링크가 그 화면의 출처 표기다.
- 갈라진 가격은 한 블록 안의 이웃 인라인 노드만 합친다(블록 사이 이어 붙이기 없음). `$19<sup>99</sup>`처럼 센트가 위첨자인 경우, 같은 노드를 이미 일반 경로가 쪼갠 경우는 건너뜀. 낱말형 코드 휴리스틱(`TOP 10 products` 건너뜀)은 예외적으로 실제 금액을 놓칠 수 있음.
- Chromium 매니페스트에 필수 `host_permissions` 3개가 있어 업데이트 시 권한 확인이 한 번 뜰 수 있다. Cloudflare 대체 주소는 이 환경에서 403이었고 실패는 조용히 다음/저장분으로 넘어간다.
- 앱 UI 문구의 영어 출처 문자열만 영어(제공사 요구 문구).
- Swift 파서·저장소는 빌드(컴파일)만 확인했고 실행 검증은 하지 않았다(JS 파서는 노드로 샘플 확인: ALL/PEN/MAD/COP/SOS/BAM/CUP/AMD/XCG 인식, `PHP 8.2`·`TOP 100 products`·`5 AMD Ryzen`·날짜 제외).

## 내가 한 확인
- `node --check`: `fx.js background.js content.js popup.js` 통과, 서식 메일 사용자 스크립트 템플릿 추출 후 통과. 노드 샘플로 파서 확인.
- 보호 대상 파일(README, MailToolbarButton, WindowGeometry 등)은 수정하지 않음.

## 빌드 결과
- `./build.sh` 1회 실행(기존 서명 설정 그대로), **종료 코드 0**, 컴파일 오류 0건(기존 경고만). 출력 로그: `FX-BUILD.log`.
- 산출물 `build/Barobogi.app` — 버전 0.8.0 / 빌드 202610171137. `Contents/Resources/fx.js`와 `BrowserExtension/Chromium/fx.js` 포함, 소스 `fx.js`와 동일. 설치·실행은 하지 않음.

## 캐시 검증 보강 (0.8.0, 프라이버시/캐시 리뷰 반영)
- Fawaz 일별 응답: 실제 달력 날짜 파싱 + 문자열 왕복 일치 필수, fetchedAt+24시간 초과 미래 날짜 거부(Swift/JS 동일). `9999-99-99` 같은 값은 기존 유효 캐시를 덮어쓰지 못한다.
- 주 응답(exchangerate.dev): `data_updated_at`/`effective_at`/`timestamp` 중 유효한 제공사 관측 시각이 필수이며, 수신 시각을 시장 시각으로 쓰지 않는다. 24시간 초과 미래 시각도 거부. 따라서 시각 없는 후보가 날짜 있는 스냅샷을 덮어쓸 수 없다.
- 거부 시 마지막 유효 주/보조 저장값을 그대로 유지. 숫자 타입 검사, KRW 교차 환율, 출처 분리는 변경 없음.
- 검증: `node --check fx.js`, `swiftc -parse ExchangeRateStore.swift`만 수행(전체 빌드/테스트 없음, 빌드 스탬프 유지).
