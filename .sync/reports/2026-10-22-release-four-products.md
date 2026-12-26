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
