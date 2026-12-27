# Meta/Copilot 진단 빌드 1회 + 결정적 관찰 2건 체크포인트 (2026-11-14, 중단 지점)

## 소스 (작업 트리, 미커밋)
- AssistantWebSession.swift: 6d5cf941… → c5e8cbed… (델타 `diag-aws.patch`, Claude 미빌드 블록 2개 그대로)
- AIService.swift: 3d039642… → 9bc47393… (델타 `diag-aiservice.patch`)
- GlobalAssistantDock.swift: 0762d06a… 변경 없음
- 빌드 변형: e6c794b7… + 같은 델타 = `AssistantWebSession.swift.build-without-claude-pending.diag` 4b14cc8e…
  (작업 트리와 차이 = claude-pending 내용만, 이전 variant-vs-worktree.diff와 동일 확인)
- 검사: swiftc -parse OK(3개), 내장 JS jsc checkSyntax OK(작업 트리·변형본; 검사기가 오류 검출하는 것 확인)

## 변경 분류
진단(고정 코드만, 질문/본문/URL/이미지/토큰 없음, NSLog "[HttpsDown]" 기존 채널):
- afpc `<kind>` : rx-drop g=<epoch,world,main,webView,origin,nonce,docToken 비트>(가드 실패 + t=pageContext일 때만),
  rx-doc, rx-refused pagecontext-*, rx-ok, h-drop e0/1, h-stale, h-raw, h-parse, h-toggle, h-<거절코드>,
  cb-call, cb-ok text|image, cb-fail, cb-stale, sub-call, sub-ok, sub-fail <code>. 문서당 48줄 상한(hello에서 재설정).
- afnav (Copilot 카탈로그 서비스일 때만): id, idm, delegate 클래스, wv main|popup, navigationType, targetFrame
  main|sub|nil, scheme, host, chat-host 일치, 분기(allow|cancel-external|cancel-scheme|cancel-nourl|popup|popup-limit). 40줄 상한.
수정:
- pc-stale: 요청을 seen 처리하고, 현재 문서가 있으면 cancelPageContext(페이지가 DOC·소유 요청 확인, 입력칸 쓰기 없음)로 대기 잠금 해제.
- Lexical 원문 복원: restoreRaw 만 exact 플래그 → 정확 원문 먼저, 불일치 시 기존 norm 쓰기로 fallback(touchGen/live 확인 후).
  프롬프트 쓰기 경로는 그대로 norm. 런타임 미검증(이번 관찰에서 복원 경로 미실행).

## 빌드/설치
- swap→build.sh→trap 복원: BUILD_EXIT 0, 빌드 시 소스 4b14cc8e…, 복원 c5e8cbed… 일치 (`build-run.log`)
- 1.33.8 / 202611132338 (main·Safari 확장 동일), codesign --verify --deep --strict OK, Team T7B4EPLHPK
- main exe f2e89b195ae313d626fbefed7723bba45b1c5f10a2d2f6ba68925cf2804810ca
- 확장 exe 807013ca0f54c61ad88eb511ba188261c743db16482731631bdae511b2770456
- 상태 메뉴 "한툴 종료" → PID 73687 약 2초 내 종료 → 백업(`installed-backup-1.33.8-db95d7d1/`: 앱 db95d7d1… + 설정/데이터/WebKit 로그인 저장소)
  → 설치(기존 번들은 `installed-replaced-db95d7d1.app`) → 재실행 PID 77231, 실행 중 바이너리 f2e89b19… 확인

## 진단 채널 한계 (관찰)
- 이 macOS에서 NSLog 내용이 통합 로그에 `(Foundation) <private>` 로 가려짐. stderr는 /dev/null.
  → afpc/afnav **내용은 읽지 못함**, 시각·개수만 관찰. 개인정보 로그 설정 변경은 권한 밖이라 하지 않음.

## 관찰 1: Meta 새 대화, 픽스처 GATE_OK, 실제 headed 입력 + Return 1회
- 질문: '/ 글 요점과 중요한 메일, 그림의 도형을 알려줘.' (입력칸에 정확히 입력됨 확인)
- 도크 상태: "질문과 페이지 본문·화면 이미지를 전송했습니다." (.accepted 성공 경로)
- 네이티브(가려진) NSLog 6건: 03:49:14.096 / .097 / .097 / .802 / .802 / .836
  → 성공 경로 6단계(rx-ok, h-parse, cb-call | cb-ok image, sub-call | sub-ok)와 개수·간격 일치(내용 미확인, 추정)
- JS 수동 캡처 진단: pc=ipsk (가로챔 → post 성공 → 네이티브 submit 수신 → submitPageContextNow ok, btn.click 실행)
- 실제 화면(AX + 스크린샷, 2회): Meta는 여전히 "무엇을 도와드릴까요?" 첫 화면, 보낸 메시지·이미지·답변 없음,
  입력칸 비어 있음('\n'), 보내기 버튼 disabled, 첨부 없음(ak=none).
- 판정: **FAIL**. receive→callback→submit→send click 은 모두 도달. 끊긴 곳은 btn.click 이후 Meta 쪽 전송/표시.
  sub-call→sub-ok 34ms(글 쓰기 + 이미지 업로드 대기 + 버튼 대기 포함 경로로는 비정상적으로 짧음).
  성공 판정이 "클릭함"에서 끝나고 실제 메시지 게시를 확인하지 않음 → 화면엔 성공, 실제론 미전송, 원문(픽스처)도 사라짐.
  원인 미확정(추측 수정 안 함).

## 관찰 2: Copilot AI 창 "채팅으로 이동" 1회
- headed 물리 클릭 2회는 도구가 입력 지점 검증 실패로 거부(입력 미발생, 탭/창 변화 없음 확인). 접근성 press 1회로 실행.
- 결과: AI 창은 로그인 첫 화면 그대로, 메인 브라우저에 새 탭 "채팅 | Microsoft Copilot" 생성·선택, 그 탭 현재 호스트 copilot.cloud.microsoft.
  새 NSWindow 없음. 클릭 순간 가려진 NSLog 정확히 1건(03:53:25.001).
- 판정: 분기 = decidePolicyFor linkActivated → cancel + onOpenExternalURL (유일한 메인 탭 경로, 팝업 아님).
  isServiceChatHost 가 참이었다면 allow 로 창 안 이동했어야 하므로, 첫 요청 호스트 ≠ 정확히 copilot.cloud.microsoft
  이거나 서비스 ID ≠ copilot. 카탈로그 ID는 정적으로 "copilot"(AIService.swift 97행).
  **첫 요청 scheme+host 와 idm 값은 로그 비공개 처리로 직접 관찰 못 함.** 메인 탭 최종 호스트로 첫 호스트를 추정하지 않음.
- 로그인/동의/질문 진행 없음.

## 정리 상태
- 픽스처 탭(http://127.0.0.1:8766/provider-check.html)과 메인 Copilot 탭은 열린 채 둠. 서버 PID 45064 유지.
- 사용자 리더 탭은 이동시키지 않음. 자체 log stream 종료.
