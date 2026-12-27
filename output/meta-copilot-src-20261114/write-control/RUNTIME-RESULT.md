# write-control 빌드·보존 설치 + Copilot/Meta 실제 결과 (2026-11-14 06:0x)

## 빌드/설치 (build-stage.sh, install-stage.sh — 각 1회)
- 빌드 시 소스 3a6326b7…(변형) → 작업 트리 559ca0ed… 복원 (RESTORE_MATCH 1), BUILD_EXIT 0
- 1.33.8/202611132338 (main·확장 동일, 버전 유지), codesign --verify --deep --strict OK, Team T7B4EPLHPK
- main exe 68f83bba58f6cabd9cd1669940efa2f5c5e58cca213db716f0b5a15bd9cced22
- 확장 exe 7fa3cfa3cda142af8ec400209abac2b74e196c30a8c88da746e3c3612df0d6ab, 설치본=산출물 일치(match=1)
- 상태 메뉴 "한툴 종료"(AXPress) → PID 82850 종료 확인 → 백업 `installed-backup-1.33.8-60e7fe2a/`(앱+설정+데이터+WebKit+HTTPStorages)
  → 기존 번들 `installed-replaced-60e7fe2a.app` → /usr/bin/open 재실행 PID 86531
- 자체 log stream 86568 (PID 86531, AssistantDiag) → STOPPED. 기록 `runtime-diag.log`

## Copilot (자체 고정 화면 GATE_OK, 새 탭 + headed 주소 입력)
- "채팅으로 이동"(AXPress) → login.microsoftonline.com → 기존 "Google(으)로 계속하기" 1회 → copilot.cloud.microsoft chat=1 allow. 새 동의/OTP 없음.
- realsend.sh slash: 입력칸 30자(원문 28 + 편집기 끝 U+200B U+200C), Return 1회
- afpc: rx-ok h-parse cb-call cb-ok image sub-call **sub-ok** (composer-write-failed 재현 안 됨)
- 입력칸: 서식 프롬프트 **1벌**(중복 없음) + 우리 화면 이미지 썸네일 첨부, 보내기 활성 — 즉 게시되지 않음.
- 화면: Copilot 오류 배너 "요청을 완료할 수 없습니다. 다시 시도하려면 새로 고치세요." 사용자 게시물/이미지/AI 답변 0.
- HanTool 하단 문구 "질문과 페이지 본문·화면 이미지를 전송했습니다." → 실제로는 게시되지 않았으므로 sub-ok/문구는 사실과 다름.
- 판정: 쓰기 수정(중복 없음)은 런타임에서 확인됨. 기능(실제 답변 2031 봄 램프/한서진 계약 금요일/3·5·2) **FAIL — 미획득**.
  원인 후보(미증명): Copilot 서버가 보내기 요청 거부(서식 프롬프트+이미지 조합, 길이, 또는 계정 측 제한). 재전송하지 않음.
- 스크린샷 `copilot-after.png`. 이후 Meta 선택으로 패널이 다시 로드되어 남은 서식 입력칸은 사라짐(원격 게시 없음).

## Meta (자체 새 대화, GATE_OK)
- 입력칸 정확히 '/ 글 요점과 중요한 메일, 그림의 도형을 알려줘.' → Return 1회
- afpc: rx-ok h-parse cb-call cb-ok image sub-call **sub-unconfirmed r1 g=111111111 q=111001010** (이전과 같은 q)
- 화면: 첫 화면 그대로, 우리 게시물/이미지/답변 0 (즉시 + 20초 뒤 재확인). 새 빈 입력칸에 원문이 실제로 복원됨(화면 확인, `meta-after.png`).
  UI 문구 "[post-unconfirmed] … 입력한 원문을 입력창에 되돌렸습니다." 정직 표시.
- 판정: 보호(재획득 복원 r1) **PASS**, 기능(자동 경로 실제 게시+3결과) **FAIL — 미획득**. 자동 재전송 없음.

## Meta 일반 이미지 대조 1회 (진단, 기능 PASS 아님)
- 자동 결과 미확인 + 20초 뒤 게시물 없음 확인 → 대화창 새로 고침으로 새 빈 대화(이전 요청 재전송 없음, 복원된 원문은 버려짐)
- headed 입력 '그림의 도형을 알려줘.' → Meta 업로드 대화상자 → 찾아보기 → 파일 패널에서 우리 `hantool-provider-shapes.png` 선택
  (최근 업로드 항목은 사용하지 않음) → 이미지 미리보기 + 텍스트 유지 확인 → GATE_OK → 보내기 AXPress 1회
- Meta 답변: "빨간색 원 3개(맨 위), 파란색 삼각형 5개(가운데), 초록색 사각형 2개(맨 아래)" — 정확. `meta-control-after.png`
- 의미: Meta 계정·이미지 인식·일반 보내기 경로는 정상. 자동 경로의 차이는 클릭 뒤 입력칸 재마운트(q: 우리칸 연결 0, 이미지 카드 0)로 게시가 일어나지 않는 쪽.

## 남은 일
- Copilot: 서버 거부 원인 확인(같은 장면 기록 완료). Meta: 자동 경로 클릭 뒤 재마운트 원인. 둘 다 이번 호출에서는 소스 수정/재빌드 안 함.
