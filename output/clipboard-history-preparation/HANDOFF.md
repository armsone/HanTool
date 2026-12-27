# HanTool 클립보드 히스토리 사전 기획 및 구현 규약 (HANDOFF)

> **상태**: 사전 기획(SPEC) 및 프로토타입 완료 (운영 코드 미작성, 빌드/설치 미실행)  
> **향후 적용 시점**: 대표님의 명시적 "적용" 지시가 있을 때만 실제 소스 코드 통합 착수  
> **참조 파일**: `output/clipboard-history-preparation/preview.html`, `alfred-reference.png`

---

## 1. 요구사항 대비 분석 및 규약 체계

| 구분 | 항목 | 내용 및 세부 기준 |
| :--- | :--- | :--- |
| **확정 요구사항**<br>(Confirmed Requirements) | **텍스트 & 이미지 동시 지원** | • 첫 버전부터 텍스트 및 이미지 동시 지원은 확정 요구사항 (연기 불가). RTF 및 PNG, JPEG, TIFF 등 세부 포맷 처리는 제안(proposals) 사항임. |
| | **설정 조정성** | • 보관 항목 개수 및 보관 기간을 설정 화면에서 자유롭게 조정 가능. |
| | **Alfred 외형 레퍼런스 기반 시각 시안** | • 제공된 레퍼런스 스크린샷(`alfred-reference.png`)을 바탕으로 한 시각 시안(visual draft)이며, 네이티브 코드는 미구현 상태임. HTML 프로토타입은 시각적으로 유사할 수 있으나 완벽한 1:1 재현을 증명하는 것은 아님. |
| | **단축키 규약** | • `Shift 누른 채` + `동일 Command 연속 2회 탭` (Press/Release 쌍). |
| | **안전 및 적용 시점** | • 사용자가 향후 명시적으로 적용을 지시할 때까지 프로덕션 소스 작성/빌드/설치 일체 보류. |
| **시각적 추론**<br>(Inferred Geometry) | **패널 규격 및 색상** | • 전체 창: 약 1146×846 비율, 패널 크기 약 820×580pt, 테두리 반경 R12~14.<br>• 배경색: 틸 블루그레이 `#71949f` (그라디언트 `#638692` ~ `#6c909c`), 테두리 반투명 인셋 `rgba(255,255,255,0.18)`. |
| | **상단 검색창** | • 높이 약 52pt, 장식 없는 전폭 텍스트 입력창, 폰트 26pt Light, 흰색 얇은 세로 캐럿(Caret). |
| | **좌우 분할 비율** | • 좌측 목록 50% (너비 ~410pt) : 우측 미리보기 50% (너비 ~410pt), 경계선 `rgba(0,0,0,0.1)`. |
| | **리스트 행 UI** | • 높이 38pt, 앱 아이콘(24×24, R5) + 1줄 말줄임 제목 + 우측 ⌘1~9 힌트.<br>• 선택된 행: 진한 슬레이트 블루그레이 `#496b76` 하이라이트 + 우측 단축키 자리에 `↩` 기호 표시. |
| | **우측 미리보기 UI** | • 텍스트: 포맷/줄바꿈 유지, 우측 하단 푸터에 `{N} words; {M} chars` 및 `Copied {시간}` 표시.<br>• 이미지: `contain` 비율 유지 렌더링, 우측 하단 푸터에 해상도/파일용량 및 복사 시간 표시. |
| | **제외 항목 명시** | • 스크린샷의 `All Snippets`는 레퍼런스 참조 항목일 뿐 스니펫 기능은 이번 범위 제외.<br>• 스크린샷의 `File:` 항목은 이번 범위 제외 (향후 필요 시 별도 파일 참조 기능으로 분류). |
| **제안 및 기본값**<br>(Proposals / Defaults) | **저장 개수 상한** | • 기본 텍스트 100개, 이미지 50개 (분리 한도 제안, 최소 10 ~ 최대 1000). |
| | **보관 기간** | • 기본 30일 (옵션: 7일 / 30일 / 90일 / 영구 보관). |
| | **디스크 용량 상한** | • 기본 전체 500 MB (옵션: 200 MB / 500 MB / 1 GB), 초과 시 오래된 이미지부터 순차 정리(FIFO). |
| | **단일 이미지 상한** | • 기본 100 MB (제안: 스크린샷 32.1MB 수용 위해 100MB 제안). 디코딩 메모리 상한 256 MB (제안: 압축 해제 시 메모리 폭주 방지). 전체 디코딩 전 메타데이터 사전 검사(preflight) 및 목록용 지연 썸네일(lazy thumbnails) 캐싱, 원본 바이트 보존. |
| | **클라우드 미동기화** | • 순수 로컬 영속화, CloudKit/네트워크 전송 없음. |
| **미검증 런타임**<br>(Unverified Runtime) | **글로벌 키 모니터링** | • `Shift` 유지 중 `Command` 2회 타건 시 다른 앱 단축키와의 경합 및 손쉬운 사용(Accessibility) 권한 신뢰 여부 런타임 실측 필요. |
| | **포커스 복귀 & 붙여넣기** | • 패널 닫힐 때 이전 활성 앱으로의 포커스 복귀 타이밍 및 자동 `⌘V` 전달의 신뢰성 검증 필요 (기본값은 클립보드 복사만 수행). |

---

## 2. 기존 소스 코드 분석 및 통합 지점 (Verified Line Numbers)

본 기획은 기존 소스 코드에 대한 직접 수정을 일체 진행하지 않았으며, 정확한 파일 읽기를 통해 실제 통합 지점과 제약을 확인하였습니다.

### 2.1 `Sources/BrowserDoubleTapShortcut.swift` (라인 1-270)
* **라인 6-23 (`BrowserDoubleTapModifier`):**
  * `.off`, `.command`, `.shift` 지원. 브라우저 전용으로 독립 유지되어야 함.
* **라인 146-265 (`handleFlagsChanged`):**
  * **라인 188-194 (중요 충돌 요인):**
    ```swift
    let nonTargetFlags = flags.subtracting(targetFlag)
    if !nonTargetFlags.isEmpty {
        resetGesture()
        return
    }
    ```
    * 기존 브라우저 감지기는 대상 플래그 외에 다른 플래그가 하나라도 켜져 있으면 **즉시 무효화(resetGesture)**하도록 구현되어 있습니다.
    * 따라서 `Shift`를 누른 채 `Command`를 탭하면 `nonTargetFlags`에 `.shift`가 남아 **제스처가 즉시 취소**됩니다.
    * **결론:** 기존 코드에 2줄 분기문 추가로는 처리가 불가능하며, `ClipboardDoubleTapShortcut`이라는 독립 상태 머신(또는 모디파이어 결합 인식기)으로 분리 구현해야 합니다.
* **라인 101-120:**
  * 일반 키 입력(`.keyDown`) 또는 마우스 클릭 발생 시 제스처 리셋 로직 참조 필요.

### 2.2 `Sources/AppDelegate.swift` (라이프사이클 관련 구간)
* **라인 80-150 (`applicationDidFinishLaunching`):**
  * **라인 95-111:** `OverlayPanelController` 초기화 및 연결 패턴.
  * **라인 148:** `BrowserDoubleTapShortcut.shared.start()` 호출 지점.
  * **통합 지점:** 추후 적용 시 이 위치에 `ClipboardHistoryStore.shared.start()` 및 `ClipboardHistoryShortcut.shared.start()`를 등록.
* **라인 227-243 (`applicationWillTerminate`):**
  * **통합 지점:** 앱 종료 시 `ClipboardHistoryStore.shared.stop()`, 모니터 해제 및 임시 고아 파일 정리.

### 2.3 `Sources/OverlayPanelController.swift` (라인 1-100+)
* **라인 12-52 (`OverlayPanel: NSPanel`):**
  * `canBecomeKey = true`, `canBecomeMain = false` 속성을 갖는 `nonactivatingPanel` 구현.
  * 키보드 이벤트 분기(`Space`, `Return`, `Esc`) 및 텍스트 필드 포커스 감지(`isTextInputFocused`) 구조가 검증되어 있으므로, 클립보드 히스토리 패널도 동일한 `NSPanel` 패턴을 차용 가능.

### 2.4 `build.sh` (빌드 소스 수집 구간)
* **라인 99-106:**
  ```bash
  SWIFT_SOURCES=(
    "$ROOT_DIR"/Sources/*.swift
    "$ROOT_DIR"/Sources/InputMate/*.swift
    "$ROOT_DIR"/Sources/InputMateCore/*.swift
    ...
  )
  ```
  * `Sources/` 바로 아래에 신규 `.swift` 파일(`ClipboardHistoryStore.swift`, `ClipboardHistoryPanelController.swift` 등)을 추가하면 별도의 Xcode 프로젝트/빌드 스크립트 수정 없이 `"$ROOT_DIR"/Sources/*.swift` 글로브에 의해 자동으로 발견 및 컴파일됩니다.

---

## 3. 핵심 아키텍처 및 세부 설계안 (SPEC)

### 3.1 단축키 인식기: `ClipboardDoubleTapShortcut`
* **요구 동작:**
  1. 사용자가 `Shift`를 누르고 있음 (`flags.contains(.shift)` 유지).
  2. 동일한 물리 `Command` 키 (키코드 54: 우측 Cmd, 55: 좌측 Cmd)를 0.35초 이내에 1회 탭(Down → Up).
  3. 0.35초 이내에 다시 동일 `Command` 키를 두 번째(2회째) 1회 탭(Down → Up)하여 총 2회 탭 완성.
  4. 2회 탭 완료 시 `ClipboardHistoryPanelController.shared.toggle()` 실행.
  5. macOS 전역 이벤트 모니터링은 전역 이벤트 가로채기/삼키기(swallow)가 지원되지 않으므로, 모든 보조키(Shift, Command 등)가 완전히 릴리즈(released)될 때까지 대기한 후 검색창 포커스 및 붙여넣기를 안전하게 진행.
  6. 중간에 다른 문자 키(`A~Z` 등)나 마우스 클릭, `Option`/`Control` 키가 섞이면 즉시 `idle`로 리셋.
* **독립성 보장:**
  * 환경설정의 "브라우저 더블탭 단축키"가 Command/Shift/사용 안 함 중 무엇이든 관계없이 클립보드 히스토리 단축키는 독립적으로 감지.

### 3.2 클립보드 모니터 및 저장소: `ClipboardHistoryStore`
1. **적응형 감시 (ChangeCount Polling):**
   * `NSPasteboard.general.changeCount`를 타이머(기본 0.5초 주기)로 감시.
   * 복사 누락 최소화를 위해 앱 활성화/창 전환 알림(`NSWorkspace.didActivateApplicationNotification`) 수신 시 즉시 1회 추가 폴링.
   * *주의:* macOS 시스템 제약상 100% 누락 없는 복사 보장은 불가능하므로 비동기 안전성을 우선.
2. **자체 쓰기 중복 방지 (Self-Write Dedup):**
   * 한툴 패널에서 클립보드로 데이터를 넣을 때 변경 후의 `changeCount`를 기억하여, 다음 폴링에서 이를 스스로 재수집하지 않도록 무시.
3. **내용 기반 중복 제거 (Content Dedup):**
   * 텍스트: UTF-8 SHA256 해시 비교. 최신 항목과 동일하면 새 항목을 만들지 않고 기존 항목의 `copiedAt` 타임스탬프만 갱신 후 최상단으로 이동.
   * 이미지: 용량 및 픽셀 해시(또는 MD5)로 대조.
4. **이미지 저장 및 고아 파일 관리 (Image Persistence & Cleanup):**
   * 저장 경로: `~/Library/Application Support/HanTool/ClipboardImages/`
   * 파일명: `UUID.png` 또는 `UUID.jpg`
   * 메타데이터: `~/Library/Application Support/HanTool/clipboard_history.json` (원자적 쓰기: `Data.write(to:options:.atomic)`)
   * **원자적 세대 스냅샷 (Serialized Atomic Generation Snapshots):** 메타데이터 저장은 직렬화(serialized)된 원자적 스냅샷으로 기록하며, 직전 스냅샷이 참조하는 파일 레퍼런스는 안전하게 보존.
   * **고아 파일 정리 안전 규칙:** 고아 이미지 청소는 유효한 메타데이터가 정상 로드된 이후에만 수행. 메타데이터가 손상되거나 읽기 실패 시 절대 파일을 삭제하지 않고 격리(quarantine) 보존.
   * **삭제 범위 한정:** **반드시 한툴 소유 디렉터리(`ClipboardImages`) 내부의 앱 소유 복사본(app-owned copies)만 삭제**. 사용자의 원본 파일이나 다른 폴더는 절대 건드리지 않음.
   * **클립보드 보존:** 한툴 히스토리 전체 삭제 시 시스템 클립보드(`NSPasteboard.general.clearContents()`)를 호출하지 않음.
   * **한도 강제 집행 시점 (Limits Enforcement):** (1) 앱 시작 시점, (2) 새 클립보드 항목 인입 시점, (3) 설정 변경 시점에 한도를 검사/집행하며, 설정 축소 시 사전 경고를 표시.
5. **메모리 보호 및 지연 로딩 (Memory Safety):**
   * 목록 스크롤 뷰에는 48×48 크기의 다운샘플링된 지연 로딩 썸네일(lazy thumbnails)만 캐시하며 원본 바이트 보존.
   * 단일 이미지 크기 100MB 상한(제안) 및 디코딩된 픽셀/메모리 256MB 상한(제안) 적용.
   * 대용량 이미지는 전체 디코딩 전 메타데이터 사전 검사(metadata-preflight)를 수행하여 메모리 폭주 방지 및 상한 초과 시 인입 건너뜀 처리.
   * 상세 미리보기 뷰가 활성화될 때만 디스크에서 원본 이미지를 비동기로 디코딩.
6. **프라이버시 및 보안 고려 (Privacy Exclusions):**
   * `org.nspasteboard.ConcealedType`, `com.agilebits.onepassword` 등 패스워드 매니저가 마킹한 임시/민감 클립보드 데이터는 인입 대상에서 베스트 에포트(Best-effort)로 제외.

### 3.3 히스토리 창 컨트롤러: `ClipboardHistoryPanelController`
* **창 속성:** `NSPanel(styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless])`
* **레벨:** `.floating` 또는 `.statusBar`
* **포커스 복귀 및 선택 항목 처리:**
  1. 단축키 입력 시 현재 최상단 활성 앱(Previous Application)의 `NSRunningApplication`을 기억하고 패널 표시.
  2. 사용자가 항목을 선택(`Return` 또는 `⌘1~9` 클릭)하면:
     - `NSPasteboard.general`에 해당 전체 텍스트 또는 이미지를 복사.
     - 패널을 숨김(`orderOut`).
     - 기억해둔 이전 앱을 다시 활성화(`previousApp.activate(options: .activateIgnoringOtherApps)`).
     - *자동 붙여넣기(Auto-paste):* 활성화 직후 `CGEvent`로 `⌘V`를 전송하는 기능은 앱별 호환성 및 권한 차이가 있으므로 1차 버전에서는 "클립보드 복사 후 수동 ⌘V"를 기본값으로 두고, 추후 검증 후 옵션 토글로 제공.

---

## 4. 향후 적용 시 점검 체크리스트 (Future Verification Checklist)

사용자가 추후 "적용"을 지시할 때 반드시 점검해야 할 항목:

- [ ] **텍스트/이미지 영속화 및 재실행 복원:**
  - 텍스트 및 이미지를 복사한 뒤 HanTool을 완전히 종료하고 재시작해도 이전 히스토리 및 썸네일이 정상 복원되는지 확인.
- [ ] **보관 한도 및 기간 정책 동작:**
  - 설정된 개수(예: 텍스트 100개, 이미지 50개)를 초과하거나 보관 기간이 경과했을 때 정상적으로 오래된 항목부터 제거되는지 확인.
- [ ] **대용량 이미지 메모리 방어:**
  - 100MB를 초과하거나 디코딩 256MB를 초과하는 고해상도 이미지를 복사했을 때 앱이 크래시되지 않고 인입 스킵 로그와 함께 메모리가 안정적으로 유지되는지 확인.
- [ ] **중복 복사 처리:**
  - 동일한 텍스트/이미지를 연속 복사하거나 패널에서 재복사했을 때 목록에 중복 항목이 쌓이지 않고 최신 순서로만 갱신되는지 확인.
- [ ] **단축키 충돌 및 잔여 모디파이어:**
  - `Shift`를 누른 상태에서 `Command`를 2회 탭할 때 다른 일반 단축키(`⌘C`, `⌘V`, `⇧⌘A`)와 간섭이 없는지 확인.
  - 창이 열린 뒤 `Shift` 키를 뗐을 때 다른 키 입력에 오동작이 없는지 확인.
- [ ] **손쉬운 사용 권한 거부 상태 대응:**
  - 손쉬운 사용 권한이 부여되지 않은 상태에서도 앱이 크래시되지 않고 상태 안내를 제공하는지 확인.
- [ ] **사용자 원본 데이터 보존:**
  - 히스토리 삭제/정리 작업 시 오직 `ClipboardImages` 폴더 내부의 앱 소유 파일만 삭제되며 사용자 디스크의 원본 파일은 일체 영향받지 않는지 확인.

---

## 5. 결론 및 산출물 보고

1. **작성된 산출물:**
   * `output/clipboard-history-preparation/preview.html`: 1146×846 Alfred 스크린샷 기반 시각 시안(visual draft) 인터랙티브 프로토타입 (네이티브 미구현 상태이며 시각적 유사성을 참고하기 위한 브라우저 프로토타입).
   * `output/clipboard-history-preparation/HANDOFF.md`: 본 구현 규약 문서.
2. **보존된 파일:**
   * `output/clipboard-history-preparation/alfred-reference.png` 원본 이미지 보존 완료.
3. **소스 코드 상태:**
   * 프로덕션 소스 코드(`Sources/` 등)에 대한 수정은 일체 수행하지 않았으며, 빌드/설치 또한 실행하지 않았습니다.
   * 대표님의 후속 지시("적용해")가 있을 때 본 규약에 따라 안전하게 구현에 착수할 수 있도록 정리되었습니다.
