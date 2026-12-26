# 바로보기 네 제품 릴리즈 결과 — 2026-10-22 (고정 Build-Number 202610221930)

버전 근거: 점진 번역·원화 환산 등 사용자 가시 기능 묶음이라 4제품 모두 minor 1회 증가(major 없음). 독립 소스 리뷰 `independent-review.json` pass(source fingerprint 31fd406e…, 현재 소스 해시 535행 불일치 0) 확인 후 게시.

| 제품 | 이전 → 신규 | 내부 빌드 | 게시 결과 |
|---|---|---|---|
| Mac | 0.8.7 (공개 최신 v0.7.97) → **0.9.0** | CFBundleVersion 202610221930 | 완료 |
| iOS/iPad | 0.9.2(47) → **0.10.0(48)** | 표시 202610221930(본체+사진 확장) | TestFlight 업로드·그룹·알림·심사 제출 완료, 승인/링크는 후속 인계 |
| Android | 0.2.3(10) → **0.3.0 (424530)** | Build-Number 202610221930 | GitHub 게시 완료(최초 공개), 사이트 반영은 미배포 |
| Windows | 0.4.2 → **0.5.0** | Build-Number 202610221930 | 시험판 게시 완료(실기기 미확인) |

## Mac 0.9.0
- 빌드/서명: scripts/package-update.sh, Developer ID Application (T7B4EPLHPK), hardened runtime+timestamp, 기존 notarytool 프로필 사용 → 공증 Accepted(제출 3696c33d-29aa-4155-b556-4ae0f22ce5fc), DMG staple·spctl "Notarized Developer ID". 도우미 SMTBrowserHost·Safari appex 식별자/팀 일치, Chromium/Safari manifest version 0.9.0.
- 설치: 실행 중이던 0.8.7 정상 종료(백업 `/tmp/barobogi-release-20261022/backup-installed/Barobogi-0.8.7.app`), `/Applications/Barobogi.app` 교체, 0.9.0 재실행(PID 확인), 사용자 데이터 폴더 보존, 확장 폴더 0.9.0으로 갱신, 네이티브 호스트 manifest가 새 도우미 경로를 가리킴. Chrome/Whale 확장에서의 실제 연결 클릭 시험은 하지 않음.
- Git: 커밋 `6dd2cd3`(main) 푸시 `644db9c..6dd2cd3`. 이번 기능 파일 31개만 포함, 기존 미추적 문서/.sync/output/Sources/- 등은 제외·보존.
- GitHub: v0.9.0(latest) 자산 Barobogi-0.9.0.dmg(29,452,835 B, SHA256 d36ec103…95c1be), appcast.xml, release.json(helper 생성, build 포함). 다운로드 해시 일치, latest appcast 0.9.0 확인, stapler validate OK.
## iOS 0.10.0(48)
- Release archive/export: `/Users/armsone/git/Barobogi-iOS/Release/0.10.0/`, 본체 com.hanstree.barobogi + PhotoTranslation 모두 0.10.0(48)/202610221930, Release 바이너리에 BKVER 진단 문자열 0(#if DEBUG 제외 확인). IPA Barobogi-iOS-0.10.0.ipa 12,362,699 B SHA256 e4cc9b73…ee1a2.
- 업로드: 기존 ASC API 키 참조(CCMB-iOS/scripts/testflight.py 변형 + altool) → UPLOAD SUCCEEDED. 앱 ID 6821620772, 빌드 ID 852aacfe-336c-4a27-a75b-357aaad554a5, VALID, Public Beta 그룹 5defbc60-7f43-467e-8055-e0c68e81fb15 추가(내부 그룹/테스터 변경 없음), 한국어 What to Test 저장, autoNotifyEnabled=true, Beta App Review 제출. 관측 상태: betaTestingState WAITING_FOR_REVIEW / externalBuildState WAITING_FOR_BETA_REVIEW / internal READY_FOR_BETA_TESTING.
- 후속 인계(별도 확인 담당): 빌드 48 처리·외부 심사 승인·공개 링크 https://testflight.apple.com/join/98v2mG4q 참여 가능 여부 확인. 승인/링크는 내가 확인하지 않았고 사이트에 TestFlight 0.10.0 사용 가능이라고 게시하지 않음.
- 실기기 BK_iPhone17pro: 아카이브 앱을 devicectl로 데이터 유지 교체 설치, 설치 앱 버전 0.10.0(48) 확인. 이후 단 1회 실행 시도가 기기 잠금(FBSOpenApplicationErrorDomain Locked)으로 거절되어 실행·재실행은 미확인(재시도/잠금 우회 없음).
- 백업: 비Git → Release/0.10.0/Barobogi-iOS-0.10.0-source.zip(48,342,283 B, SHA256 38c93e06…f3d7). Git 커밋이라고 표현하지 않음.
## Android 0.3.0 (versionCode 424530)
- 빌드: assembleRelease(소스 변경 없음) → zipalign → apksigner. 기존 release signingConfig가 없고 형제 Android 제품과 설치된 기기가 모두 `~/.android/debug.keystore` 서명이라 같은 인증서(SHA-256 837bd274…9b0f)로 서명(새 키 생성 없음, 조용한 대체 아님: 설치 연속성 목적). aapt2 badging에 debuggable 없음, 설치 후 flags에 DEBUGGABLE 없음. v2/v3 서명 검증 OK.
- 설치: F968(192.168.0.181:35171), F956(192.168.0.166:38039) 순차 `install -r` 성공(데이터 보존), 둘 다 0.3.0/424530 확인, 앱 실행·PID 확인(F956은 Doze 이력으로 기능 화면 미확인, 두 폰 기능 동등 주장 없음).
- 게시: 요청대로 TM 결정에 따라 기존 저장소가 없어 공개 release 전용 저장소 armsone/Barobogi-Android 생성(README만, 소스·키·백업 ZIP 비공개). android-v0.3.0 자산 Barobogi-Android-0.3.0.apk(656,535,923 B, SHA256 7706c29d…43fc), release.json(helper, versionCode·build 포함). 본문에 Android-Version-Code / Build-Number 별도 줄. 다운로드 크기·해시 일치.
- 백업: Git unborn·원격 없음 → `/Users/armsone/git/Barobogi-Android/.sync/release-0.3.0/Barobogi-Android-0.3.0-source.zip`(9,748,881 B, SHA256 afeebef5…ce26). Git 커밋 주장 없음.
## Windows 0.5.0
- scripts/build.sh(가드 불변) 정상 종료, Chrome ZIP 23,937,217 B fb1d8c87…99bb, Whale ZIP 23,937,205 B d9691475…17fe, ZIP 내부 manifest 버전 확인.
- 게시: armsone/Hanstree.com windows-v0.5.0 **시험판(prerelease, latest 아님)**, ZIP 2개 + release.json(두 key, build 202610221930; build.sh 기본 출력에 build가 없어 helper로 재생성해 교체). 다운로드 해시 일치. 노트에 Windows 실기기 미확인과 AI 다듬기 미지원 명시. 실제 Windows 실행 검증이라고 주장하지 않음.
- 백업: Barobogi-Win/.sync/release-0.5.0/Barobogi-Win-0.5.0-source.zip(23,961,141 B, SHA256 5f179592…d75ed). 비Git.
## 사이트
- 자동 반영 확인: https://hanstree.com/api/releases 가 Mac v0.9.0(build 202610221930), Windows windows-v0.5.0 두 key를 이미 반환(재배포 없이 자동). Mac/Windows data.ts·fallbackUrl 미수정.
- Android는 신규 플랫폼 등록이 필요해 NasFinder.com 변경: releases.ts(key Barobogi-Android, tag android-v, apk 패턴), androidReleases.ts, AndroidReleaseTracker.tsx(바로보기 아이콘 매핑), data.ts(바로보기 Android 플랫폼 카드). `npm run build` 성공, 커밋 `1f42497` → github main 푸시 완료.
- **미완료: Sites 운영 배포.** `sites` 원격은 `could not read Username`(인증 필요). 기존 배포는 Codex 전용 site-workflow 도구가 단기 인증값을 stdin으로 전달하는 방식인데 이 환경에는 그 도구가 없고, 인증정보 요청/저장/우회를 하지 않았다. 따라서 hanstree.com에는 아직 Android 카드/`/api/releases?app=Barobogi-Android`가 없음(현재 404). 같은 커밋 1f42497을 TM이 공식 도구로 Sites에 푸시·배포해야 함.
- TestFlight 사이트 표시는 변경하지 않음(기존 0.8.12 안내 유지, 새 빌드를 이용 가능이라 게시하지 않음).

## 남은 항목 / 인계
1. (TM) Sites 배포 후 hanstree.com/apps/barobogi 에서 Android 카드와 /api/releases?app=Barobogi-Android 확인.
2. (별도 확인 담당) TestFlight 0.10.0(48) 처리·심사 승인·공개 링크 확인.
3. iPhone 잠금 해제 후 0.10.0 일반 실행 확인(선택, 사용자 기기).
4. 미해결 외부 확인: Windows 실기기, Mac 확장 실제 브라우저 연결 클릭은 미실행.
로그: /tmp/barobogi-release-20261022/logs/ (mac-package, win-build, ios-archive/export/upload/device-install/launch, android-build/install, site-build).



# TM 최종 통합 확인

홈페이지 인증 실패는 정식 Sites 단기 인증을 메모리/stdin으로 전달해 복구했다. 기존 공개 접근을 유지했고 동일 커밋 1f4249790c95306d6f04cb5e0f5db490c41692e2을 Sites 519로 게시했다. deployment appgdep_6ad9ef81d5808191863d46062ee0f69c = succeeded(2026-10-22 20:13 KST). 운영 hanstree.com/apps/barobogi 에 Android 카드가 있으며 다운로드 영역에 Mac 0.9.0, Android 0.3.0, Windows 두 타깃 0.5.0 / 공통 빌드 202610221930이 표시됐다. Android 공개 API의 versionCode424530·APK크기656535923·SHA2567706c29d6929a2379b6cc5d6714485371dac5f8376e787f24fdc6a2c5f4f43fc도 공개 릴리즈와 일치한다. 홈페이지 4파일19행 추가의 독립 검토 pass.

자동화 curl HEAD 다운로드 경로는 홈페이지의 기존 bot 차단 정책으로403이다. 이를 보안 우회하거나 공개 서비스 장애로 처리하지 않았다. 일반 브라우저 운영 페이지/API/최신 다운로드 링크와 릴리즈 담당자의 실제 파일 다운로드·해시 검증을 구분해 보존한다.

TestFlight 빌드48 제출 후 상태와 공개 링크는 별도 확인 담당이 직접 한 번 확인했다. 현재 waitingForReview이며 기존 초대 페이지는 유효하지만 새0.10.0(48)의 외부 제공은 미확인이다. 이전 공개0.8.12 표시를 새빌드 제공으로 바꾸지 않았다. Windows 실기기 확인은 사용자의 명시 이관 범위다. 아이폰0.10.0 설치는 완료했으나 잠금으로 정상 실행은 미확인이다. Mac 새 확장의 실제 브라우저 클릭은 이번 릴리즈에서 별도로 하지 않았다.

공개/심사 후속 미확인을 문제없음으로 간주하지 않고, 채팅 보관 조건은 아직 충족했다고 판단하지 않는다. Apple 심사 후 새48 제공 확인 및 채팅 보관이 남는다. 자동화는 만들지 않았다.



# TestFlight 후속 공개 상태 확인

확인 시각: 2026-10-22 20:14:35 KST — Codex 후속 확인 담당. TestFlight Public Beta 스킬을 적용했다. 소스·인증정보 조회/수정, 테스트·기기 실행·추가 위임·자동화는 수행하지 않았다.

**현재: 바로보기48은 외부 베타 심사 대기, 기존 공개 초대 링크는 유효. 새0.10.0(48)의 외부 테스터 제공은 미확인이다.**

대상 식별: appID6821620772, buildID852aacfe-336c-4a27-a75b-357aaad554a5, 버전0.10.0(48), 기존 Public Beta 그룹5defbc60-7f43-467e-8055-e0c68e81fb15. ID는 TM 인계값이며 공개 endpoint가 buildID/groupID를 노출해 독립 대조한 것은 아니다.

| 구분 | 이번 직접 읽은 결과 | 판정 경계 |
|---|---|---|
| 공개 집계 API | https://hanstree.com/api/testflight-builds HTTP200. checkedAt2026-10-22T11:13:41.412Z(20:13:41 KST), source=app-store-connect. slug=barobogi/appName=바로보기/build=48/publicBetaState=waitingForReview/inviteAvailable=true | build48 업로드 메타데이터가 있고 심사 대기 상태임을 확인. 별도 processingState 필드와 beta-group 관계는 이 공개 응답에 없음 |
| 처리/업로드 메타 | uploadedAt2026-10-22T03:48:15-07:00(19:48:15 KST), expiresAt2027-01-20T02:48:15-08:00(2027-01-20 19:48:15 KST) | 업로드/만료 정보이며 외부 심사 승인·48설치 가능 증거가 아님 |
| Apple 초대 링크 | https://testflight.apple.com/join/98v2mG4q HTTP200, 최종URL동일, title=Join the 바로보기 beta - TestFlight - Apple. 정상 바로보기 초대 랜딩 | 올바른 앱 초대 링크 도달만 확인. 테스터 가입/설치하지 않았고 이 페이지로 특정48제공을 확인하지 못함 |
| 외부 심사 | waitingForReview | approved로 바뀌었다고 추정하지 않음 |
| 새48 공개 제공 | 미확인 | inviteAvailable=true와 정상 랜딩은 새48공개 제공과 다름 |

TM의20:03관찰과 같은 상태다. 웹 open 도구가 두 URL 모두 URL not accessible 오류를 반환해, 읽기 전용 HTTPS로 실제 응답을 확인했다. 도구 오류를 공개 서비스 장애로 오표기하지 않는다. 공개 초대 페이지는 정적 안내/캐시가 있어 build별 승인 근거로 확대하지 않는다.

근거: `/tmp/barobogi-release-20261022/testflight-followup-public-read.json`(이번 공개 응답의 바로보기 행과HTTP사실만 보존). 별도 App Store Connect/TestFlight 전용 읽기 연결 도구는 현재 노출된 전체도구 기능탐색에서 찾지 못했다. 소유자의 기존 업로드·Public Beta추가·알림·제출 증거를 이 공개 조회가 대신하지 않는다.

재개 조건: Apple 심사 결과 변경을 받거나 다음 허용된 후속 확인 때, 동일build48의 외부심사 승인과 그룹/제공 상태를 읽는다. 실제 초대 참여/새빌드 제공을 확인하기 전까지 홈페이지/최종보고에 새48이 공개 제공된다고 쓰지 않는다. 무한 대기·반복 폴링·자동화는 만들지 않았다.

이번 한 번의 후속 확인 및 인계 기록: 완료. 남은 외부 사건/미확인: Apple 외부심사 결과 및 새0.10.0(48)실제 공개 제공.



# Android 홈페이지 등록 독립 읽기 검토

확인: 2026-10-22 20:17 KST — Codex. 대상 HEAD `1f4249790c95306d6f04cb5e0f5db490c41692e2` 및 직전 커밋 대비 지정4파일/19행 추가만 확인했다. 앱535파일 검토를 재실행하지 않았고 테스트/lint/build/제품수정/배포/추가위임도 하지 않았다.

**판정: pass. 이번 변경에서 확정한 문제는 없다.**

- `app/androidReleases.ts`: 기존 Android목록에 바로보기/Barobogi-Android만 추가.
- `app/components/AndroidReleaseTracker.tsx`: Barobogi-Android→barobogi슬러그와 초기 unavailable placeholder만 추가. 실제 공개상태는 기존 API응답을 따른다.
- `app/releases.ts`: DownloadKey와 RELEASE_DOWNLOADS에 Barobogi-Android를 추가. 기존 armsone소유 GitHub조회 경로의 repo=Barobogi-Android, tagPattern=android-v, APK패턴=Barobogi-Android-버전.apk. fallback은 정확히 `https://github.com/armsone/Barobogi-Android/releases/download/android-v0.3.0/Barobogi-Android-0.3.0.apk`이며 요청한 태그/파일과 일치한다.
- `app/data.ts`: 기존 바로보기 플랫폼목록에 Android카드만 추가. releaseDownloadPath(Barobogi-Android)와 연결되며 Android8.0+/휴대전화·태블릿/GoogleTV미지원/최초언어모델안내를 명시했다. 기존 Mac/Windows/TestFlight카드·설명·링크는 삭제/수정하지 않았다. 기존 TestFlight0.8.12제공안내도 그대로이며 새0.10.0(48)의 승인/제공을 주장하는 추가는 없다.
- 19행 추가에는 인증정보/토큰/개인정보/비공개 소스/로컬경로/소스백업게시가 없다. 공개 제품명·저장소·바이너리다운로드 정보만 포함한다.

운영 Sites519배포success, 카드/API/다운로드0.3.0·Build202610221930/versionCode424530 및 공개APK해시 일치는 TM이 이미 직접 확인한 근거를 재사용한다. 이 검토자가 다시 운영조회/다운로드하거나 배포를 실행한 것으로 표현하지 않는다.

이 제한된 소스검토의 남은 필수 작업: 없음.


# 20:20 KST 목표 후속 대조

직전 목표 턴은 Sites 운영 게시와 공개 버전 표시 확인을 실제 완료한 progress였다. 동일 릴리즈 후속으로 기존 Claude Sonnet5.5 medium 담당에게 iPhone 실행의 단일 남은 단계를 위임했다. 담당자는 lockState 조회 exit1을 보고했고 실행은 하지 않았다. exit1의 의미와 원시 출력이 확정되지 않아 이를 정상적인 최신 잠금 조회 성공으로 간주하지 않는다. 기존 실제 앱 launch의 Locked 오류가 해소됐다는 근거는 없으며 새0.10.0(48) 정상 실행은 계속 미확인이다. 소스/버전/서명/설치물 변경·재빌드·재설치·추가 테스트·자동화는 없었다.

완료 대조: 독립 앱535소스 gate pass 및 홈페이지4파일 gate pass; 네 제품 최종 빌드·서명/패키지; Mac·Android 실제 설치/실행; iPhone 실제 설치; Mac/Android/Windows 공개 자산·metadata·다운로드 해시; 승인된 Mac Gitpush 및 비Git3제품 소스ZIP; iOS 업로드/PublicBeta/안내/알림/심사제출; 홈페이지커밋/푸시/Sites519/운영카드·공개API는 기존 직접 근거로 완료. Windows 실기기 실행은 사용자 명시 제외. 남은 미확인: iPhone 최종앱 정상 실행(잠금 오류 해소 근거 없음), Apple 외부심사 결과/새48 제공. 채팅 보관 조건은 아직 충족하지 않았다. 같은 외부 조건의 재조회나 심사 제출을 반복하지 않는다.


# 20:21 KST 외부 차단 최종 대조

직전 후속 목표 턴은 실행되지 않은 iPhone의 잠금조회 exit1 진단만 추가했으며, 완료 조건을 전진시키지 못한 no progress로 분류한다. 이번 턴에서 일반 IAB로 공개 App Store Connect 집계 API를 직접 읽었다: checkedAt2026-10-22T11:21:19.801Z, sourceapp-store-connect, slugbarobogi, build48, publicBetaStatewaitingForReview, inviteAvailabletrue. 새48 제공이 확인된 것으로 확대하지 않는다. 자체 생성 임시탭은 닫았다.

동일 외부 대기 조건은 20:18 최초 종료 및20:20·20:21 후속 목표 턴의 세 번 연속 유지됐다. Apple 심사결과 또는 사용자 기기 상태의 외부 변화 없이는 남은 공개확인·iPhone실행·보관을 완료할 수 없다. 목표를 blocked로 기록하고 반복 조회·재설치·재제출·자동화 없이 중지한다. 릴리즈 공개/심사 제출/홈페이지 완료 범위를 철회하지 않으며, 전체 목표 완료나 채팅 보관으로 표현하지 않는다.


# 20:25 KST 사용자 잠금 해제 후 최종 완료

사용자가 직접 iPhone 잠금을 풀었고, Apple 심사는 대기로 남겨두고 실행 확인 후 보관하라고 명시했다. 이 최신 지시로 이전 Apple심사 후 보관 대기는 해제한다. 기존 Claude Sonnet5.5 medium 릴리즈 담당이 동일 설치본을 한 번 실행했다. TM이 원시 devicectl JSON/출력/exit 파일을 직접 확인했다: launch outcome success, exit0, activatedWhenStartedtrue, bundlecom.hanstree.barobogi, PID1055. 이어 process 조회 success/exit0에 동일 설치경로·PID1055가 존재하며, 앱별 metadata 조회 success/exit0에서 현재 설치version0.10.0·bundleVersion48을 확인했다. UI 화면 캡처나 전체기능 재검증을 했다는 의미는 아니다. 소스/빌드/서명/설치물 변경이나 재설치는 없었다. 원시 근거 /tmp/barobogi-release-20261022/logs/ios-unlocked-launch* 및 ios-unlocked-launch-result.md.

최종 요구 대조: 독립 소스검토·네 제품 빌드/서명/패키징·가능대상 데이터유지 설치와 실행·Git/비Git백업·Mac/Android/Windows 공개 및 실제파일/metadata해시·iOS 업로드/PublicBeta/안내/알림/심사제출·홈페이지 Sites519 및운영버전/연결 모두 기존근거와 최종iPhone실행근거로 충족한다. Windows 실기기 확인은 사용자 명시 이관이다. Apple 심사 승인과 새빌드 외부 제공은 미확인/대기로 유지하며, 사용자 최신 지시로 완료/보관 차단 조건에서 제외한다. Apple 심사를 승인으로 표현하지 않고 재조회·재제출·자동화를 만들지 않는다. 필수 구현/릴리즈/기기 실행 작업은 남지 않았다. 채팅 보관은 root가 공식 도구 응답으로 별도 확정한다.
