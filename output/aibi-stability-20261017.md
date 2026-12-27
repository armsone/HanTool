# AIBI 끼어듦(interruption) 안정성 — Sources/AIBIMacEngine.swift

대상 프로젝트: /Users/armsone/git/Barobogi-MacOS (현재 소스가 기준, AIBI distribution 스냅샷 미적용)
작업 시각: 09:11 Claude Sonnet 5 (KST)

## 1차 수정(이전 보고, 17:04 — 시각 오기 정정됨)
- `AIBINavigationGuard.webViewWebContentProcessDidTerminate(_:)` 추가, 메인/자식(OAuth 팝업) 신원 구분.
- `processTerminated` 플래그 추가, `waitForReadiness`/`injectAndSubmit`/`observe`/`takeover` 로그인
  대기 루프에서 해당 플래그를 확인해 `.failed(...)`로 끝내도록 함.

## 2차 리뷰에서 발견된 결함과 근본 원인
1차 수정은 **폴링 루프**에서만 `processTerminated`를 확인했다. 두 경로가 빠져 있었다:

1. `takeover(.manual, ...)` (수정 전 892~895행)은 `withCheckedContinuation`으로 직접
   `manualContinuation`을 걸어두고 대기하는데, 이 대기에는 폴링 루프가 없다. 렌더러가
   수동 전환 중(사용자가 응답을 붙여넣기 전) 종료되면 `processTerminated` 플래그만 세워질 뿐
   이 continuation을 깨우는 경로가 전혀 없어 작업이 영구히 멈춰 있었다(행 콜백은 플래그만
   세팅하고 끝남 — "콜백이 플래그만 설정" 문제).
2. `canExecute`/`executePage`의 await 이후 재확인은 `isCurrent(gen)`과 웹 보기 동일성만
   확인했고 `processTerminated`는 보지 않았다. `callAsyncJavaScript` 호출이 진행 중일 때
   렌더러가 죽어도 세대(`gen`)는 그대로이므로, 그 사이에 늦게 도착한 JS 결과(이미 보냈던
   `evaluate`/`callRuntime` 값)가 `isCurrent(gen)` 검사를 그대로 통과해 `observe`가 그 결과를
   그대로 적용할 수 있었다.
3. `run()`의 최종 반환(519행)은 `gen == generation`일 때만 실제 `outcome`을 쓰고, 세대가
   바뀌면 무조건 `.cancelled`로 덮어 호스트(Mail 등)에 실제 실패 사유를 숨긴다. 따라서 종료
   처리를 "세대를 올려 무효화"하는 방식으로 고치면 실패 사유가 `.cancelled`로 뭉개져 UI에
   진행 상태만 멈춘 채 남는다(요청에서 금지한 "폴링 플래그만 추가" 식 접근이기도 함).

## 2차 수정 — 단일한 종료 경로로 정리
`Sources/AIBIMacEngine.swift`에 `handleProcessTerminated()`를 추가하고, `onProcessTerminated`
콜백이 플래그만 세팅하던 것을 이 함수 호출로 교체했다. 세대(`generation`)는 올리지 않는다
(그러면 `run()`이 실제 실패 사유를 `.cancelled`로 덮어버리기 때문) — 대신:

1. `processTerminated`를 세우고(중복 호출 방지 가드 포함) `log("renderer_terminated")` 기록.
2. 대기 중인 `manualContinuation`이 있으면 그 자리에서 **정확히 한 번** `.failed(rendererTerminatedMessage(config))`로 재개하고 `manualContinuation`을 `nil`로 비운다(이후 `cancel()`/`applyManual`의 이중 재개 방지).
3. `canExecute(gen:on:)`에 `!processTerminated` 조건 추가 — 종료 이후의 모든 신규 `callRuntime`/`ensureRuntime`/`executePage` 호출을 선제 차단.
4. `executePage`의 await 이후 재확인(1080행대)에도 `!processTerminated`를 추가 — 호출을 보낸 시점엔 살아 있었지만 응답이 오기 전에 렌더러가 죽은 "이미 보낸 요청"의 늦은 결과도 폐기하고 `nil`을 반환하게 함. `observe`/`injectAndSubmit` 등은 이미 `nil` 반환을 "이번 틱은 결과 없음"으로 처리해 루프 상단의 `processTerminated` 검사로 되돌아가므로 추가 폴링 플래그 없이도 자연스럽게 `.failed`로 귀결된다.
5. `takeover(.manual, ...)`에서 continuation을 거는 그 순간에도 `processTerminated`가 이미
   참이면(세팅과 등록 사이의 경합) 즉시 `.failed(...)`로 반환하도록 보강 — handleProcessTerminated가
   이미 한 번 실행되어 이후 재호출되지 않는 상황(위 1번 가드)과의 경합을 닫음.

결과적으로 렌더러 종료는 어느 단계에 있든(폴링 대기 중이든, `manualContinuation` 대기 중이든,
in-flight JS 호출 결과를 기다리는 중이든) 정확히 한 번의 `.failed(rendererTerminatedMessage)`로
귀결되고, `run()`은 `gen == generation`이 그대로 유지되므로 이 실패 사유가 그대로 호출자(Mail
등)에 전달된다 — 진행 상태가 멈춘 채로 `.cancelled`에 가려지는 일이 없다.

## 보존된 기존 경로
- `generation`/`isCurrent(gen)` 기반 취소·세대 무효화 로직 자체는 그대로 두었다(세대를 올리지
  않는 쪽을 택했을 뿐, 세대 비교 자체의 의미는 바꾸지 않음).
- `cancel()`/`applyManual()`의 `manualContinuation` 단일 소비 규약 유지 — `handleProcessTerminated`도
  소비 직후 `nil`로 비워 동일 규약을 따름.
- 메인/자식(OAuth 팝업) 신원 구분은 `AIBINavigationGuard` 쪽 로직 그대로이며 이번 수정은 건드리지
  않았다 — 자식 팝업 종료는 여전히 메인 작업을 중단시키지 않는다.
- 자동 재전송·재로드 없음, 기존 대화/프롬프트 보존(응답이 와 있지 않은 진짜 종료 상황에서만
  실패 처리).
- 선택자·추출 로직, 계정/쿠키/보안 관련 코드는 변경하지 않음. 로그는 이벤트명과 기존 허용
  목록 지표만 기록(원문·프롬프트·URL 없음).

## 구문/스코프 자체 점검
- `swift -frontend -parse Sources/AIBIMacEngine.swift` 통과(파싱 오류 없음).
- `handleProcessTerminated()`가 참조하는 `manualContinuation`, `config`, `processTerminated`,
  `rendererTerminatedMessage`는 모두 같은 `@MainActor final class` 스코프 내 기존 프로퍼티/메서드이며
  타입 일치 확인(`continuation.resume(returning: .failed(String))`).
- `canExecute`/`executePage` 변경 지점은 둘 다 기존 가드 체인에 조건을 추가한 것으로, 반환형·호출부
  시그니처 변경 없음.

## 남은 라이브 점검(이번 마일스톤 범위 밖)
- 실제 WebContent 프로세스 종료를 수동 전환 대기 중에 트리거해 `manualContinuation`이 멈추지
  않고 실패로 해소되는지 런타임 확인.
- in-flight `callRuntime` 호출 직후 렌더러를 종료시켜 늦은 결과가 `observe`에 반영되지 않는지
  확인.
- 전체 빌드·서명·패키징은 TM이 예정한 단일 직렬 빌드 절차에서 수행.
