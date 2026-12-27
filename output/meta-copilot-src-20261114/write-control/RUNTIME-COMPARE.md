# RUNTIME-COMPARE (2026-11-14, 설치본 1.33.8/202611132338 PID 86531, 소스·빌드·설치 변경 없음)

## A. Copilot — 일반 수동 경로 대조: UI 가드에 막혀 미완료
- 게이트: 자체 탭 "HanTool provider verification" 선택, URL http://127.0.0.1:8766/provider-check.html (전송 직전 재확인 OK)
- 비서 메뉴 Meta AI → Microsoft Copilot(AXPress) → 랜딩 "채팅으로 이동"(AXPress) → 로그인 상태 새 빈 대화(인증·동의 단계 없음)
- "+"(AX 미노출, headed 좌표 1356,757) → "이미지 및 파일 업로드" → 파일 패널(.hantool-provider-verify) → `hantool-provider-shapes.png` 행 선택 → Open
- 입력칸: 자체 PNG 썸네일 1개(제거 버튼 이름 "첨부 파일 제거 hantool-provider-shapes.png") + headed 입력 '그림의 도형을 알려줘.' 1벌(끝 U+200B U+200C, 이전과 같음)
- 보내기 1차: `--headed click` → ACTION_FAILED "Physical input target could not be proven at the final input point", physical_delivery_started=false
- 앱 1회 재동기화(창/PID/탭 재확인, 새 ref) 후 보내기 AXPress 1회 → 20초 뒤 화면: 입력칸 텍스트+이미지 그대로, 게시물 0, 답변 0, 오류 배너 없음
- 판정: **실제 전송 없음(no send)**. 사이트 오류도 실제 답변도 아님. 수동 경로가 끝나지 않아 수동-자동 차이는 **미확인(unknown)**.
  이전 자동 경로의 "요청을 완료할 수 없습니다" 원인도 **unknown** (서비스 장애/할당량으로 단정하지 않음).
- 남은 상태: Copilot 패널 입력칸에 우리 질문+우리 PNG가 미전송 상태로 남아 있음(원격 게시 없음). 추가 클릭·새로 고침·재전송 안 함.
- 스크린샷: cmp-copilot-1..8.png (6=첨부 후, 7=가드 거부 후, 8=AXPress 후)

## B. Meta — 소스 비교만(이번 호출 신규 전송 0)
정상 성공(meta-control-after.png) = 사람 입력 → 파일 선택기로 우리 PNG → 미리보기 확인 후 몇 초 뒤 보내기 AXPress.
자동 경로(submitPageContextNow, AssistantWebSession.swift:2733–2880)와 실제 차이:
1. 텍스트 쓰기: writeLexicalEditor(2086) = 전체 선택 후 `execCommand('insertText')` 한 번. 수동 = 키 입력. 읽기값은 둘 다 일치(pre 9비트 111111111).
2. 이미지: attachPageImage(2652) = `new File(…jpg)`를 DataTransfer로 숨은 input에 넣고 합성 `change` 발생. 수동 = 파일 선택기의 실제 change.
3. 준비 판정: imgPending(2621) = 썸네일 img 로드(blob: 미리보기면 곧바로 완료) + aria-busy/progressbar 없음 + 보내기 활성. Meta 서버 업로드 완료 신호는 확인하지 않음.
   수동은 첨부 뒤 수 초가 지난 후 클릭.
4. 클릭: `btn.click()`(2851, DOM 합성 click, pointerdown/up 없음). 수동 = AXPress.
5. 결과 q=111001010: 문서·주소 동일, 클릭 뒤 입력 없음, **우리 편집기 분리 + 새 빈 편집기 + 우리 이미지 카드 사라짐**, 게시물 없음.
   → Meta가 클릭을 받아 입력칸을 비우고 재마운트했으므로 "클릭이 무시됨"은 아님. 제출 내용(이미지 업로드 상태 또는 Lexical 상태)이 받아들여지지 않은 쪽과 맞음.
- 원인: **unknown** (위 3번 업로드 미완료 시점 클릭이 가장 유력한 후보이나 증명 안 됨. isTrusted나 프레임워크 원인으로 단정하지 않음).
- 코디네이터용 최소 수정 제안 1개(미적용): Meta 경로에서만, 이미지 준비 후 클릭 전에 썸네일 src가 blob:에서 바뀌거나
  Meta 카드의 업로드 완료 표시가 나타날 때까지 기다리게 하고, 그동안 카드·보내기 상태가 일정 시간 바뀌지 않는지 확인. 기존 pre/q 가드와 재전송 금지는 그대로 둠.
  검증은 새 자체 대화에서 자체 요청 1회로만(같은 불확실 요청 재실행 안 함).

## 지키는 것
- 소스·빌드·설치·Git·계정·보안 변경 없음. 사용자 탭·리더·파일·로그인 그대로. 원격 대화 삭제 없음. 서버 45064 유지. log stream 새로 시작 안 함.
- Claude/Grok, 사람 6명 게이트: 미완료 유지.
