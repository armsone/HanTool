# RUNTIME-ENTER (2026-11-14, 설치본 1.33.8 PID 86531 유지, 창 w-19994, 소스·빌드·설치 변경 없음)

## A. Copilot — Enter 안 보냄. 이전 AXPress가 실제 사이트 오류로 끝난 것을 새로 확인
- 새 스냅숏(s1m7d2mn3dzvu3): 선택 탭 "HanTool provider verification", 주소 http://127.0.0.1:8766/provider-check.html (게이트 OK)
- 입력칸(m365-chat-editor-target-element, focused) 값 '그림의 도형을 알려줘.'+U+200B U+200C, 첨부 'hantool-provider-shapes.png' 1개, 보내기 활성
- **새로 확인된 것**: 입력칸 위 role=alert
  "요청을 완료할 수 없습니다. 다시 시도하려면 새로 고치세요." + 버튼 "새로 고침", "업로드 메시지 해제" (enter-copilot-1.png)
  - cmp-copilot-8.png(AXPress 후 20초)에는 이 배너가 없었음. 그 뒤 HanTool 쪽 조작은 없었으므로 배너는 20초가 지난 뒤 나타난 것.
  - 지난 기록 "오류 없음"은 20초 시점에만 맞음. 최종 결과는 **사이트 오류**이고, 게시물·답변은 없음.
  - 이 문구는 자동 경로 오류와 **같음**. 수동(파일 선택기 + 사람 입력 + AXPress) 경로에서도 같은 오류가 났으므로,
    Copilot 오류는 HanTool 자동 입력 방식에만 있는 문제로 볼 근거가 없음.
    배너 버튼 이름이 "업로드 메시지 해제"여서 첨부 업로드와 관련된 오류로 보임. 서버 쪽 실제 원인(장애·할당량·이미지 정책)은 unknown.
- headed 보내기 가드가 거부한 정확한 이유(cmp 기록): ACTION_FAILED "Physical input target could not be proven at the final input point", physical_delivery_started=false.
  agent-desktop가 물리 입력 대상을 확인하지 못해 거부한 것이고, 사이트와는 관계없음. 우회하지 않음.
- **Enter 보내지 않음**. 이유: 사이트가 오류 상태이고 "새로 고침 후 재시도"를 요구함. 같은 질문+이미지를 Enter로 다시 보내면 같은 요청을 반복하게 되고, 결과도 이미 사이트 오류로 확정됨.
  Enter·보내기·새로 고침을 반복하지 않음. 새 대화 복합 질문도 보내지 않음(수동 3/5/2 성공이 증명되지 않았으므로 조건 미충족).

## B. Meta — 첨부 진행 표시 관찰: 사용할 수 있는 준비 표시 없음 → 미확인, 이 갈래 중단
- Copilot에서 Meta AI로 비서 메뉴 AXPress → 새 빈 대화. 전에 수동으로 성공했던 메시지는 화면에 없음(기록 열람 안 함).
- '첨부 파일 추가' → '클릭하여 찾아보거나…' → 열기 시트(위치 .hantool-provider-verify) → 'hantool-provider-shapes.png' 행 AXOpen
  (도구 응답은 delivery_uncertain이었지만 다음 관찰에서 첨부 확인됨). 전송 0회.
- t1(첨부 뒤 약 2–5초, enter-meta-snap-t1.json / enter-meta-1.png)과 t2(t1 + 10초, enter-meta-snap-t2.json / enter-meta-2.png)가 같음:
  textfield 하위 group > image 'hantool-provider-shapes.png' + button 'Remove image', '첨부 파일 추가', '보내기'(disabled 없음).
  두 시점 모두 Meta 영역에 progress 계열 role, busy, '업로드' 문구, disabled 상태가 없음.
- 판정: AX에서 확인할 수 있는 업로드 진행·완료 표시는 **없음**. 첫 관찰부터 이미 '준비 완료'와 같은 상태로 보임.
  그래서 서버 업로드 완료 시점은 **unconfirmed**. 이전 제안(blob 변경 대기)은 관찰된 근거가 없어 **채택하지 않음**.
  자동/수동의 실제 차이는 여전히 unknown(RUNTIME-COMPARE B의 1–4 차이는 그대로). 가설로 코드를 고치거나 빌드하지 않음.
- 남은 상태: Meta 입력칸에 우리 PNG 1개가 미전송으로 남음(텍스트 없음). Copilot 미전송 상태는 Meta로 전환하면서 패널에서 사라짐(원격 게시 없음).

## 유지
- ChatGPT·Gemini·Perplexity PASS는 그대로 재사용. Claude·Grok은 미해결, 사람 확인이 필요한 게이트 6개는 그대로 유지.
- 사용자 탭·파일·기록 안 건드림. 원격 삭제 없음. OSAscript/AppleScript/AX 값 설정 사용 안 함.
