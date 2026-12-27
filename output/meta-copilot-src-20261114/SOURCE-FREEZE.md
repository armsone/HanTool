# Meta 자동 이미지 + Copilot AI 창 이동 + 접두어 계약 — 소스 동결본 (2026-11-14, 빌드 전)

상태: 소스만 변경됨. 빌드·서명·설치 안 함. 설치본은 그대로 1.33.8/202611132338 (PID 70293, 실행 파일 sha256 359be3047b0c796f…).

## 검토 범위 (좁은 보안 검토, 1회)
패치: `meta-copilot-prefix.patch` (sha256 cd42c90c…). 파일 3개 중 2개만 변경, GlobalAssistantDock.swift 변경 없음.

1. Copilot 호스트/출처 (AIService.swift, AssistantWebSession.swift)
   - `isServiceChatHost`: 서비스 ID가 정확히 `copilot` 이고 호스트가 정확히 `copilot.cloud.microsoft` 일 때만 AI 창 안 링크 이동 허용 + 같은 창의 파일 선택(runOpenPanel) 허용.
   - `trustedOrigins(copilot)`: `https://copilot.cloud.microsoft` 1개 추가(페이지 브리지). 와일드카드·login.* 없음.
   - 같은 WKWebView·같은 저장소. 저장소 교체/쿠키 이동 없음. 근거: `copilot-origin-evidence.md`.
2. Meta 이미지 경로 (AssistantWebSession.swift 스크립트)
   - `IMG_ROUTE.meta`: 숨김 file input(multiple, accept에 image/), 항목 = `button[aria-label="Remove image"]` 의 가장 가까운 상자(img 1개+제거 버튼 1개, 3단계 이내), 이름 = img alt.
   - 범위 탐색 깊이: Meta만 ROOT_DEPTH(14), 그 외 10 유지.
   - Meta만 글 먼저 → 첨부 순서(첨부 미리보기가 Lexical 입력칸 안에 있어 이후 전체 덮어쓰기가 지움). 실패 시 내 첨부만 제거 후 원문 복원.
   - 기존 소유권 검사(파일 이름·단일 항목·ready·send 활성·gate) 그대로 사용. `supportsPageImage`/`IMAGE_PAGE_KINDS` 에 meta 추가.
   - 근거: `meta-manual-proof.md` (수동 1회 첨부·제거 AX 증거, 자동 기능 완료 아님).
3. 접두어 계약 정정 (스크립트)
   - `/질문` 명시 접두어는 서비스 자체 슬래시 메뉴가 열려 있어도 일반 전송으로 넘어가지 않음(`pageContextVerdict` 메뉴 예외 삭제, 입력칸 미식별 시 거부 조건의 메뉴 예외 삭제).
   - 빈 listbox 판정(`menuOptions`)은 진단 코드용으로 보존. 새 명령/옵션 없음. 비접두어 일반 전송 경로 변경 없음.

## 미빌드 Claude 변경 보존 (이번 시험 범위에서 제외)
- 설치본 스크립트와 비교해 확인된 미빌드 Claude 청크 2개: `attachmentKind` 의 claude 블록, `claudeScope` 최광역 범위.
- 보존: `claude-pending.patch`, `claude-pending-chunk*.txt`. 작업 트리에는 그대로 남아 있음(되돌리지 않음).
- 빌드용 제외본: `AssistantWebSession.swift.build-without-claude-pending` (설치본 스크립트 대비 차이 = 이번 변경만, 확인함).
- 빌드 절차 제안: 작업 트리 파일을 `freeze/` 사본으로 보관 → 제외본으로 교체 → 빌드 → 작업 트리 파일을 `freeze/` 사본으로 복원 → sha256 4a7cad24… 일치 확인.
- 한계: 스크립트 밖 Swift 코드의 미빌드 Claude 변경 여부는 바이너리 비교로 확인하지 못함.

## 검증한 것 / 못한 것
- 확인: JS 문법(jsc) OK, Swift parse OK(두 파일+제외본).
- 미확인(빌드 후 실제 실행 필요): Copilot AI 창의 cloud.microsoft 로그인 대화 표시, 그 화면에서 입력칸 선택자·이미지 경로 일치, Copilot 첫 이미지 안내 1회 수동 확인, Meta 자동 첨부 후 실제 그림 답변.
