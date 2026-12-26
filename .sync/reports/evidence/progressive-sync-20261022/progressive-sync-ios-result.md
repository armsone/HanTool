# iOS 0.9.2 (47) 결과 — 2026-10-22

## 상태 구분
- 소스: 반영·컴파일 확인
- 실기기 런타임: 텍스트 결과 경로의 기본 번역 스트리밍만 관측
- 시각(육안) 확인: 하지 않음. 카메라·웹·이미지 화면 동작은 관측하지 않았으므로 확인했다고 주장하지 않음.

## 변경 파일
- Barobogi/TranslationQueue.swift
  - `session.translations(from:)`(배치 전체가 끝나야 반환) -> `session.translate(batch:)` AsyncSequence. 배치는 그대로 한 번에 보내고, 문장이 끝나는 대로 `apply(.done)` 후 곧바로 다듬기 큐에 올림.
  - `TranslationMetrics` 추가(개수·ms만, 원문·번역문·주소 없음). 기본 번역과 다듬기 시간을 분리, 시작 전 단계는 nil(가짜 0.0 없음).
  - 다듬기 상태 개수: 요청 / 새로 적용 / 변경 없음 / 캐시 재사용 / 실패 / 취소.
  - `Logger`(os, 개수·ms) 이벤트: base first/last applied, refine first applied.
- Barobogi/WebBrowserView.swift: 기존 번역 시트 상태 줄(`translationSheetStatusLine`)에 `metrics.summary` 한 줄 추가(줄바꿈 허용, 새 컨트롤 없음).
- Barobogi.xcodeproj/project.pbxproj: 0.9.1(46) -> 0.9.2(47), 앱·PhotoTranslation 확장 Debug/Release 8곳. 배포 대상 iOS 18 유지.
- 변경 전 백업: /tmp/barobogi-sync-20261022/pre-0.9.2-Barobogi, pre-0.9.2.pbxproj

## 소비자 인벤토리
TranslationQueue를 공유: CameraScreen, ImageResultView, TextResultView, WebBrowserView(.translating), ResultTranslation(외부 제공사). 모두 같은 `run()`을 쓰므로 스트리밍이 일괄 적용됨. Apple Intelligence 다듬기는 기존대로 웹 화면에서만 켜짐(refinementEnabled). iOS 26.4+ lowLatency 명시는 0.9.1에서 이미 반영, 변경 없음.

## 명령/종료코드
- devicectl list devices: 00008150-001E342C3C87801C BK_iPhone17pro available(paired) 확인
- xcodebuild Debug iphoneos (-derivedDataPath /private/tmp/Barobogi-DerivedData): 진단 빌드 exit=0, 최종 빌드 exit=0
- devicectl install: 진단 exit=0, 최종 exit=0(제거 없이 교체, 사용자 데이터 유지)
- 진단 launch(--console -BKProgDiag): 내가 건 60초 timeout으로 124(관측 목적 달성 후 종료)
- 최종 launch exit=0, 기기 앱 목록 0.9.2 (47)
- 테스트 스위트·Git·릴리스 없음

## 런타임 증거 (임시 진단 빌드, 합성 공개 영어 12문단, 일반 TextResultView 큐 경유)
- base first applied ms=466 (배치 12)
- 문장 1..12 순차 반영 로그, base last applied ms=803 count=12
- 즉 첫 문장 반영이 마지막 문장보다 337ms 먼저. 진단 코드(TEMPDIAG, 시작 인자)는 제거했고 grep 0건, 최종 빌드에 없음.

## 한계
- 다듬기(Apple Intelligence) 첫 적용 이벤트는 웹 화면 입력이 필요해 실행하지 못함: refine first applied 런타임 증거 없음. 단 소스상 기본 번역 반영 후에만 큐에 올라가므로 순서는 보장.
- 카메라·웹·이미지 화면의 육안 확인, 스크린샷 없음. 이미지 결과는 영역 단위 패치라 문장 단위로 갱신(전체 레이아웃 부분 렌더 안전 문제 없음).
- 디버그 구성. TestFlight/릴리스 없음. Android 141개 사전 행은 증명 없이 닫지 않음.


## 16:42 Codex 인계 후 실제 다듬기 확인
Claude 공유 단기 한도100% 소진(잔여0,16:31 조회)을 확인했고, 사용자의 명시적 Codex 후속 지시에 따라 이어서 진행했다.
- 같은 실기기·프로덕션 TranslationQueue와 .translating modifier를 사용하는 임시 진단 화면, 공개 합성4문장으로 실제 Apple 번역/다듬기를 실행했다.
- 기본 번역 개별 반영422/467/517/599ms. 다듬기 완료2148/2767/3328/3850ms, 변경2·변경없음2·실패0. 재요청4개는 캐시4·신규요청0. 원문/번역문/URL은 기록하지 않았다.
- 증거: /tmp/barobogi-sync-20261022/launch-refine-probe.log. 화면을 실제 눈으로 관찰한 증거가 아니라 생산 큐의 반영 로그다. 웹 DOM·카메라·사진 소비자별 육안 확인은 미확인이다.
- 지원불가/실패 캐시/건너뜀 상태가 성공·변경없음으로 오해되지 않도록 refineUnavailable/refineSkipped 카운터 및 상태 문구를 보완했다. 기존 기능·지원 범위는 유지했다.
- 임시 BarobogiApp.swift 진단 분기는 백업과 바이트 단위 일치하게 복원했다. 정상 최종 빌드 build-final-codex.log BUILD SUCCEEDED exit0, Device Hub 교체 설치 exit0, 정상 인자 없는 앱 재실행 exit0. 버전0.9.2(47) 유지.
- Device Hub 실기기 화면 녹화는 현재 기기 미지원 오류1001. 첫 LCD 캡처는 iPhone Mirroring 점유 잠금화면, 두 번째 무선 디스플레이 캡처는 검은 화면이어서 UI 근거에서 제외했다. 작업 중 실행된 iPhone Mirroring은 종료했다.
- 앞 절의 '다듬기 미실행' 한계는 위 후속 실측으로 대체하되, 시각 확인 미완료는 그대로 유지한다.


## 최종 표시 동기화
RootView.swift 기존 결과 도구막대 바로 위에 같은 queue.metrics.summary 캡션을 추가하여 글·사진 결과에도 번역 시간·문장 수가 보이게 했다. WebBrowserView 기존 상세 상태도 유지한다. ios-build-footer-final.log BUILD SUCCEEDED exit0, Device Hub 교체 설치와 일반 재실행 exit0, 설치0.9.2(47). 기존 홈 화면 실제 캡처 확보. 새 결과 캡션의 실제 화면 캡처는 미확인이다. 진단 분기는 정상 App.swift에 남아 있지 않다.
