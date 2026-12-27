# Meta JS→native 계약 + Copilot 이동 정적 진단 체크포인트 (2026-11-14, 빌드 전)

빌드·UI 작업 없음. 설치본은 그대로(1.33.8/202611132338, exe sha256 db95d7d1…).

## 파일
- before/ : 편집 직전 작업 트리 사본 (AssistantWebSession 4a7cad24…, AIService 3d039642…, GlobalAssistantDock 0762d06a…)
- meta-contract.patch (sha256 6515b6b1…) : AssistantWebSession.swift 1개만 변경. AIService/GlobalAssistantDock 변경 없음.
- 작업 트리 AssistantWebSession.swift 새 sha256 6d5cf941… (Claude 미빌드 블록 2개 그대로 유지)
- AssistantWebSession.swift.build-without-claude-pending.contract (sha256 e6c794b7…) : 검토된 빌드 변형(5735499b…) + 같은 패치.
  작업 트리와의 차이 = claude-pending.patch 내용만(줄 번호만 이동) 확인.
- 확인: Swift parse OK, 내장 JS jsc checkSyntax OK (두 파일 모두).

## Meta 계약 매핑 (정적)
JS interceptPageContext → post({t:'pageContext', req, via, raw, att, ak, gen} + n/doc/u/s) → handler 'afPlanner'(격리 world, 주 프레임)
→ AssistantWebScriptProxy(epoch) → receive: epoch/world/isMainFrame/webView/신뢰 origin/nonce/doc 토큰/doc==docID
→ handlePageContext: 요청 토큰·중복 → raw/명령/길이/att/gen 거절(모두 표시) → onPageContext(GlobalAssistantDock.bindAssistantHandoff, 일반 배선)
→ publish(.pending "현재 페이지를 읽는 중…") → promptWithCurrentPage(includeVisual = supportsPageImage, meta 포함)
→ submitPageContextPrompt → submitPageContextNow(meta: 글 먼저 → 첨부) → btn.click → 성공 publish.
meta 플래그: supportsPageImage / IMAGE_PAGE_KINDS / SUPPORTED_PAGE_KINDS 모두 일치. 키 이름·타입 불일치 없음.

## 정적으로 확인된 사실
1. JS는 intercept 시점에 입력칸을 지우지 않음. raw를 바꾸는 코드는 submitPageContextNow의 writeComposer(promptText)(네이티브가
   onPageContext 성공 후 submit을 호출해야만 실행), consumePageContext('//' 전용), restoreRaw 뿐.
2. 성공 상태가 publish(.ready …) 였고 입력 막대(activeFeedback)는 .ready를 표시하지 않음 → 성공 전송과 무응답이 화면에서 구분 불가.
3. 수동 캡처 버튼은 .pending 동안 비활성 → k=ei 진단을 얻은 시점에 handlePageContext는 대기 중이 아니었음(미도달 또는 이미 끝남).
4. Meta 글-먼저 경로의 send-button-not-ready 분기는 restoreRaw → imageCleanup 순서였음(첨부가 입력칸 안이라 같은 함수의
   첨부 실패 분기 주석과 모순: 원문 복원 쓰기가 미리보기 노드를 지운 뒤 imageCleanup이 isConnected=false로 아무것도 제거하지 못함).
5. 글을 넣은 뒤 attach / 최종 확인에서 예외가 나면 복원 없이 js-call-failed 로 끝나 페이지 프롬프트가 입력칸에 남을 수 있었음.
6. intercept에서 attachmentKind()/generating() 예외 시 post 없이 75초 동안 요청이 걸려 있었음(이후 Enter 삼킴).
7. receive의 doc≠docID, handlePageContext의 generation/ctx 불일치는 아무 표시 없이 반환.

## 변경 (AssistantWebSession.swift)
- receive: pageContext 인데 doc≠docID → refused [pc-doc] (nonce·origin·world 검사 통과 후에만, 보안 가드 변경 없음)
- handlePageContext: generation/ctx 불일치 → refused [pc-stale] (epoch·요청 토큰 검사는 그대로 먼저)
- 성공 상태 .ready → .accepted (같은 문구, 입력 막대에 표시)
- JS pcStage 고정 문자 진단(diag 'pc='): i 가로챔, t 검사 예외, p/x 전송/전송 실패, s/u submit 수신/알 수 없는 요청,
  k/f 전송 클릭/실패, c 취소, o 시간 초과. 질문·본문·URL·이미지 없음.
- intercept 검사 예외 → 즉시 refused 'pagecontext-exception', 대기 요청 생성 안 함
- Meta 글-먼저: send-button-not-ready 에서 첨부 제거 후 원문 복원, attach 예외 → 'attach-exception' 으로 복원 경로, 최종 확인 예외 → 복원 경로

## 남은 미확인 (실행 증거 필요)
- 실제 실패 단계: 다음 1회 실행에서 상태 문구 + 수동 캡처 diag 'pc=' 로 판정
  (ip만 = 네이티브 무응답/드롭, ips(k|f) = submit 도달, ipc = 네이티브 거절, it/ix = JS 쪽).
- Lexical 원문 복원은 norm(raw)(공백 연속·줄바꿈 축약) — 단일 공백 질문은 그대로, 여러 줄 원문은 정확 복원 아님(기존 제약).
- post() 실패 시 alive=false 로 스크립트 전체가 멈추는 기존 동작은 바꾸지 않음.

## Copilot (정적, 변경 없음)
- isServiceChatHost('copilot', 정확히 copilot.cloud.microsoft) 는 decidePolicyFor(linkActivated, 605–606행)와
  isCurrentServicePage(723행)에서 실제 사용. 설치 바이너리에 문자열 존재(2회) 확인.
- AI 창 → 메인 탭으로 가는 경로는 decidePolicyFor linkActivated 분기의 cancel + onOpenExternalURL(607–608행) 하나뿐.
  createWebViewWith(657행)는 targetFrame nil/window.open 모두 별도 NSWindow 팝업을 만들고 메인 탭을 열지 않음.
- 따라서 '채팅으로 이동' 클릭의 첫 요청 호스트가 정확히 copilot.cloud.microsoft 가 아니거나(리디렉트 전 다른 호스트),
  현재 서비스 ID가 'copilot' 이 아님. 어느 쪽인지는 실행 증거(첫 요청 호스트) 없이 정할 수 없어 수정하지 않음(추측 호스트 추가 금지).
