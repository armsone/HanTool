# 바로보기 복구·후속 검증

최종 상태(2026-10-22 19:24:50 KST): 이번 요청 범위의 복구·플랫폼 반영·필수 검증과 정리를 완료했다. Windows 실제 PC 실행은 사용자 지시로 다음에 이관했다. iPhone 마지막2항목은 연결 복구 후 실기기에서 통과했다. 과거142화면 전체의 완전 동등 판정이나 공개 릴리스 완료를 뜻하지 않는다. 이 문서가 이전 17:21 보고 이후의 후속 결과를 기록한다.

## Windows 삭제 원인과 복구

빌드 중 임시 폴더 생성이 거부됐는데 기존 `cd "$(mktemp -d)"`가 실패를 숨겼다. 그 결과 정리 대상이 프로젝트 자체가 되었고 EXIT 정리 명령이 Windows 소스를 삭제했다. 의도한 기능 삭제가 아닌 빌드 정리 사고였다.

공개 0.3.0 배포 자원, 사고 전 실제 소스 읽기, 완료된 환율 패치 이력으로 0.4.0 기준을 재구축하고 이번 변경을 반영했다. 관찰된 사고 전 5,421줄이 일치했다. 독립 읽기 검토에서 원래 65경로 누락 0개, 공개 함수/요청 경로 삭제 0개, 폰트·아이콘·OCR·vendor 37자원 바이트 일치를 확인했다. 이는 복구 가능한 근거의 범위이며 원본 전체 Git 이력과 동일하다는 주장은 아니다.

두 자원 준비 스크립트의 원문/npm 재번들 recipe는 되찾지 못했다. 고정 공식 배포 ZIP과 전체·개별 해시를 확인하는 대체 스크립트로 vendor14+OCR11=25자원의 빈 폴더 복원과 변경된 기존 파일 보존을 실제 확인했다. 실행 기능의 누락 증거는 찾지 못했다. 정확 원문 미복구와 기능 복구를 구분한다.

재발 방지는 임시 경로 생성 성공·존재·위험 경로를 확인한 뒤에만 정리 등록, 양쪽 경로를 `pwd -P`로 정규화하는 방식이다. 별도 격리 폴더에서 생성 거부/프로젝트 루트 반환/빈 결과의 3조건이 모두 exit1, 확인 파일 보존이었다. 실제 제품 소스를 삭제하여 확인하지 않았다. 추가 정규화 전 격리 확인에서 발견한 별칭 우회도 기록·수리했다.

독립 검토에서 새 점진 표시의 회귀 두 건도 찾아 0.4.2에서 수정했다. 원문 복원 후 재번역 첫 문장을 외부 수정으로 오인하지 않도록 기준값을 갱신했고, 이미지 마스크/폰트 렌더 Promise가 끝난 뒤 완료 처리하며 실패 영역은 최종 응답으로 재시도한다. 실제 Windows 재현은 아래 사용자 이관 범위다.

## Windows 전달본·이관

사용자가 Windows PC가 없으며 다음 조건이 될 때 테스트 가능한 준비본까지만 요청했다. 따라서 실제 Windows OS/Chrome·Whale/서비스워커/offscreen/번역/OCR/취소/캐시 검증은 현재 필수 작업에서 제외하여 다음 PC로 이관했다.

| 전달본 | 결과 |
|---|---|
| Chrome 0.4.2 | build exit0, 23,937,220바이트, SHA256 `0fcf0f30491c3a25cca9f4279aca1b4d7da74c9db3711c1af86f7fa8c42c4c2b` |
| Whale 0.4.2 | build exit0, 23,937,209바이트, SHA256 `96f0f5ccc02c990c3679de3250d847970bfa10a38ddfadddecf220f14a10a5dd` |
| 소스 백업 | 73파일, 23,935,542바이트, SHA256 `e7e588c212943f4e7cd2607755c155c6d9f7e74a3476f2eb4f7eb5d0b932f612`; 아카이브 내부 각 파일 해시 일치 |
| 다음 확인 절차 | 실제 확장 설치, 문장 순차 표시, 다듬기 미지원, 원문·취소·재번역·캐시, OCR 렌더 종료·실패 재시도 및 합성 확인 페이지 준비 |

소스 백업은 이 문서 옆 `evidence/progressive-sync-20261022/windows-source-0.4.2-20261022-174329.tar.gz`이며 같은 이름의 manifest JSON이 있다. 다음 Windows 설치 파일은 `/Users/armsone/git/Barobogi-Win/output/`의 0.4.2 ZIP 두 개다. 수동 절차는 `/Users/armsone/git/Barobogi-Win/.sync/windows-manual-verification.md`다.

Mac IAB의 공통 엔진 진단에서 모델 준비 버튼 한 번으로 639,977,588바이트 실제 준비 이벤트만 확인했다. 사용자 이관 이후 문장 번역/OCR은 실행하지 않았다(runs=[], partialCount=0). 정상 정리 버튼에서 cache=missing, 탭 종료, 서버 종료를 확인했다. 실제 Windows 동작 통과 근거가 아니다. 진단 중 `{}` 진행 표시는 하네스 snapshot 읽기 방식만 수정했다.

## 모바일에서 새로 확보한 근거

- iOS 0.9.2(47): Device Hub 실기기에서 일반 글 캡션 3/3문장 0.5초, 이미지의 실제 Vision OCR 3영역→번역 3/3문장 0.4초, 웹 기본 결과와 Apple Intelligence 다듬는 중/이후 화면을 확인했다. 합성 UIKit 이미지만 넣었고 인식 영역이나 번역을 가짜로 만들지 않았다. 이전 보고의 OCR 미확인 문구는 실제 TextRecognizer 경로와 `BKVER ocr regions=3` 근거로 정정한다.
- iOS 이전 요청 폐기: 최신 text 뒤 늦은 이전 image 결과를 넣어도 text 유지, goHome 뒤 늦은 결과를 넣어도 none 유지가 실기기 로그에 확인됐다.
- Android 0.2.3(10), F968: 일반 글 동일 3문장, refine=false에서 기본156~269ms, 번역0.3초·총3문장 캡션. 별도 실제 다듬기 경로는 기본158~260ms, 새 다듬기3건 완료1172~1993ms·실패0, 번역0.3초·다듬기2.0초 캡션을 확인했다. 일반 글과 DEBUG의 다듬기 활성 경로를 혼동하지 않는다.
- 기존 iOS 실제 공유 큐4건 기본422~599ms, 새 다듬기4건2148~3850ms(변경2·동일2), 재사용4건 증거와 Mac 정상 Whale 문장별 표시/다듬기 사용자 확인을 재사용한다.
- 양쪽 같은 공개 합성3문장의 정상 글 경로(refine=false)를 비교했다. 엔진·플랫폼에 따른 번역/시간/화면 차이를 동일 픽셀이라고 주장하지 않는다.

최종 Android 취소·세대 폐기 결과는 아래 후속 기록을 따른다. Android F956N은 설치·일반 실행 명령 성공, Doze로 해당 기기 기능 화면 미확인이다. iPad/실시간 카메라 촬영, 별도 외부 제공사 전송, Mac Safari 점진 표시는 직접 확인하지 않았다. 이번 변경의 전체 제품/모든 화면 완전 동등 판정은 하지 않는다.

## 보존·정리와 기록

사용자 앱 데이터/원문/사진을 확인용으로 바꾸지 않았다. 이전 모바일 담당자가 `adb logcat -c`로 기기의 일시 시스템 진단 로그 버퍼를 비운 실수는 있었다. 앱 저장 데이터 삭제와 다르며 이번에는 PID로 좁혀 로그를 읽었다. 이 실수는 숨기지 않는다. 확인 입력은 공개 합성 문장/그림만 사용했다.

Windows 복구와 준비는 Codex 담당·독립 검토, 모바일 추가 확인은 요청/실제 Claude Sonnet5.5 medium, 통합은 Codex 팀장이다. Git 커밋/푸시·공개 릴리스·TestFlight·홈페이지 변경은 하지 않았다. 기존 Git/비Git 상태가 달라 새로운 검증된 커밋 동기화 기준도 만들지 않았다.

근거 문서: Windows `.sync/windows-result.md`, iOS `.sync/verification-followup-final.md`, 독립 검토 `evidence/progressive-sync-20261022/windows-independent-audit.md`, 빌드 경로 실패 근거 `evidence/progressive-sync-20261022/build-guard-negative.json`. 기존 제품 계약과 142개의 미완료 화면 행은 보존한다.

## 17:49 상태 변경

iOS 마지막 DEBUG 진단 빌드·교체 설치 후 devicectl 실행은 FBSOpenApplicationErrorDomain Locked로 거절됐다. 사용자 자리비움 지시 이후 잠금 해제 요청이나 보안 우회는 하지 않는다. 이전 성공 증거를 재사용하되 새 원문 전환/다듬기 중 취소가 통과했다고 보고하지 않는다. Android 독립 검증은 계속한다.

후속 작업자 호출 중 보고서 상대 경로를 찾느라 불필요하게 넓은 검색을 시작한 호출은 TM이 중단하고 절대 경로로 재개했다. 이후 확인된 iPhone Locked 오류의 반복 실행도 TM이 중단하고 Android 독립 작업으로 분리했다. 중단 호출은 작업 완료로 세지 않으며 사용자 자리비움 중 잠금 해제 요청·잠금 우회는 하지 않았다.

## 마지막 Android 검증·설치 상태

F968의 실제 생산 TranslationQueue에 공개3문장을 넣고 기본3/3 완료·refine=Checking에서 실제 cancel을 호출했다. 직후 running=false, refine=Idle, refCancelled=1, 8초 뒤 refApplied=0/지표 불변이었다. 이는 준비/확인 단계 취소 증거이며 생성 토큰이 출력되는 순간의 취소를 직접 관찰했다는 주장은 아니다. 홈 뒤에는 segs=0/지표0, 새1문장 입력 후 segs=1/baseApplied=1 상태가 8초 뒤에도 유지됐고 oldIdsInFreshGeneration=false였다. 실제 기기 로그와 화면의 “다듬기 취소1”/새1문장 상태를 팀장이 직접 읽고 확인했다.

최종 DEBUG 전용 AppModel/MainActivity 진단 인텐트 훅만 추가했으며 사용자 제품 동작 변경은 없다. Android0.2.3(10) assembleDebug exit0, F968 데이터 유지 install-r 성공 후 일반 재실행했다. F956에는 제품 동작이 같은 앞선0.2.3(10)이 유지되고 추가 진단 훅은 설치하지 않았다. 최신 APK는 진단 훅 때문에 앞선 f65b... APK와 바이트가 같다고 주장하지 않는다. 기존 빌드 번호만으로 서로 다른 진단 설치본을 혼동하지 않도록 이 기록을 남긴다.

진단 PNG 두 개에도 ADB 다중 화면 ASCII 경고347바이트가 PNG 앞에 붙어 있었다. 그 경고만 분리한 뒤 IHDR822x1918을 확인하고 실제 화면을 열어 검증했다. PNG 내부/픽셀은 바꾸지 않았고 Android 원본 증거 위치와 iOS 사본을 같은 정상 바이트로 맞췄다. `android-negative-capture-container-repair.json`에 경고 길이/크기/해시를 보존했다. 새 장치 캡처나 진단을 반복하지 않았다.

최종 iOS0.9.2(47) DEBUG 원문/다듬기 취소 훅도 build-cancel-ios.log의 BUILD SUCCEEDED 및 install-cancel-ios.log의 App installed를 확인했다. 그러나 다음 devicectl 실행은 Locked 오류로 차단됐다. 따라서 최신 설치본의 일반 재실행/해당2진단은 미확인이다. 앞선 일반 재실행 성공과 혼동하지 않는다. 앱 인자 없이 직접 열면 진단 훅은 실행되지 않는다. 기존 데이터는 유지했다.

## 최종 완료선 대조

| 필수 항목 | 최종 상태·근거 |
|---|---|
| Windows 사고 복구/기존 기능 경로 보존/안전 빌드 | 완료. 5,421관찰줄·65경로·37자원·독립 검토, 두 helper 동등 기능 복원, 안전 경로 격리3조건 |
| Windows0.4.2 설치 파일·백업·다음 확인 절차 | 완료. 두 브라우저 ZIP/build0, 73파일 백업·항목 해시, 수동 확인 페이지/절차 |
| 실제 Windows 설치/번역/OCR/취소/캐시 | 사용자 지시로 다음 PC에 이관. 현재 필수 미완료에 재등록하지 않음 |
| 모바일 실제 번역·다듬기·시간/캐시/해당 소비자 | 완료 범위: 공유 큐, iOS 글/실제 Vision 이미지/웹, Android 일반 글과 실제 다듬기. 기존 정상 근거 재사용 |
| 모바일 취소/이전 결과 보호 | iOS AppModel 새 요청·홈 폐기 및 Android Checking 중 취소/홈 뒤 새 세대 실제 확인 |
| iOS 원문 전환·다듬기 중 취소/최신 재실행 | 완료. 19:20 실기기 연결 복구 후 실제3번역 보존, 다듬기 중 홈 이동/이전 결과 차단/새1문장 정상 처리, 일반 재실행 확인 |
| 임시 입력·자원 정리 | iOS/Android 일반 재실행, 전용 Simulator Shutdown 복귀, Windows 소유 캐시 missing/탭·서버 종료. 사용자 원본/설정 삭제 없음 |

**남은 필수 작업: 없음.** iPhone 마지막2항목과 일반 재실행은 19:20 연결 복구 후 아래 근거로 확인했다. 추가 질문이나 새로운 업무는 만들지 않는다. Windows 실제 동작은 사용자 지정 이관 항목이다. iPad/실시간 카메라/다른 외부 제공사·F956 실제 화면·Safari 점진 표시 및 기존142화면 행은 확인하지 않은 범위를 그대로 남기며 완전 동등이라고 선언하지 않는다. 이번 검증 과정에서 추가 제품 결함은 발견하지 못했다.

## 17:58 재확인 — 실기기 연결 불가

첫 자동 목표 이어가기에서 직전 턴은 Android 실제 취소/세대 차단 증거와 최종 문서 반영을 완료한 진행 턴으로 분류했다. 남은 실기기 검증에 필요한 현재 연결을 Device Hub 읽기 전용 명령으로 재확인했다. `device info lockState`는 CoreDeviceError4016(요청 연결/전원 상태 확보 불가), `list devices`는 대상 물리 iPhone17Pro를 unavailable로 반환했다. 현재 상태를 단순히 Locked로 재확인했다고 주장하지 않는다. 잠금/실기기 접근 불가라는 동일 외부 차단이며, 설치·실행 반복이나 보안/연결 설정 변경은 하지 않았다. 두 진단은 기기 연결·잠금 해제 후 계속할 수 있다. 다른 실행 작업은 모두 종료됐고 새 시뮬레이터/모델/빌드는 시작하지 않았다.

## 시뮬레이터 대체와 19:20 실기기 연결 복구 후 최종 통과

사용자의 “실기기가 없으면 시뮬” 지시도 한 번 실행했다. 전용 Barobogi-Reference-iPhone17Pro(초기Shutdown)에만 Simulator용 Debug0.9.2(47)를 한 번 빌드/설치했다. 빌드exit0. 실제 입력 경로는 들어갔지만 현재 Simulator 환경에서 번역 언어 목록이 비어 “번역할 수 있는 언어를 찾지 못했습니다” 화면과 done=0/baseApplied=0이었다. 원문/번역 상태값만 전환된 sameTranslations=true/count=0은 성공으로 보지 않았다. 기본 번역이 없으므로 refcancel도 실행하지 않았다. FoundationModels 가용성을 따로 확인했다고 말하지 않는다. 해당 앱 종료·전용Simulator Shutdown 복귀를 실제 목록에서 확인했다. 다른 Simulator는 건드리지 않았다. 이는 현재 환경의 실제 실패이며 모든 Simulator/버전의 일반적 한계라고 확대하지 않는다.

19:19~19:20 재확인에서 물리 iPhone이 connected로 복구됐고 Device Hub lockState도 성공했다(passcodeRequired=false, unlockedSinceBoot=true). 이전 차단 상태를 그대로 가정하지 않고 이미 설치된 동일0.9.2(47)의 두 DEBUG 진입점만 한 번씩 실행했다. 추가 빌드·설치·소스 변경은 없었다.

- **원문↔번역:** 실제 done=3/baseApplied=3에서 시작했다. 정상 원문 툴바 액션 후 show=false/count3, 정상 번역 액션 후 show=true/count3, sameTranslations=true/count3이었다. 원문3문장 화면·선택된 원문 슬롯·기본 번역3/3문장0.5초 캡처를 팀장이 직접 열어 확인했다. count0의 형식상 성공과 구분한다.
- **실제 다듬기 중 홈 이동·이전 결과 차단:** beforeCancel은 refining=true/refReq3/done3/refApplied0이었다. 정상 홈 액션 직후 content=none, SwiftUI 상태 반영 뒤6초 시점 order0/done0/refining=false와 모든 지표0, content=none이었다. 이전 결과는 화면에 다시 나타나지 않았다.
- **새 세대:** 이어 실제 새1문장 입력 후3초에는 order1/done1/baseApplied1/refReq1/refUnch1이었다. 이전3문장이 섞이지 않았고 현재 문장만 정상 표시됐다. 새 문장의 실제 번역/기본1/1문장 캡처를 직접 열어 확인했다. 캡처는 새 문장 다듬기 진행 중, 이후 로그는 동일1건 완료 시점으로 서로 다른 시점이다.
- **일반 재실행:** 인자 없는 Device Hub terminate-existing/launch가 exit0, `Launched application with com.hanstree.barobogi bundle identifier.`를 확인했다. 합성 입력은 프로세스 메모리에서 정리됐고 사용자 저장 데이터 초기화는 하지 않았다.

`ios-final-original.log`와 `ios-final-refcancel.log`의 Command timeout은 의도적으로 상한40초를 둔 진단 콘솔 수집 종료다. 해당 명령exit를 앱 크래시/정상exit0라고 혼동하지 않는다. 마지막 일반 재실행은 별도exit0다. Simulator 콘솔도 완료된 진단 출력 뒤 연결 유지로 대기하여 TM이 정확히 확인한 소유 console PID만 SIGINT로 분리했다. 다른 프로세스를 이름 패턴으로 종료하지 않았다.

최종 근거: `/Users/armsone/git/Barobogi-iOS/.sync/verification-followup/evidence/ios-final-original.log`, `ios-final-original.png`, `ios-final-refcancel.log`, `ios-final-refcancel.png`, `ios-final-relaunch.log`; Simulator 근거는 같은 폴더의 sim-build.log/sim-original.log/sim-original-ui.png다. iPhone 실기기에서 성공한 마지막 근거가 앞선 잠금/Simulator 실패 뒤의 최신 판정이다.

이 목표의 필수 항목을 기존 표와 한 번 대조했다. Windows 복구/보존/안전빌드/설치파일/백업/후속PC절차, 모바일 실제 번역·다듬기·단계 지표·캐시·필수 소비자 및 취소/세대/원문 전환, 일반 실행 복귀, 임시자료 정리에 완료 근거가 있다. 사용자 이관 항목을 다시 필수 작업에 넣지 않았다. **남은 필수 작업: 없음.** 공개 릴리스·Git 커밋/푸시·전체 제품/142화면 감사는 수행 범위가 아니다.

## 종료 시점 저장소 기준

- `/Users/armsone/git/Barobogi-MacOS=644db9caf36591edcdbfa007f684724f10435ff7`
- `/Users/armsone/git/Barobogi-iOS=not a Git worktree`
- `/Users/armsone/git/Barobogi-Android=no HEAD (unborn repository)`
- `/Users/armsone/git/Barobogi-Win=not a Git worktree`

기존 dirty 변경을 보존했고 이번 작업의 커밋/푸시는 하지 않았다. 따라서 위 기존HEAD를 이번 변경 전체를 대표하는 새 검증 기준으로 등록하지 않는다.
