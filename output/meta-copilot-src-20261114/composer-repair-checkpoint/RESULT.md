# 현재 입력칸 복구 — 실제 관찰 + 소스 수정 (2026-11-14 05:2x, 빌드·설치·AI 질문 없음)

## 실제 관찰 (agent-desktop 1.2.0 CLI만, PID 82850, 스냅샷 원본은 즉시 삭제)
- 창 목록: 보이는 창은 메인 창 w-19916 하나(1707x1357). 나머지 w-19917~19924는 보이지 않는 30/33pt 높이의 메뉴 막대용 창. sheet/popover/alert 없음 → 새 AI 팝업이나 네이티브 창 없음.
- Meta(비서 패널 웹 영역, `main`만 확인, 사이드바/과거 대화는 읽지 않음): heading 1, statictext 4, image/figure/canvas 0,
  우리 질문 조각("글 요점"/"도형") 0, "참고 자료" 0, 픽스처 본문("등대") 0, .png/.jpg 0, 입력칸 값 '\n'(길이 1), 보내기 disabled.
  → 지금 보이는 화면에서 우리 게시물, 이미지, 답변은 **확인되지 않음**. 서버 실패라는 뜻은 아님(늦게 게시될 가능성 unknown). 복원/재전송 안 함.
- Copilot: 정식 CLI로 제공자를 Copilot으로 바꾸자(AXPress) 패널 웹뷰가 홈 랜딩(`Microsoft Copilot | 로그인`, "채팅으로 이동")으로 다시 로드됨.
  → 이전에 남아 있던 서식 프롬프트 입력칸 노드는 더 이상 존재하지 않음(관찰 불가). 다시 로그인하는 동작은 금지라서 UI 작업을 여기서 멈춤.
  현재 Copilot 입력칸의 readback 비트는 얻지 못함.

## 원인
- 정적으로 확인(소스 증명): `composer-write-failed` 결과에 `restored` 가 없어서 Swift `restoreFailed` 가 항상 false였음
  → 실제 복원 여부와 관계없이 UI가 "입력한 내용은 그대로 두었습니다" + `draftPreserved: true` 로 표시(관찰된 거짓 표시와 일치).
  `send-button-not-ready` 와 Meta 텍스트 선행 첨부 실패 경로도 같은 문제였음.
- 정적으로 확인: 쓰기 실패 뒤 `restoreRaw` 는 입력칸이 `norm(promptText)` 이거나 비어 있을 때만 복원함. 실제 입력칸은 서식 프롬프트로 보였는데도
  복원되지 않았으므로 (a) readback ≠ norm(promptText), 또는 (b) 현재 입력칸 ≠ c.el / 주소 변경 중 하나가 성립했음.
- 런타임에서는 아직 모름: (a)와 (b) 중 무엇인지, (a)라면 어떤 차이인지(잘림/중복/붙여넣기 추가/정규화 차이). 근거 없이 writer는 바꾸지 않음.
- Meta: 클릭 뒤 우리 입력칸이 분리되고 새 빈 입력칸이 생김(q=111001010). 원인(재마운트 주체)은 모름. 전송 경로는 바꾸지 않음.

## 수정 (AssistantWebSession.swift만, AIService/GlobalAssistantDock 변경 없음)
1. `submitPageContextNow`: `composer-write-failed`, `send-button-not-ready`, Meta 텍스트 선행 첨부 실패 경로가 실제 `restored` 를 반환함.
2. Swift 실패 분기: `restored` true → "입력한 원문을 입력창에 되돌렸습니다.", false → "원문 복원을 확인하지 못했습니다.",
   nil(입력칸에 쓴 적 없는 경로) → 기존 문구. `draftPreserved = restored != false`. 로그는 `r0`/`r1`, 쓰기 실패 시 `w=<15비트>`.
3. 쓰기 실패 복원: 쓰기 직후 readback을 기록함(`after`, 쓰기 이후 입력 없음 + 같은 현재 입력칸일 때만). 쓰기 시작 시 입력칸은 정확히
   원문이었으므로 이 값은 우리 것뿐임. 이 값과 정확히 같고 그 뒤에도 입력이 없을 때만 원문으로 복원함. 모르는 사용자 초안은 그대로 둠.
4. Meta post-unconfirmed 전용 재획득: 우리 입력칸이 분리된 경우에만 적용. 조건은 같은 문서·같은 주소, 클릭 이후 입력 없음,
   지금도 우리 새 메시지 없음(`metaOwnPosts` 를 클릭 직전 스캔과 비교), 유일한 새 현재 입력칸이 비어 있음, 그 scope에 첨부 0개.
   모두 충족할 때만 그 입력칸에 정확한 p.raw를 씀(Lexical exact, still 가드 유지). 그 외에는 r0. 재전송은 없음.
5. `writeComposer` 일반 분기: 진단 플래그만 추가(insertText 성공 여부, paste fallback 실행 여부). 쓰기 동작은 그대로.
- 공유 계약 영향: 다른 제공자의 `send-button-not-ready` 도 이제 실제 복원 결과를 표시함(전에는 항상 "그대로 두었습니다"). 동작 자체는 같음.

## w 비트 (Copilot 다음 실행에서 원인을 판정하는 데 쓰는 고정 플래그, 순서대로)
연결됨 / 현재 입력칸===우리 것 / 같은 주소 / 같은 문서 / 쓰기 이후 입력 없음 / insertText 성공 / paste fallback 실행 / readback 빈칸 /
readback=원문 / 원문으로 시작 / 프롬프트 앞 40자로 시작 / 프롬프트가 readback으로 시작(잘림) / 더 짧음 / 더 김 / 프롬프트 2회 포함(중복)

## 해시
- AssistantWebSession.swift 11948180… → 88343e2df84fd193abe05718564edb9e8bc191940a9625093927b3dba6634318 (`composer-repair-aws.patch` fde2a902…)
- AIService.swift 1bb4e093… 그대로, GlobalAssistantDock.swift 0762d06a… 그대로
- 빌드 변형(Claude 미검증 2청크만 제외): d9c375b9… + 같은 패치 → `AssistantWebSession.swift.build-without-claude-pending.composer`
  640ff00a23d64f3f663a858ca992a52dfc0a4f5f94fd273b0ad578dd5cbaaf7e. 작업 트리와의 차이 줄 = 이전 variant-vs-worktree.diff 와 같음(Claude 청크만).

## 검사 (1회)
- swiftc -parse OK: 작업 트리, 빌드 변형. 내장 JS jsc checkSyntax OK: 작업 트리, 빌드 변형(잘못된 문법 거부 확인).

## 남은 필수 작업
- 빌드 변형 빌드 → 보존 설치 → Copilot: "채팅으로 이동" 뒤 같은 원문 1회 → `sub-fail composer-write-failed w=… r?` 또는 sub-ok 확인.
  w로 원인이 정해지기 전에는 writer를 수정하지 않음.
- Meta: 자체 새 대화에서 1회 → sub-ok, 또는 `sub-unconfirmed r1`(새 빈 입력칸에 원문이 복원되었는지 화면으로 확인) / r0.
- 결과 3/5/2(Meta, Copilot) 미획득.
