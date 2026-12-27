# TEXTOCR 결과 (2026-11-14 07:04 KST)
- 빌드: 변형 AWS 3a6326b7 + AIPageContext 2824caf5 + Dock 2e808f8f, BUILD_EXIT 0, RESTORE_MATCH 1 (AWS 559ca0ed)
- 설치: 상태 메뉴 "한툴 종료" → PID 86531 종료 확인 → 백업 installed-backup-1.33.8-68f83bba / 이전 번들 installed-replaced-68f83bba.app
  → 1.33.8/202611132338, main d5799bb1…b17f, ext 9fd2804a…b6f3 (match=1), codesign strict OK, Team T7B4EPLHPK, NEW_PID 92353
- 픽스처: 그림 픽셀에만 있는 값 MP-8997 / 14:45 (HTML 0회), 이미지 hantool-provider-notice.png sha 2758d6f0…; 원본 HTML은 provider-check.html.shapes-archive
- 질문: '/ 글 요점과 중요한 메일, 그림 안에 적힌 안내를 알려줘.' 서비스별 1회

| 서비스 | 기사 | 메일 | OCR | 이미지 |
|---|---|---|---|---|
| Grok | 2031 봄 태양광 램프 | 한서진 [중요] 계약서 금요일 오전 | 출입 코드 MP-8997, 집합 시각 14:45 | 없음 |
| Perplexity | 동일 | 동일 | 출입 코드: MP-8997, 집합 시각: 14:45 | 없음 |
| Gemini | 동일 | 동일 | 출입 코드: MP-8997, 집합 시각: 14:45 | 없음("질문과 페이지 본문을 전송했습니다.") |
| Claude | 동일 | 동일(마감 경과 가능성 주의) | "출입 코드는 MP-8997, 집합 시각은 14:45" | 없음(동일 문구) |
| Meta | 동일 | 동일 | 14:45 답변, 코드는 모델이 "보안 코드라 옮기지 않음"(정책 거절, 기술 실패 아님) | 없음(동일 문구) |
| ChatGPT | 미시도 — 입력칸에 이전 이미지 경로 실험의 미전송 초안(자체 프롬프트 "그림의 도형", 첨부 가능성) 잔존, 첨부물 동반 전송 위험으로 손대지 않음 |
| Copilot | 미시도 — 패널이 "Microsoft Copilot \| 로그인" 랜딩. 기존 "채팅으로 이동→Google 계속" 절차 필요, 마감 내 미수행 |

## 추가 결과 (07:06–07:08 KST)
- ChatGPT: 제공자 전환 후 네이티브 "질문…" 팝오버에 질문 입력(값 확인)→return. 입력칸은 이전 초안(질문 "그림의 도형") 그대로, 전송·응답 미관찰 → **실패(이전 초안 잔존이 원인, 새 채팅 버튼 미발견)**. 초안 삭제·전송 안 함.
- Copilot: "채팅으로 이동"→"Google(으)로 계속하기"(캐시 로그인, 새 동의/OTP 없음)→페이지 "채팅 \| Microsoft Copilot" 도달. 네이티브 질문 팝오버(질문 잔존 확인)→return 1회. "Copilot에 메시지 보내기" 편집기 값 "\n"(비어 있음), 게시글·답변 미관찰 → **미전송**. 반복 안 함.
- 정리: textocr-cleanup.sh로 PID 45064(Python -I -m http.server 8766 --directory ~/.hantool-provider-verify) 신원 확인 후 TERM 전송. 픽스처 탭 컨텍스트 메뉴 "탭 닫기" → 남은 탭 "(4) 놀이터" selected(탐색 안 함). 앱/설정/로그인/원격 대화 무변경. 디스크 잔존: ~/.hantool-provider-verify 픽스처 파일, 이 스크립트. 비서 패널 제공자는 현재 Microsoft Copilot(Meta로 미복원).
