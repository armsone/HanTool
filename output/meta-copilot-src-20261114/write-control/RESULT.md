# Copilot composer-write-failed — 실제 비교와 소스 수정 (2026-11-14 05:3x, 빌드·설치 없음)

## 준비 UI 계약 (소스)
- 기존 '질문…' 준비 UI(`AIPageContext` → "입력이 준비되었습니다")는 `__AIBI_RUNTIME__.injectPrompt`(insertHTML) + `verifyPromptInjected`를 씀.
  `writeComposer`와는 **다른 함수**임. 그래서 준비 UI 대조는 하지 않고, 자체 고정 화면 질문 1회로 실패를 재현함.

## 실제 관찰 (agent-desktop 1.2.0 CLI만, PID 82850, 출력은 bool/개수/코드포인트만)
- GATE_OK(127.0.0.1:8766/provider-check.html, 선택된 자체 탭). Copilot은 "채팅으로 이동"(AXPress) 한 번으로 copilot.cloud.microsoft 채팅에 들어감. 로그인/동의 없음.
- 입력칸: textfield 'Copilot에 메시지 보내기', AXDOMIdentifier `m365-chat-editor-target-element`(= knownComposer). 빈 상태 값은 '\n'.
- 원문 '/ 글 요점과 중요한 메일, 그림의 도형을 알려줘.'(28자)를 set-value로 넣음 → 값 30자, 위치 28·29에 **U+200B U+200C**.
  폭 없는 문자를 빼면 원문과 정확히 같음. 보내기 활성.
- Return 1회 → afpc `rx-ok h-parse cb-call cb-ok image sub-call sub-fail composer-write-failed`.
- 실패 직후 같은 입력칸: 3094자, 서식 프롬프트 **2벌**(헤더 2, '사용자 질문:' 2, 질문 2). 원문('/ …') 0.
  두 벌은 폭 없는 문자를 빼면 같음(각 32줄바꿈·빈 문단 6, 고정 템플릿 줄 6/6 정확). 1벌째 끝 = 질문+U+200B U+200C,
  그 직후 바로 2벌째가 시작됨. 2벌째 끝 = 질문+U+200B U+200C + 편집기 끝 U+200B U+200C. 그 밖의 폭 없는 문자, 둥근 따옴표, NBSP는 0.
  첨부 0, 보내기 활성. 화면 문구 "…입력한 내용은 그대로 두었습니다"(설치본, 사실과 다름).

## 원인 (관찰 + 소스로 증명됨)
1. m365 편집기는 내용 끝에 렌더러 표지 U+200B U+200C를 둠. `textOf`(innerText)가 이 표지를 원문에 포함해 캡처하고(1벌째 안에 들어 있음),
   네이티브 trim은 이 문자를 지우지 않으므로 promptText에도 들어감.
2. `norm`은 U+200B만 지우고 U+200C는 남김 → 쓰기 직후 `norm(textOf(el))` = norm(prompt)+U+200C ≠ norm(prompt) → 항상 불일치.
3. 불일치 → paste fallback 실행. 이 편집기는 붙여넣기를 교체가 아닌 뒤에 추가로 처리함 → 프롬프트 2벌. 여전히 불일치 → composer-write-failed.
   restoreRaw 조건(`cur === norm(prompt)` 또는 빈칸)이 성립하지 않아 원문이 복원되지 않음 → 서식 프롬프트가 남음(이전 관찰과 일치).
- 합성 jsc 검사(원문/프롬프트 + 표지): 이전 norm 불일치, 수정 후 일치, 중복은 계속 불일치, 문장 안 ZWNJ 보존, 끝 줄바꿈 앞 표지 제거 → 111111.

## 수정 (AssistantWebSession.swift만, `copilot-write-fix.patch`)
1. `textOf`: copilot이고 id가 `m365-chat-editor-target-element`인 편집기에서만, 맨 끝(뒤에 공백만 있는 위치)의 U+200B U+200C 한 쌍을 비교용으로 뺌.
   캡처·readback·복원·사전 검사가 모두 같은 getter를 쓰므로 일관됨. 사용자 본문은 바꾸지 않음. norm과 다른 제공자는 변경 없음.
2. `writeComposer` 일반 분기: m365 편집기에서는 insertText 뒤 정확 일치를 확인하고, 아니면 기존 유한 `observe` 1500ms로 한 번 기다림(touchGen/still/연결 가드).
   **paste fallback은 실행하지 않음**(이 편집기에서는 추가로만 동작해 정확 일치를 만들 수 없음이 관찰됨). 실패하면 기존 restoreRaw/w/restored 경로로 감.
- 유지: 실제 restored 불리언, 정직한 UI, Meta 재획득/SafeRestore, 문서·주소·자체 파일·새 입력 없음 가드, Copilot 탐색/도메인 변경 없음.

## 해시
- AssistantWebSession.swift 88343e2d… → **559ca0ed194a80138f71b493860727edcbccfbf0d81042df7454e0cbb5d01a04** (patch f26b1198…, freeze/ 사본)
- AIService.swift 1bb4e093… / GlobalAssistantDock.swift 0762d06a… 그대로
- 빌드 변형(Claude 미검증 2청크만 제외): 640ff00a… + 같은 패치 → `AssistantWebSession.swift.build-without-claude-pending.write`
  **3a6326b79e48a16cd59ee51799560f7c0f437bb7170314a413e58b4050f36ded**. 작업 트리와의 차이 내용은 이전과 같은 Claude 청크뿐임(줄 번호만 이동).

## 검사 (1회)
- swiftc -parse OK(작업 트리, 변형). 내장 JS jsc checkSyntax OK(둘 다, 잘못된 문법 거부 확인). 합성 의미 검사 111111.

## 현재 상태
- Copilot 입력칸: 우리 2벌만 있는 것을 확인한 뒤 AX clear 실행 → 값 '\n', 보내기 없음, 첨부 0, 생성 중 0, 페이지에 우리 질문/헤더 0(게시 없음).
  패널은 같은 Copilot 채팅에 있고 원격 대화는 삭제하지 않음. 독 하단에는 설치본의 실패 문구가 남아 있음.
- 고정 화면 서버 PID 45064 유지. 자체 log stream은 중지함(log-stop.sh STOPPED).

## 남은 일
- 변형 `.write` 빌드 → 보존 설치 → Copilot 같은 원문 1회 → sub-ok와 실제 AI 답변을 확인(페이지+이미지 기능 PASS는 실제 답변으로만 판정).
  다시 실패하면 `w=`/`r?`를 기록함.
- Meta: 이전 checkpoint의 남은 일 그대로(자체 새 대화 1회).
