# 옛 선별 보존소(23.10GB) 이후의 자료 위치와 복구 방법 (2026-12-25 기준)

6개 `.git/selected-preservation-20261224/` 보관소는 2026-12-24 23:51 다른 작업이 삭제해 지금은 없습니다.
따라서 옛 `keep.py restore`(과거 전체 작업본 재생성)는 쓸 수 없고, 아래 남은 자료에서 필요한 것만 꺼냅니다.
기존 파일 위에 덮어쓰지 말고 새 빈 폴더에 꺼내세요.

`PD` = `~/Library/Application Support/Hanstree/PreservedData`

| 자료 | 위치 | 꺼내는 방법 |
|---|---|---|
| 원본 12개, 휴대폰 초안 출력 2개, 시험 렌더 27개 | `PD/Media/NasFinder-Android` | 파일 복사 |
| 중복이라 지운 영상 42개 | HanClip 앱 데이터 | `plan3.json` 의 `media[].path`(옛 위치) → `media[].basis`(앱 원본) |
| 설정·앱 자료 | `PD/HanTool/installed-backup-*`, `restore-backup-bad-*` | 파일 복사 |
| 브라우저 설정·로그인 저장소 등 | `PD/HanTool/BrowserData.tar` (웹 캐시·다운로드 조각 제거됨) | `tar -xpf BrowserData.tar -C <새 빈 폴더>` |
| HanTool 작업 미디어 | `PD/Media/HanTool` | 파일 복사 |
| 비공개 소스·기록 | `PD/Protected`, 비공개 GitHub `armsone/Project-Source-History` | 저장소를 새 폴더에 clone |
| 가린 줄이 있는 32개 파일 | `PD/Protected/PrivateFields.json` (비밀값 포함, 외부 전송 금지) | 항목의 `object` blob 을 읽어 `removed`(줄번호: base64)를 그 줄에 되돌리고 `sha256` 확인 |
| 로컬에만 있던 미반영 자료 16개 | `~/git/{HanTool,NasFinder}/.git/recovered-work-20261224/` | 같은 폴더 `MAPPING.tsv` 의 원래 경로 참조 |
| 최신 산출물 | 각 프로젝트 `dist/` | 파일 복사 |

- 객체별 옛 경로·분류: `mapping.tsv.gz`, `plan.json`
- 누락 항목의 복구 상태: `recovery-status.tsv.gz`
- 주의: `recovered-work-20261224` 는 `.git` 안이라 저장소를 지우면 함께 사라집니다.
