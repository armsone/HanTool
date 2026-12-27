# HTD 네이티브 테마 순환 수정 보고

## 근본 원인
`ThemeChoice.next`가 `allCases` 순서(auto, light, friday, jarvis, ultron)를 그대로 순환해서, `auto`에서 첫 짧은 클릭 시 `light`가 되기는 하지만 `ultron` 다음에 `auto`로 돌아가 순환이 명시적 light → friday → jarvis → ultron → light 순서를 따르지 않았습니다.

## 변경 파일
- `HTD/Sources/HttpsDown/Appearance.swift` (`ThemeChoice.next`만 수정)

## 변경 내용
`next`를 명시적 switch로 교체했습니다.
- auto → light (첫 짧은 클릭)
- light → friday → jarvis → ultron → light

`allCases`, 메뉴(`for c in ThemeChoice.allCases`), 저장값(rawValue, `fromStored`)은 변경하지 않았습니다. `next` 호출처(`cycle()`, 접근성 라벨, 클릭 핸들러)는 시그니처가 같아 그대로 동작합니다.

## 편집 영역 무결성 및 범위
- switch가 5개 case를 모두 다룹니다(`.auto, .ultron` 합침). 컴파일상 exhaustive입니다.
- Hana/web, InputMate, 다른 파일은 건드리지 않았습니다.

## 실행 증거
없음. 빌드, 테스트, 실행은 하지 않았고 소스 읽기와 grep으로만 확인했습니다. 빌드와 설치는 TM이 진행합니다.
