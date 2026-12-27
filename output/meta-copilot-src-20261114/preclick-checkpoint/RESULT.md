# preclick 빌드·설치 + Copilot/Meta 실제 관찰 (2026-11-14 05:0x)

## 빌드/설치 (build-stage.sh, install-stage.sh)
- BUILD_EXIT 0, 빌드 시 소스 d9c375b9…, 작업 트리 복원 11948180… (RESTORE_MATCH 1)
- 1.33.8/202611132338 (main·확장 동일, 버전 유지), codesign --verify --deep --strict OK, Team T7B4EPLHPK
- main exe 60e7fe2a28f0748e1a9605efd3c0a167702b9bdc0c14ed1747ac89ef6d39b9a8, 확장 exe c80615e0606de0ded0fa2c3ec8bd7ce377f4cc3e0102e3151b10ff3714c546d9, 설치본=산출물 일치
- 상태 메뉴 "한툴 종료"(AXPress) → PID 79739 종료 확인 → 백업 `installed-backup-1.33.8-633c7a71/`(앱+설정+데이터+WebKit) → 기존 번들 `installed-replaced-633c7a71.app` → /usr/bin/open 재실행 PID 82850
- 자체 log stream 82929 (PID 82850, AssistantDiag) → 종료. 기록 `runtime-diag.log`

## Copilot
- "채팅으로 이동": headed 2회 입력 지점 검증 거부(물리 입력 미발생) → AXPress 1회.
- afnav: m365.cloud.microsoft t=0 **r=allow**(이전 cancel-external) → login.microsoftonline.com → (기존 "Google로 계속하기" 1회, 기존 세션) → copilot.cloud.microsoft chat=1 allow. 새 메인 탭·창 없음, 패널 안 채팅 편집기 표시.
- 1차 질문: sub-fail first-use-confirmation (원문 입력칸 유지). 화면에 확인 창 없었음.
- 우리 PNG 수동 첨부(NSOpenPanel, CLI) → "시작하기 전에…" 이미지 고지 → "확인 후 계속" → 우리 첨부 제거.
- 2차(같은 원문, Return 1회): sub-fail composer-write-failed. 입력칸에 서식 프롬프트("[참고 자료: …")가 남음, 첨부 없음, 게시 없음.
  UI 문구는 "입력한 내용은 그대로 두었습니다"였으나 실제 입력칸은 원문이 아니라 서식 프롬프트(정직성 불일치 관찰).
- 결과 3/5/2: 미획득.

## Meta (자체 새 대화, GATE_OK)
- 입력칸 정확히 '/ 글 요점과 중요한 메일, 그림의 도형을 알려줘.' → Return 1회
- afpc: rx-ok, h-parse, cb-call, cb-ok image, sub-call, **sub-unconfirmed r0 g=111111111 q=111001010**
- g 전부 1(텍스트 전체 일치·우리 이미지 ready·버튼 활성·새 입력 없음·생성 중 아님) → 클릭됨
- q: 이동 없음1 같은문서1 클릭후입력없음1 우리입력칸연결**0** 현재입력칸=우리것**0** 주소1 우리칸비었/우리텍스트**0** 다른현재칸비어있음1 이미지카드**0**
  → 클릭 후 우리 입력칸이 분리되고 새 빈 입력칸으로 교체(재마운트로 보임), 이미지 카드 사라짐, 같은 주소.
- 화면(AX+스크린샷 meta-after.png, ~1분 후 재확인): 첫 화면 그대로, 사용자 메시지·이미지·답변 없음, 입력칸 빈('\n'), 보내기 disabled.
- 원문 복원: 실패(r0, UI "원문 복원을 확인하지 못했습니다" 정직 표시).
- 후속 수동 Send: 준비 상태(텍스트·이미지)가 이미 사라져 같은 내용 비교 불가 → 하지 않음. 늦은 게시 여부는 관찰 시점까지 없음, 이후 unknown.
