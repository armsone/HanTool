# Copilot m365 별칭 + Meta 클릭 직전 상태 비트 — 소스 동결 (2026-11-14, 빌드 전)

상태: 소스만 변경. 빌드/설치/AI 전송 없음. 설치본 그대로 1.33.8/202611132338 PID 79739 (main 633c7a71…).

## 해시
- AIService.swift 55ac4124… → 1bb4e0931e05c8b32c6955962bb17bc3ef6682ce24d2da5edd987f1035a4e7ff (`copilot-m365-alias.patch`)
- AssistantWebSession.swift 88bb43bd… → 11948180b886097e2965bf350bd8ab0aa91d1043db2dd0930c9bee79f2199c7f (`meta-preclick-aws.patch`)
- GlobalAssistantDock.swift 0762d06a… 변경 없음
- 빌드 변형(Claude 미빌드 2청크만 제외): `AssistantWebSession.swift.build-without-claude-pending.preclick`
  d9c375b994a79ae95224f84bb43bfb799a4fc1a4e9eb4ddfeb464150dd0484aa = 이전 변형 94da3b67… + 같은 델타.
  작업 트리와의 차이 변경 줄 = 이전 variant-vs-worktree.diff 와 동일(Claude 청크만) 확인.
- 보존 사본: `freeze/*.live`

## 검사 (1회)
- swiftc -parse OK: AssistantWebSession.swift, AIService.swift, 빌드 변형
- 내장 JS jsc checkSyntax OK: 작업 트리, 빌드 변형 (검사기가 잘못된 문법 거부 확인)

## 변경 1: Copilot (AIService.swift `decidePolicyFor` linkActivated 분기만)
- `currentService.id == "copilot"` 이고 host 가 정확히 `m365.cloud.microsoft` 이면 외부로 넘기지 않고 같은 웹뷰에서 허용.
- `isServiceChatHost` 는 그대로 둠: 이 함수는 파일 선택 창 허용(`isCurrentServicePage`)에도 쓰이므로, 리디렉트 전용 호스트에
  파일 접근을 주지 않으려고 이동 분기에만 넣음. 브리지 신뢰 origin(`trustedOrigins`) 추가 없음: 리디렉트 중간 페이지에서
  브리지가 필요 없음(최종 페이지 copilot.cloud.microsoft 는 이미 신뢰됨). 와일드카드/인증 호스트/네트워크 변경 없음.

## 변경 2: Meta 클릭 직전 불변식 (Meta 전용, 다른 6개 서비스 경로 그대로)
- 쓰기 직전 `writeGen = touchGen`.
- 클릭 직전 한 번 `g` 비트(1=충족, 순서): 문서 그대로 / 현재 입력칸 === 쓴 입력칸 / 연결됨 / 주소 그대로 / 전체 프롬프트 존재 /
  우리 이미지 ready(없으면 1) / 전송 버튼 연결·활성 / 쓰기 이후 새 사용자 입력 없음 / 응답 생성 중 아님.
  하나라도 0이면 클릭하지 않음 → 우리 첨부 정리 → 기존 `restoreRaw`(같은 입력칸·주소, 비었거나 우리 텍스트일 때만) →
  `{reason:'preclick-stale', g, restored}`.
- 게시 미확인 시 복원 판정 직전 `q` 비트: 문서 이동 없음 / 같은 문서 / 클릭 후 입력 없음 / 우리 입력칸 연결 / 현재 입력칸 === 우리 것 /
  주소 그대로 / 우리 입력칸이 비었거나 우리 텍스트 / 다른 현재 입력칸이 비어 있음(재마운트 여부) / 우리 이미지 카드 아직 표시.
  복원 조건 자체는 바꾸지 않음(재획득 경로 추가 없음 — 소스만으로는 재마운트가 증명되지 않음).
- 로그(afpc, 고정 코드만): `sub-unconfirmed r0|r1 g=<9비트> q=<9비트>` (결과 없음이면 `-`), `sub-fail preclick-stale g=… r0|r1`.
  Swift 는 `^[01]{1,16}$` 만 통과.
- UI: r0 이면 "원문 복원을 확인하지 못했습니다."(이전 "입력창은 그대로 두었습니다." 제거), preclick-stale 도 복원 실패 시 같은 문구.
  draftPreserved 는 실제 복원 여부. 자동 재전송 없음.

## 읽기 전용 관찰 (agent-desktop snapshot 1회, 원본 즉시 삭제)
- 현재 Meta 웹 영역(내 계산 메시지 포함): 이미지/figure/canvas 역할 0, 우리 파일 이름 패턴 0, .jpg/.png 텍스트 0.
  → 보이는 대화에서 계산 메시지에 이미지가 붙어 있지 않음(접근성 트리 기준).

## 미검증
- r0 원인: 다음 실행의 `g`/`q` 비트가 필요. 원문 보존은 아직 실제로 증명되지 않음.
- Copilot m365 → copilot.cloud.microsoft 패널 내 리디렉트 동작, Meta 실제 게시 3/5/2: 빌드·실행 필요.
