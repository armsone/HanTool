# RELEASE FREEZE — HanTool 1.33.9 / 202611142152 (2026-11-14, 격리 후보 + 너비 기준선 + 시작 페이지 21 hunk, 빌드 전)

FREEZE_MARKER: HANTOOL-1.33.9-202611142152 CANDIDATE_TREE=05014d2bd839c752ddd6470094a7e1650097ce9c CANDIDATE_PATCH_SHA256=16467508f47db769f591e8a7fb2047e3c315000e5d947ebe9c44b2f73bb5c4d2 STATUS=PUBLISHED(v1.33.9, review PASS matched)

이전 후보 b72ea852…(31파일 전체), 3a2e23b5…(13파일, 너비 제거), d0ac2fff…(14파일, 시작 페이지 미포함)는 모두 무효.

## 후보 정의
- 기준: HEAD 97b96cd312f2d7e88835605783b8d9aec3a93462 (codex/hantool-launch = origin). 직전 공개 태그 v1.30.2 = 27a9f5f.
- 격리 작업 트리: /private/tmp/hantool-1.33.9-release (git worktree, 자체 인덱스, detached HEAD=97b96cd). 작업 트리 = 인덱스(미스테이지 0).
  원본 작업 트리·인덱스 무변경.
- 후보 트리 05014d2b… = 그 worktree 인덱스 write-tree. 패치: `release-candidate-isolated.patch` (sha256 16467508…, 18 files, +2693/−228).
- 범위 = HEAD + 이번 대화 승인 범위(페이지 본문/목록/로컬 마스킹 OCR 텍스트 브리지·공용 비서·/ // 접두 모드·오류 복원·안전,
  ChatGPT/Copilot 짧은 표시, 지속 사용량 서랍, 메뉴 막대 숫자 스타일, 버전) + 1.33.6 완료·승인된 AI 패널 너비 기준선
  + 루트 승인(RELEASE-REVIEW.md) 시작 페이지 분리 21 hunk(현재 사용자 설정 보존용).

## 시작 페이지 21 hunk (이번 단계, 루트 승인 A)
- BrowserPreferences.swift 6 / AppModel.swift 4 / LoginWindow.swift 3 / BrowserHomeView.swift 5 = 원본 작업 트리의 해당 파일 diff 전부
  → 후보 blob이 원본과 동일(b2b396b, 0537f74, a605092, 23b7208).
- GlobalAssistantDock.swift `newTab(explicitURL: true)` 2 hunk → 후보 blob 7faeab2 = 원본 동일.
- BrowserView.swift `newTab(explicitURL: true)` 1 hunk → c2bb24e (원본과의 차이는 제외된 `model.activate()` 1줄뿐).
- 사용자 URL 값은 읽지 않음. 새 API는 모두 기본 인자(`explicitURL: false`, `target: .newWindow`)라 HEAD 버전 호출부와 호환, 추가 컴파일 수정 없음.
- 저장 형식: 기존 startPageMode/customHomeURL = 새 창, newTabStartPageMode/newTabCustomHomeURL 추가(없으면 새 창 값 복사). 필드 손실 없음.

## 너비 기준선(유지)
- AIService.swift (cea7068), HanaPanel.swift (a1b3ffc), HTDHostExport.swift (e067871): 원본 blob 동일.
- GlobalAssistantDock.swift AttachedWindowWidthProbe 블록 포함(원본 동일 blob).
- BrowserView.swift headerHeight 44 유지.

## 후보 파일 안에서 계속 제외(원본 작업 트리에 그대로 보존)
- AssistantWebSession.swift: Claude 미검증 2블록(`release-aws-exclusion.diff`). 후보 blob 18cc830.
- BrowserView.swift `model.activate()`(탭 변경 시).
- HierarchicalSidebarView.swift 대규모 변경(후보는 SidebarUsageView 연결 +2줄만).
- 원본 Views.swift·QueueActions.swift의 `newTab(explicitURL: true)` 호출(21 hunk 밖, 컴파일 의존 없음) — HEAD 동작 유지.
- 그 밖의 파일 전체 제외: ClipboardHistory*, ClipboardPasteCoordinator, MailWindowCoordinator, QueueActions, BrowserTabStrip(신규),
  UnifiedNavigation, Views, SAWView, AppDelegate, SettingsView.
- Info.plist 차이는 NSAppTransportSecurity 키 위치뿐(값 동일).
- 커밋·DMG 모두 제외: docs/*.html, PRODUCT-SPEC-*.md, TRANSLATION-REVIEW-*.md, FX-*, .paused-work/, .sync/, output/, `Sources/-`,
  write-control/exa-key-*.sh(개인 키 보조).

## 후보 blob (git diff --cached --raw HEAD)
80ed445 BrowserModule/Sources/AIPageContext.swift (원본 동일)
cea7068 BrowserModule/Sources/AIService.swift (원본 동일)
0537f74 BrowserModule/Sources/AppModel.swift (원본 동일)
18cc830 BrowserModule/Sources/AssistantWebSession.swift (Claude 2블록 제외 변형)
23b7208 BrowserModule/Sources/BrowserHomeView.swift (원본 동일)
b2b396b BrowserModule/Sources/BrowserPreferences.swift (원본 동일)
c2bb24e BrowserModule/Sources/BrowserView.swift (model.activate 제외)
7faeab2 BrowserModule/Sources/GlobalAssistantDock.swift (원본 동일)
e067871 BrowserModule/Sources/HTDHostExport.swift (원본 동일)
a1b3ffc BrowserModule/Sources/HanaPanel.swift (원본 동일)
77a4013 BrowserModule/Sources/HierarchicalSidebarView.swift
a605092 BrowserModule/Sources/LoginWindow.swift (원본 동일)
eeb5825 BrowserModule/Sources/SidebarUsageView.swift (신규, 원본 동일)
c209efa CCMBModule/CCMBController.swift (원본 동일, 숫자 스타일 포함)
7f43c85 Info.plist
42e7dc8 SafariExtension/Info.plist (원본 동일)
fcf52e8 Sources/CCMBIntegration.swift
f473cf0 Sources/UnifiedBrowser.swift

## 버전·바이너리
- 1.33.9 / 202611142152 유지. 설치된 PID 2869 바이너리는 31파일 작업 트리 빌드라 이 후보와 다름 → DMG로 쓰지 않음.
- 최종 빌드 1회는 이 격리 트리에서만. 산출물을 설치·확인 후 재빌드 없이 DMG로 포장.

## 결과 (2026-11-14, RELEASE-REVIEW.md PASS 일치 후)
- 빌드(격리 트리, build-stage.sh): BUILD_EXIT 0, 빌드 전후 트리 05014d2b, main 95fbc363…, ext c4978e98…, Team T7B4EPLHPK, timestamp.
- 설치: 상태 메뉴 "한툴 종료" → PID 2869 종료 → 백업 installed-backup-1.33.9-33c2542a → 설치본=산출물 → 재실행 PID 6845.
  Exa 개인 API 키 사용 중(SecureField 비어 있음), 시작 페이지 모드 2개 보존.
- 커밋 80e7921309e9ccc48bda025abc175081aebe4d4b (트리 05014d2b, 부모 97b96cd), 브랜치 codex/hantool-1.33.9-release, 태그 v1.33.9.
- 공개: https://github.com/armsone/HanTool/releases/tag/v1.33.9 (latest). 공증 Accepted ecd8a8d4…, staple OK.
  HanTool-1.33.9.dmg 145394727 / ee6d8d4c8e6dcf32d634a330ad389ec8c4679e650ad3e281b436e405f8cb855e,
  appcast.xml 887 / 08485162…, release.json 377 / b2408b2e….
- 공개 다운로드 1회 해시 일치, DMG 안 앱 main/ext 해시 일치. hanstree.com /api/releases = v1.33.9 같은 파일·sha·빌드.

## 사전 비밀 문자열 확인
- 추가 줄: 로컬 사용자 경로·계정·이메일·키/토큰·비밀번호 리터럴 패턴 0건(시작 페이지 hunk는 설정 필드·UI 문구만).

## 검토 요청 범위(1회, 좁게)
(1) 후보 = 승인 범위 + 너비 기준선 + 시작 페이지 21 hunk, 그 외 제외가 맞는지, (2) 공개 소스에 비밀·개인 자료 없음,
(3) 스타일 수정이 값·계정 매핑 불변, (4) 시작 페이지 저장 필드 보존(손실 없음). 이전 보안/AFPC/TEXTOCR 검토 재사용.
