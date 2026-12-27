# 바로보기 향후 릴리스·업데이트 연결 확인

2026-10-11 설치본 0.7.73 기준, 읽기 전용 확인.

- 설치본 피드: https://github.com/armsone/Barobogi-MacOS/releases/latest/download/appcast.xml
- 설치본 `SUEnableAutomaticChecks`와 `SUAutomaticallyUpdate` 모두 true, 공개 서명 키 포함.
- 기존 공개 0.7.3 피드와 패키지의 크기 및 설치본 공개 키로 Ed25519 서명 확인 완료. 0.7.73 새 버전을 피드로 전달한 것은 아님.
- `scripts/package-update.sh`는 DMG와 서명 appcast를 만들며 게시하지 않는다. 공증 프로필 없이 만들었으면 공개 게시 전 공증이 필요하다.
- 새 버전 릴리스의 DMG와 appcast.xml을 GitHub v버전 자산으로 게시하고 latest로 지정해야 설치자가 새 버전을 발견할 수 있다. 이 작업만으로 홈페이지가 자동 수정되지 않는다.
- 현재 저장소에 자동 게시 workflow는 없다. 따라서 여기서 로컬 수정·설치만 하면 GitHub와 홈페이지까지 자동으로 올라가는 상태는 아니다.
- 이번 승인 범위에서는 공개 릴리스·푸시·홈페이지 변경을 하지 않는다. 이후 릴리스 요청 시 서명·공증·자산 게시·피드 갱신·홈페이지 반영·업데이트 수신 확인이 필요하다.

준비 상태 확인은 완료. 신규 게시 자동화 구현 및 실제 신규 업데이트 수신은 수행하지 않았으며 완료로 표현하지 않는다.
