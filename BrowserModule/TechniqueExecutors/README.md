# 독립 기법 실행기 (htd-tech-*)

공개·비보호 미디어만 다루는 5개의 **독립 실행파일**. 각자 별도 프로그램이라 따로 기동·시험·교체할 수 있고, 다른 실행기가
없어도 동작한다. 앱 번들에서는 `Contents/Helpers/TechniqueExecutors/` 에 각각 따로 서명되어 들어간다.

| 실행파일 | 참고 기술(원본 코드 복제 없음) | 이 프로그램이 실제로 쓰는 방식 |
|---|---|---|
| `htd-tech-addoncrop` | 주소 정리 + 화질표 + 직접 링크 | 추적 변수 제거 → 페이지의 og:video/JSON-LD/`<video>` 정적 정보로 화질표 → 한 파일을 Range 조각으로 이어받기(브라우저·yt-dlp 없음) |
| `htd-tech-fetchv` | HLS 조각 받기 | m3u8 마스터/미디어 목록 해석 → 화질 선택 → 조각 병렬(적응형) 받기 → 순서대로 이어 붙여 MP4 |
| `htd-tech-flixmate` | 대기열 + FFmpeg 병합·변환 | 계획(병합/변환/통과) → FFmpeg가 직접 네트워크 읽기와 컨테이너 작업(`crypto` 프로토콜 비허용) |
| `htd-tech-max` | 내장 브라우저 재생 관찰 | 화면 밖 비영구 WKWebView로 페이지를 열어 플레이어가 실제 쓴 영상 주소를 관찰 → 그 주소를 페이지 참조와 함께 받기 |
| `htd-tech-downie` | 사이트 추출기 | 기존 엔진 런타임(yt-dlp 계열)로 추출 → 형식 선택 → 엔진이 받고 검증 |

## 공통 계약
- 실행: `htd-tech-<이름> --url URL --out-dir DIR [--name BASE] [--max-height N] [--job-id ID] [--generation N] [--referer URL] [--tools-dir DIR] [--engine-dir DIR] [--workers N] [--observe-seconds S]`
- `--describe` : 기술 설명 JSON 출력 후 종료.
- 표준출력: 엔진과 같은 한 줄 JSON 이벤트(`ready`, `progress`, `processing`, `verified`, `error`). 앱은 이를 기존 검증·저장 경로에 그대로 넣는다.
- 종료 코드: 0 성공 / 10 미지원(다음 방식 가능) / 11 일시 오류(다음 방식 가능) / 12 보호됨 / 13 인증·접근 거부 / 14 검증 실패 / 15 저장소 문제 / 130 취소.
- 범위 제한: 알려진 보호 대상(av19c, 구독형 DRM 서비스)·암호화/DRM 표시가 있는 재생목록·암호화 MP4·DRM 키를 요구하는 페이지는 거절한다. 쿠키·로그인·프록시 정보는 받지도 쓰지도 않는다.
- 산출물은 엔진과 같은 기준(파일 구조·전체 디코딩·완전성)으로 확인한 뒤에만 `verified` 를 낸다.

## 빌드
`./build-executors.sh <출력폴더>` (앱 빌드 `build.sh` 가 호출). 실행기마다 `Common/*.swift` + 자기 폴더만 컴파일한다.
