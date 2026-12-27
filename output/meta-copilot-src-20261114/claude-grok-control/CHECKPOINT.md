# Claude/Grok 일반 이미지 대조 + 근거 기반 최소 수정 체크포인트 (2026-11-14)

## 실행 조건
- 설치본 1.33.8/202611132338, PID 86531, 창 w-19994 "한툴". 조작은 `/opt/homebrew/bin/agent-desktop` 만 사용
  (관찰 snapshot/screenshot, AXPress click, `type --headed`(PIDTargetedUnicodeText), `press`). osascript/AX setvalue/전역 좌표 없음.
- 매 원격 전송 직전 게이트: 선택 탭 "탭: HanTool provider verification"(selected), 주소 `http://127.0.0.1:8766/provider-check.html`.
- 사용자 탭 "(4) 놀이터"·Meta 대화 미접촉(대화창 공급자 메뉴로 전환만). 기록 삭제 0.
- 파일: 우리 `~/.hantool-provider-verify/hantool-provider-shapes.png` 만, 각 서비스의 일반 업로드 → macOS 열기 시트에서 선택.
  (시트 행 AXOpen 응답은 "uncertain" 이었으나 화면에서 실제 첨부 확인 후 진행, 재시도 없음)

## Claude — PASS (일반 경로)
- 패널 새로 고침 → "새 세션 - Claude". 입력칸에 남아 있던 이전 자체 시험 원문('/ 글 요점과…')을 ⌘A+Delete 로 비움(`claude-02-cleared.png`).
- "+ → 파일 업로드 또는 추가" → Claude 자체 업로드 대화상자 → "파일 선택" → 열기 시트 → 우리 PNG.
- 준비 상태(`claude-05-ready.png`): 3/5/2 썸네일 카드 + "그림의 도형을 알려줘" + 보내기 활성.
  - `type @ref`(기본, AXSelectedText)는 React 편집기에 반영 안 됨(값 그대로, 위조 입력 없음) → `--headed` 입력으로 반영.
- 보내기 AXPress 1회 → 새 대화 "그림의 도형": 사용자 게시물(우리 이미지+질문) + 답변
  "빨간 원 3개(맨 윗줄) / 파란 삼각형 5개(가운데 줄) / 초록 사각형(정사각형) 2개(맨 아랫줄), 총 10개" (`claude-06-after.png`).
- 작성 중 카드 AX 구조: 그룹 { button "hantool-provider-shapes.png", button "hantool-provider-shapes.png 삭제" }.
  이 카드 그룹은 입력칸·"파일, 커넥터 등 추가"·보내기 그룹(_r_2a_)과 같은 상위 AX 그룹의 형제이며, 보내기 버튼이 든 하위 그룹 밖에 있음.
  AX 에 image 역할은 없지만 버튼 이름이 파일명이라 `<img alt>` 가 버튼 이름으로 흡수된 형태와도 일치 → AX 만으로 DOM img0 단정 불가.

## Grok — PASS (일반 경로)
- 대화창 새 첫 화면(입력칸 빈칸, 첨부 0) → "첨부 → 파일 업로드" → 열기 시트 → 우리 PNG.
- 칩(`grok-02-attached.png`): 작은 썸네일 아이콘(도형 축소 이미지 보임) + 파일명. AX: list "대화 첨부파일" > group >
  { button "첨부파일 열기", button "이 첨부파일 제거" } — 설치본 `IMG_ROUTE.grok.items` 선택자와 같은 구조.
- `--headed` 입력 후 "제출" AXPress 1회 → 답변 "위쪽: 빨간색 원 3개 / 중간: 파란색 삼각형 5개 / 아래쪽: 초록색 사각형 2개" (`grok-04-after.png`).

## 판정 (원인 — 확정/미확정 구분)
- 두 서비스 모두 계정·이미지 인식·일반 보내기 경로 정상. 자동 경로 FAIL 은 서비스 능력 문제가 아님. 단 일반 경로는 PNG 파일 선택,
  자동 경로는 AIPageContext JPEG→base64→atob→File 주입이므로 "같은 JPEG 업로드가 된다"는 증명은 아님(정직한 불확실성 유지).
- Claude `attach-not-shown`: 설치본(미검증 2청크 제외)의 `claudeScope` 는 보내기 1개를 가진 **가장 가까운** 조상에서 멈춤.
  실제 일반 UI 에서 카드 줄이 보내기 하위 그룹 바깥 형제로 관찰됨 → 보존된 chunk2(가장 넓은 범위)의 동기와 일치.
  다만 AX 는 DOM 의 무시된 div 를 평탄화하므로 이것은 정황 증거이며 DOM 수준 확증(ci0 원시 진단 문자열)은 저장 기록에 없음.
- Claude img 필수(`claudeThumbReady`): 자동 경로는 그 단계 전에 멈췄고, 일반 UI 카드는 시각상 실제 썸네일이 있으며 AX 가 img 부재를
  증명하지 못함 → img 필수 조건의 거짓 음성 **미확정**. 수동 파일 보호 약화 금지 원칙대로 수정하지 않음.
- Grok `upload-timeout-img-hw`: 일반 UI 칩은 썸네일 img 가 실제로 로드되어 보임(img 존재·로드). 자동 경로는 img 가 있고 src https:,
  30초 동안 미완료. 즉 img0 가 아니며 준비 조건 자체의 거짓 음성 증거 없음. 원인 후보(미증명): 주입 JPEG 의 원격 미리보기 처리/로드 미완.
  추측 수정 안 함.

## 소스/패치 상태
- 소스 수정 0. AssistantWebSession.swift 작업 트리 559ca0ed194a80138f71b493860727edcbccfbf0d81042df7454e0cbb5d01a04 (이전 기록과 동일).
- claude-pending.patch 7a0a68b6c0130e006386eb08f83569ab0e8284597db51baa85de745b2945ec0b 그대로 별도 보존(작업 트리엔 포함, 설치 후보 3a6326b7… 에는 제외).
- 빌드/설치 0. 원격 전송: Claude 1회, Grok 1회(각 자체 새 대화). 재전송 0.

## 다음에 필요한 것 (코디네이터)
1. chunk2(claudeScope 최광역) 포함 여부 결정: 이번 일반 UI 배치 관찰은 지지하지만 DOM 확증은 아님. 포함 시 한 번의 최종 검토 →
   빌드/보존 설치 → 자동 복합 질문 1회에서 진단 `ct/cs/ci/cn/cb/rh/rs` 로 확증(같은 실행에서 `upload-timeout` 이 나오면 그때 카드 img 유무 기록).
2. Grok: 자동 경로 재실행 시 `img-hw` 지속 여부와 화면 칩 썸네일 표시 여부를 같이 기록해야 원인(주입 JPEG 원격 처리 vs 판정) 구분 가능.
3. Meta 자동 경로 r1 PENDING, Copilot 서버 오류, Poe 등 6개 사람 게이트 그대로.
