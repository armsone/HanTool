# Meta 실제 게시 확인 + 진단 채널 공개화 — 소스 체크포인트 (2026-11-14, 빌드 전)

상태: 소스만 변경. 빌드/설치/UI/AI 전송 없음. 설치본 그대로 1.33.8/202611132338 PID 77231 (main f2e89b19…).

## 해시
- 작업 트리 AssistantWebSession.swift: c5e8cbed… → 88bb43bd809b84969881105716f25c55e8dfb503e6d755b9b2b8cff704454e42 (델타 `postconfirm-aws.patch`)
- 작업 트리 AIService.swift: 9bc47393… → 55ac412459a61ac9cb283a84a319a4f922c6cbbc38b88bef52a38296ccde029a (델타 `postconfirm-aiservice.patch`)
- GlobalAssistantDock.swift 0762d06a… 변경 없음
- 빌드 변형(Claude 미빌드 2청크만 제외): `AssistantWebSession.swift.build-without-claude-pending.postconfirm`
  94da3b67a5cc819a974dd72c45d239bb656b9f8b4818e059248d655e918217f8 = 이전 변형 4b14cc8e… + 같은 델타.
  작업 트리와의 차이 = Claude 청크 줄만(이전 variant-vs-worktree.diff 와 변경 줄 동일 확인, `variant-vs-worktree.diff`).
- 보존 사본: `freeze/*.live` (현 작업 트리 그대로). 빌드 절차는 이전과 동일(교체→빌드→trap 복원→88bb43bd… 일치 확인).

## 검사 (최종 1회)
- swiftc -parse OK: AssistantWebSession.swift, AIService.swift, 빌드 변형
- 내장 스크립트 jsc checkSyntax OK: 작업 트리, 빌드 변형 (검사기가 잘못된 문법을 거부하는 것 확인)

## 변경 1: Meta 실제 게시 확인 (Meta 전용, 다른 6개 서비스 경로 그대로)
- JS `submitPageContextNow` (2765~2785행): 클릭 직전 `metaOwnPosts` 기준선 → btn.click() → 최대 8초 `observe`.
  우리 질문 시작부(공백 제거 80자)를 담은 화면 표시 노드가 기준선보다 늘고 새 노드가 있을 때만 `{ok:true}`.
  입력칸·그 전송 루트·contenteditable/textarea/nav/aside/header/dialog/aria-hidden 은 제외. 문서 이동(gate) 시 즉시 중단.
- 증거 없으면 `{ok:false, reason:'post-unconfirmed', restored}`: 같은 문서이고 클릭 후 새 입력(touchGen)이 없을 때만
  우리 첨부 정리(imageCleanup, 기존 소유 확인) → `restoreRaw`(기존 조건: 같은 입력칸·같은 주소·입력칸이 우리 프롬프트이거나 빈 경우만, 정확 원문 우선).
  자동 재전송 없음. 대기 중 pageContextInFlight 유지로 두 번째 Enter 도 삼켜짐(이중 게시 없음).
- JS `metaOwnPosts` (2789행~): 신규. 텍스트 비교는 페이지 안에서만, 로그/네이티브로 내용 전달 없음.
- JS `restoreRaw` (2724행): 성공 여부(boolean) 반환만 추가, 기존 호출부 동작 동일.
- Swift `handlePageContext` (588~595행): Meta 이고 `post-unconfirmed` 또는 호출 결과 없음(클릭 후 페이지 이동 가능)이면
  "확인하지 못했습니다 [post-unconfirmed] … 다시 보내기 전에 대화를 확인" + 복원 여부 문구, `.refused`, draftPreserved=restored. 단정적 실패 문구 아님.
- Swift `postUnconfirmed` (1396행): 신규 정적 판정.

## 변경 2: 진단 채널 (afpc/afnav 만 NSLog → OSLog Logger)
- `import OSLog` (두 파일), `Logger(subsystem: "com.local.screentranslator", category: "AssistantDiag")`, `.notice`(기본 레벨),
  모든 보간에 명시적 `privacy: .public`. 앱의 기존 Logger 관례와 같은 subsystem. 다른 NSLog/설정/시스템 로그 설정 변경 없음.
- afpc (AssistantWebSession.swift 400행): kind(닫힌 집합) + 고정 코드(정규식 제한 코드 포함)만. 새 코드 `sub-unconfirmed r0|r1`.
- afnav (AIService.swift 589~611행): Copilot 서비스일 때만(기존 가드). id 는 큐레이션 목록에 있을 때만, 아니면 "custom".
  scheme 은 형식 검사 후, host 는 이 서비스 관련 호스트·기존 로그인 호스트·copilot.cloud.microsoft·`.microsoft`/microsoft.com 만 공개, 그 외 "other".
  경로/쿼리/자격 증명/본문 없음. 내비게이션 허용/차단 로직은 변경 없음.
- 읽기 예: `log stream --predicate 'subsystem == "com.local.screentranslator" AND category == "AssistantDiag"'`

## 미검증 (런타임 필요, 추측으로 PASS 처리하지 않음)
- Meta 가 보낸 사용자 메시지를 실제로 어떻게 그리는지(DOM) 관찰 기록 없음. 확인 조건은 "질문 시작부 텍스트가 입력칸 밖 새 노드로 표시"에 의존.
  Meta 가 긴 메시지를 첫 80자 미만으로 접어 보이거나, 텍스트 대신 파일 카드로 바꾸거나, 화면 밖 가상화로 렌더하면
  실제 게시되어도 `post-unconfirmed`(안전 쪽 오판)가 됨. 필요한 최소 메타데이터: 성공 게시 1회 후 새 사용자 메시지 노드의
  태그/role/data-* 속성 이름과, 텍스트 시작부가 그 노드 textContent 에 있는지 여부(내용 자체는 불필요).
- 새 대화 → 대화 주소 전환이 전체 문서 재로드면 호출이 결과 없이 끝나 `post-unconfirmed r0` 로 표시됨(재전송·복원 없음).
- 이미지 동반 여부는 확인 조건에 포함하지 않음(이미지 ready 검사는 기존대로 클릭 전).
