# HTD 네이티브 버튼 대비 수정 보고

## 증상
라이트/프라이데이 테마에서 `.bordered` 버튼과 `Menu`(툴바 다운로드, 홈 탭 추가, 시작 설정, 분류 추가/즐겨찾기 추가, 공유 메뉴)의 bezel이 진한 회색/갈색으로 칠해지고 글자가 읽기 어려움.

## 원인(소스 근거)
`HTD/Sources/HttpsDown/Appearance.swift`의 `byungkiThemed`가 모든 창 루트에 `.foregroundStyle(palette.textColor, palette.mutedColor)`(2단계 계층 스타일)를 적용했습니다. macOS 네이티브 bordered bezel은 상속된 계층 foreground의 secondary 단계로 채움을 계산하므로, secondary가 `muted`로 고정되어 bezel이 muted 색으로 칠해졌습니다.
- 라이트 muted `#666860` → 진한 회색
- 프라이데이 muted `#725b45` → 진한 갈색

관측된 두 색과 일치합니다. 이 상속은 `byungkiThemed`를 쓰는 모든 뷰(BrowserView, BrowserHomeView, 시트 등)에 퍼지므로 개별 버튼이 아니라 루트를 고쳤습니다. `preferredColorScheme`은 이미 적용되어 있어 주소창/타이틀바 문제는 해결된 상태입니다.

## 수정
`Appearance.swift` `byungkiThemed` 한 줄만 변경:
`.foregroundStyle(palette.textColor, palette.mutedColor)` → `.foregroundColor(palette.textColor)` (+ 이유 주석 3줄)

- primary 텍스트 색은 팔레트 `text` 그대로 유지.
- secondary 단계는 더 이상 `muted`로 고정되지 않고, 이미 `preferredColorScheme`이 맞춘 colorScheme의 시스템 secondary로 돌아가 bezel이 시스템 기본 밝기(라이트/다크별)로 그려집니다.
- 팔레트, 레이아웃, 핸들러, 버튼 스타일은 변경 없음. 개별 버튼 파일(BrowserView/BrowserHomeView)은 수정하지 않았습니다.

## 영향/주의
- 영향 범위: `byungkiThemed`를 쓰는 전체 창. 명시적 `.foregroundColor(palette...)` 지정 텍스트는 그대로.
- `.secondary`를 쓰는 텍스트(BrowserView 33곳 등)는 이전 `muted` 대신 시스템 secondary 색을 씁니다. 약간의 톤 차이는 가능하나 colorScheme과 일치해 가독성은 유지될 것으로 예상합니다. (실행 검증은 하지 않음)
- 만약 재설치 후에도 bezel이 어둡다면 2차 대안은 `.bordered` 사용처에 `palette.surface2`/`border2` 기반 house 버튼 스타일을 도입하는 것입니다(`BKProminentButtonStyle` 패턴).

## 검증 상태
빌드/테스트/실행 미수행(지시에 따름). TM이 영향 범위 재빌드/설치 후 라이트·프라이데이·자비스·울트론에서 위 6개 컨트롤을 확인해야 합니다.
