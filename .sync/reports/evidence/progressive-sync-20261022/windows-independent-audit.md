# Windows 독립 소스 감사

확인: 2026-10-22 17:29 KST, Codex 독립 검토자. 제품 파일 수정·빌드·테스트·브라우저 실행·Git·외부 호출 없이 읽기 전용 비교를 수행했다. ponytail-review를 적용했다. 외부 조사 비적용(결정론적 로컬 소스/패키지 비교).

판정: 기존 제품 기능이나 공개 함수/요청 경로를 지운 증거는 발견하지 않았다. 그러나 새 점진 표시에서 P2 회귀 2건을 찾았으므로 현재 후보를 무조건 완료로 판정할 수 없다. 실제 브라우저 재현과 수정은 TM/구현 담당 범위다.

## 수정 필요

### 1. [P2] OCR 영역을 그리는 중인데 완료 처리하고 최종 보완을 건너뜀

- 위치: `/Users/armsone/git/Barobogi-Win/extension/content.js:1839`, `:1840`, `:1851`. 종료/시간 확정은 `:1943`~`:1946`.
- 소스상 확정: 부분 응답의 `rendered.add(k)` 뒤 `renderImage(...)` Promise를 기다리지 않는다. 최종 응답은 Set에 있다는 이유로 그 영역을 건너뛴다. `drawImage`는 실제로 maskImage.decode(`:1286`)와 최초 번들 폰트 로딩(`:1458`)에서 await한다. 기존 최종 경로는 영역마다 `await renderImage`했다.
- 구체 상황: 마지막 OCR 영역의 부분 메시지를 받은 직후 이미지 decode/폰트가 아직 로딩 중인데 엔진의 최종 배열이 도착하면 그 영역을 skip하고 imagePass/runPass가 끝나 완료 상태와 경과 시간이 확정된다. 즉 새 UI가 완료라고 표시할 때 그림이 아직 비어 있거나 가림 단계일 수 있다. Promise가 나중에 실패하면 catch는 Set 삭제만 해서 이미 지난 최종 루프의 보완을 되살리지 못한다.
- 최소 조치: 영역별 pending 렌더 Promise를 보관하고 최종 응답 처리/완료 판정 전에 기다린다. 성공한 영역만 완료 Set에 두고 실패한 영역은 기존 최종 응답으로 보완한다. 현재 pageGen/scrollGen/후보 검사는 유지한다.
- 검증 경계: 비동기 순서 결함은 직접 읽은 소스에서 확정. 실제 Windows에서 지연 길이나 화면 재현은 미확인. 임의의 Windows 성공을 주장하지 않는다.

### 2. [P2] 중간 번역을 중단하고 재시도하면 첫 완료 문장을 버림

- 위치: `/Users/armsone/git/Barobogi-Win/extension/content.js:591`~`:595` 및 `:717`~`:721`.
- 소스상 확정: `record.complete === false`인 기존 노드를 다시 수집할 때 collectUnits는 nodeValue를 record.original로 되돌리지만 새 변경감지 기준 `record.renderedValue`는 갱신하지 않는다. 다음 정상 부분 응답의 applyUnit은 자기 복원 값과 이전 renderedValue가 다르다는 이유로 페이지 외부 수정으로 오인하여 기록을 삭제하고 false를 돌려준다.
- 구체 상황: 2문장 이상 글에서 첫 문장 번역 표시 → 원문 버튼으로 중단 → 다시 번역. 다시 첫 문장이 완료되어도 그 결과가 버려져, 느린 두 번째 문장을 계산하는 동안 첫 문장도 원문으로 남는다. 두 번째 부분 결과나 최종 응답은 적용되므로 영구 전체 누락이라고 판정하지 않는다.
- 최소 조치: collectUnits가 자기 기록을 원문으로 복원한 때 renderedValue를 같은 값으로 맞추거나, 불완전 기록을 정리한 뒤 새 unit으로 취급한다. 페이지가 실제로 바꾼 텍스트를 보호하는 applyUnit 가드는 유지한다.
- 검증 경계: 실행 순서와 값 불일치는 소스에서 확인. 실제 브라우저 조작/측정은 미확인.

## 기준본과 복구 경계

- 비교 기준은 `/tmp/barobogi-sync-20261022/windows-recovered-original`이다. 현재 파일과 직접 diff를 읽었다. 이 기준은 원본 Git HEAD가 아니라 공개 0.3.0 ZIP + 사고 전 읽기 + 역사적 완료 FX 패치로 재구축된 0.4.0이다.
- 사고 전 전체 읽기가 별도 파일로 남은 build.sh, manifest, popup HTML/JS/CSS, background, translate, page, model-worker 9개를 재구축 기준본과 직접 바이트 비교하여 모두 일치했다. partial read의 5,421줄 전체 비교는 TM의 기존 증거이며 이 감사가 원본 DB를 다시 읽어 재실행한 것은 아니다.
- 공개 0.3.0 ZIP의 extension 파일과 기준본 비교에서 차이는 help.html/background.js/manifest.json/content.js뿐이다(환율 기능/버전/도움말 변화). 다른 런타임 원본은 공개 ZIP과 동일했다.
- 사고 전 경로 manifest 65개 중 현재 누락은 0개다. 다만 경로 존재는 정확한 원문 복구와 다르다.
- 원래 fetch helper 두 개의 정확한 본문/npm 재번들링 recipe는 미복구다. 현재는 고정 공개 ZIP 및 파일별 해시로 25자원을 복구하는 동등 대체 helper이며, 정확 원문 복원이라고 표현하면 안 된다.
- 복원 기준 제품 60파일 중 48파일은 현재 바이트 동일, 변경 12파일은 README/help/manifest/popup 3파일/background/content/local-model/page/translate/build다. 별도 reconstruction-events.json은 제품으로 세지 않았다.

## 기존 기능별 보존 커버리지

| 기능 | 읽거나 비교한 경로 | 판정/한계 |
|---|---|---|
| 팝업 열면 번역·번역 버튼 전역 자동·거절시 현재 탭·원문 전체 중단 | popup runTranslate/cancelAuto/continueAfterReady, background handlePopup/globalStop/control epoch, content setView/configure/toggleOriginal | 기존 요청과 버튼/핸들러 삭제 없음. 부분 재시도 회귀는 2번 |
| 번역 준비·권한·취소·이어받기(검증 파일 재사용)·실패 재시도 | popup prepare/cancelPrepare, background prepareModel/cancelPrepare, local-model 다운로드 상태/lock/session, download-worker | 기존 함수/호출 보존. 다운로드 Worker는 기준과 바이트 동일. 실제 640MB 다운로드 미실행 |
| 언어/원문 언어/글꼴/페이지 글자 옵션/OCR 수동 프로필/설정 이전 | popup HTML/JS 전체 diff, background loadSettings/migration/routes, manifest | 모든 기존 옵션 및 ID/이벤트 보존. 새 모델 관리 진입은 기존 준비 패널 사용 |
| 로컬 M2M100·WASM·캐시·정지 감시·Worker 재시작 | local-model 전체 변경과 caller, model-worker, model-spec, engine.html | 모델/리비전/캐시 키·최종 결과 캐시 유지. 중간 결과 캐시하지 않음. splitChunks는 문장별 표시 단위로 바뀜 |
| 글자 번역·긴 문장·중복 제거·배치·최종 보완 | content translateTextPass/nextBatch/applyUnit/collectUnits, translateBatch, translateText | 기존 MAX_TEXT 5000/MAX_CHUNK 300 및 batch 제한 유지. 새로 입력 전체를 slice해 버리는 변화 없음. runChunk의 256토큰 상한은 기존 한계, 새 회귀 아님. 실제 모델 번역의 의미상 완전성은 미확인 |
| 이미지 수집·캡처·가로/세로 다국어 OCR·세로 정밀 인식·보존 병합·폰트/마스크/가격 말풍선 | content imagePass/drawImage/관련 unchanged 코드, background capture/sanitizeImages, engine page handleOcrRequest, engine/ocr.js | OCR 인식 코드 바이트 동일. 최종/부분 모두 동일 sanitizer. 영역별 완료 후 표시 구조. 렌더 대기 회귀는 1번 |
| 환율 주석·법정화폐·혼동 기호·보조 일별 자료·오프라인 캐시·출처 | currency.js, background FX entire unchanged baseline sections, content inline FX/renderFx/status | currency.js 바이트 동일. 기존 provider/각 snapshot rate pair/cache/source 링크 유지. 출처 상태 표시만 확장 |
| 페이지 이동·스크롤·원문·취소·기기 내 내용 보호 | control epoch, engine pending, sender documentId, content streamRequest/stillCurrent/renderCurrent, applyUnit | 새 부분 콜백은 현재 pending/epoch/document/pageGen/view를 확인. callback finally 정리. 원문 버튼은 pageGen 올린 뒤 복원. 외부 페이지 글자 수정 보호 추가. 2번은 자기 복원 값의 기준 불일치 |
| 개인 내용 메모리 처리·허용된 모델/환율 네트워크·CSP | manifest/model-worker/download-worker/background FX/partial messages | 필수/선택 권한 및 CSP 변화 없음. 부분 내용은 확장 내부 포트/탭 메시지로만 전달. 새 외부 제공사/리모트 실행 코드 추가 없음 |
| AI 다듬기 | content.translation.refinement, popup 상태 | 기존 Windows에 refiner가 없음. unavailable/elapsedMs null이며 성공을 꾸미지 않음. Google/DeepL 경로도 기존에 없었음 |
| 도움말·설치·업데이트·브라우저별 ZIP | README/help/build scripts/ZIP 내부 파일 | 기존 도움말 기능 삭제 없음. 버전 0.4.1 일치. 설치/실행은 이 감사 범위 아님 |

## 공개 함수·요청 경로 보존

정의된 함수명과 switch case를 기준본과 현재 전체 직접 작성 JS에서 비교했다. 삭제 함수명/삭제 route는 0개다. 이름 비교만으로 동작 동등성을 보증하지 않으며 위 diff/caller 검토를 함께 적용했다.

- background content routes: fxRates, translate, capture, ocr, cancel.
- background popup routes: popupState, pageProgress, engineStatus, setTarget, setSource, setPageText, setOcrLang, prepareModel, cancelPrepare, setFontStyle, translateNow, toggleOriginal.
- content routes: configure, fxRatesUpdated, state, toggleOriginal + 신규 translationPartial.
- engine/page: translate, ocr 및 기존 queue/control/status/session/prepareModel/cancelPrepare/연결 재시도 보존.
- `BarobogiLocalModel`: MODEL/MODEL_TOTAL/snapshot/onChange/checkCache/deleteCache/beginPermissionRequest/isDownloadBusy/startDownload/cancelDownload/loadModel/terminateModel/translateText/splitChunks/clearResultCache/useSessionStore 보존.
- `BarobogiTranslate`: TARGET_LANGS/SOURCE_LANGS/LOCAL_LANGS/MISSING_TEXT/warningFor/hasTranslatorApi/prepareNative/adoptNativeIfAvailable/nativeSnapshot/translateBatch 보존.
- `BarobogiOcr`: OCR_PROFILES/AUTO_TESS/VERTICAL_TESS/prepare/ensure/snapshot/recognizeRegion/abort/scriptHint/langsLabel 보존, 바이트 동일.
- `BarobogiLangDetect`: detectSourceLanguage/normalizeHint 보존, 바이트 동일.
- `BarobogiCurrency`: NON_FIAT/KNOWN_FIAT/isValidFiatCode/sanitizeRatesMap/findForeignAmounts/convertToKrw/convertToKrwWithSource/formatKrw/formatKrwInline/locateAmountBoxesInOcrItem/formatRateDate 보존, 바이트 동일.
- `BarobogiModelStatus.describe`, `BarobogiSha256` 및 고정 모델 명세 global 유지, 바이트 동일.

## 자원·패키지·도구 안전성

- fonts 8, icons 4, OCR 11, vendor 14: 총 37자원 전부 기준본과 바이트 동일. 코드/라이선스/언어 자료를 별도로 포함해 확인했다.
- 두 현재 ZIP 안 모든 extension 파일을 현재 디스크 소스와 비교해 불일치 0개(manifest는 브라우저별 정책 차이로 별도 확인). Chrome manifest 0.4.1/min116, Whale 0.4.1/min키 없음. 현재 코드가 수정되면 이 패키지는 다시 생성해야 한다.
- Chrome ZIP SHA256 `64f8c558657e1706e3a48c651d3753bfcaa6fbb446aca2e071a899a6e803dbb5`, Whale `9c56446fdb72994a33c29614d8a755da8fc952c822366cc740a58344761a697a`을 직접 계산했다.
- build.sh는 checked 독립 mktemp 할당 → 존재 확인 → canonicalize 실패 확인 → 위험 경로 배제 → trap 등록 순서다. 따라서 이 사고의 mktemp 실패→빈 cd→cwd 삭제 경로는 소스상 제거됐다. 임의 명령 치환/신뢰할 수 없는 mktemp 바이너리 상황까지 보증하는 주장은 하지 않는다.
- 복구 helper 두 개는 ZIP 전체 SHA256 및 항목별 SHA256 확인, 기존 불일치 파일 보존, 고정 멤버 단건 추출·noclobber 쓰기를 갖춘다. 기존 `.sync/helper-recovery-evidence.json`의 실제 빈폴더 실행 exit0 2건/25해시 일치/불일치 guard exit1/정리 완료 근거를 읽었으며, 독립 감사가 다시 실행한 것은 아니다.
- 빌드 마지막 release-metadata helper 호출/Chrome·Whale 패키지 생성·CRLF README·구버전 ZIP 보존은 기존 그대로다. 배포/publish 명령은 실행하지 않았다. `output/release.json`은 배포 성공 증거가 아니다.

## 미확인과 다음 단계

1. 위 2개 P2의 담당자 최소 수정 및 변경 범위 빌드.
2. 실제 WASM 번역에서 firstApplied < lastCompleted(마지막 문장) 및 원문 중단→재시도/이동·취소 보호 확인. 이 감사는 실기기/브라우저 실행 권한을 맡지 않았다.
3. 실제 OCR 인식/렌더 종료 대기/최종 보완 확인. 새 firstAppliedMs/completed는 현재 텍스트 applyResult에서만 갱신되므로 OCR만 있는 요청의 숫자는 이미지 표시 증거로 쓸 수 없다. 화면/렌더 완료 관찰 또는 같은 개인정보 없는 숫자 계측이 별도 필요하다.
4. 원본 helper 정확 문구/npm recipe는 미복구라는 한계를 유지한다. 현재 25자원 동등 복구 기능과 혼동하지 않는다.

독립 소스 감사 자체 남은 필수 작업: 없음. 제품 전체 남은 필수 작업: 위 수정 및 TM 실행 검증.

## 17:33 KST 추가 독립 검토 — build 경로 canonicalization 1줄 수리

- TM 요청 범위에 따라 전체 재감사/빌드/테스트를 반복하지 않고, 저장된 직전 build.sh와 현재 파일의 diff 및 기존 격리 실행 증거만 읽었다. 차이는 ROOT_DIR 계산의 `pwd` → `pwd -P` 단 1줄이다. 제품 파일은 수정하지 않았다.
- 원인: STAGE_DIR만 physical path로 바꾸고 ROOT_DIR는 logical path로 남기면 macOS `/var` → `/private/var` 별칭 아래에서 같은 디렉터리인데 문자열이 달라 위험 경로 비교를 통과할 수 있었다. 앞 감사의 “mktemp 실패 경로 제거” 판정은 유지하되, mktemp가 프로젝트 루트를 반환하는 주입 상황의 경로 비교 안전성은 이 수리 전까지 충분하지 않았다.
- 수리 판정: ROOT_DIR와 STAGE_DIR를 모두 `pwd -P`로 정규화하므로 같은 물리 프로젝트 루트가 case 위험 경로와 일치하여 trap 등록 전에 exit한다. EXT_DIR/OUT_DIR도 canonical ROOT_DIR에서 유도하므로 같은 기준이다. 기능 범위 변화는 없다.
- 읽은 근거: `/Users/armsone/git/Barobogi-MacOS/.sync/reports/evidence/progressive-sync-20261022/build-guard-negative.json`. before_fix 격리 fixture에서 별칭 우회/sentinel 삭제가 실제 관찰되었고 actual_product_files_touched=false로 기록되어 있다. after_fix 3조건(생성 거부/프로젝트 루트 반환/빈 문자열 성공)은 모두 exit1, sentinel_preserved=true, root_exists=true다. 프로젝트 루트 반환은 Unsafe build staging directory를 출력했다. 이는 TM이 실행한 증거이며 독립 검토자가 재실행한 결과가 아니다.
- 현재 소스 SHA256은 after_fix 증거의 `c4a4e443147544be4518aec43e30bd54125bc9a49c1ffa68a65b476987a6e50b`과 일치한다. 이 추가 수리 검토는 통과. 앞의 점진 표시 P2 2건은 별도 담당자 수정/실행 검증 대상이다.
