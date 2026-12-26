# Windows 0.4.1 결과

확인 시각: 2026-10-22 17:16 KST. 작업자: Codex Windows 담당. 소스·패키지 완료, Windows 실기기 설치/실행·실제 모델의 첫 문장 표시 시각은 미확인.

## 범위와 실제 변경

| 필수 항목 | 반영/근거 | 미확인/한계 |
| --- | --- | --- |
| 완료된 문장부터 표시 | `engine/model-worker.js` 기존 실제 `result/jobId` → `engine/local-model.js:translateText` 문장 경계별 완료 콜백 → `engine/translate.js:translateBatch` 입력 인덱스/언어/완료 여부 → `engine/page.js` 현재 job의 `partial` → `background.js` 현재 pending job·엔진 포트·control epoch·요청 문서 검증 → `content.js:streamRequest/applyResult/applyUnit` 즉시 적용 | Windows의 실제 WASM 모델 실행은 미확인. 현재 소스 배선·문법·패키지만 검증 |
| 긴 문단 | Intl.Segmenter 문장 경계(미지원 시 기존 문장 부호 경계)마다 번역 완료분 + 미번역 원문 나머지를 표시. 완료된 전체 결과만 캐시 | 긴 단일 문장은 기존 MAX_CHUNK 제한에 따라 잘림. 전체 요청 묶음/다운로드 모델/단일 Worker·토큰 정지 감시는 기존 방식 유지 |
| 최종 보완/중복 방지 | 항목별 완료 Set/조각 revision으로 중복·늦은 중간 결과 배제. 최종 배열 응답이 못 받은 항목을 보완. 중간 표시는 `record.complete=false`로 두어 취소 후 재시도 때 완료 캐시로 오인하지 않음 | 통신 지연으로 중간 메시지가 도착하지 않으면 최종 응답 경로 유지 |
| 이동/취소/원문/페이지 자체 변경 | 요청 callback은 finally에서 제거. 문서 ID(구형 환경은 프레임)·pageGen·view·epoch를 확인. 기존 cancel/terminate/nav 구조 유지. 페이지가 자체 수정한 노드는 늦은 응답 적용과 원문 복원을 중단 | 실제 Windows 브라우저 정책/문서 ID 호환성 미확인 |
| 이미지/OCR | 기존 같은 번역 라우터를 사용하되 문단 하나씩 그림을 반쯤 바꾸지 않음. 한 이미지 영역 안의 모든 문단 번역이 끝나면 그 영역을 먼저 전달/그림. 현재 페이지/스크롤/후보 이미지 상태 재확인, 최종 이미지 응답 보완 | OCR 인식은 기존 캡처·영역 수집/순차 인식 단계를 먼저 마침. 이미지 내부 문장별 글자 배치는 전체 영역 단위. 실제 이미지 렌더링 미확인 |
| 번역/다듬기 상태·시간 | 실제 performance.now 기반 번역 running/done/error/cancelled와 elapsedMs. refinement는 실제 엔진이 없으므로 unavailable·elapsedMs=null. 성공/실행/0.0초를 만들지 않음 | 새 AI 다듬기 모델·Apple Intelligence·외부 제공사 추가 없음. 해당 플랫폼에서 requested/running/refined/no-change/cache-hit 성공을 생성하지 않음 |
| 수치 증거 | 내용·URL·이미지를 기록하지 않는 메모리 숫자 firstReceivedMs/firstAppliedMs/lastReceivedMs/completed를 content state에 노출 | 이번 세션 실제 엔진 수치 미수집. 정적 예시의 3.251초와 문장 수는 화면 fixture이며 실제 처리 증거가 아님 |
| 작은 팝업 | 언어/글꼴 한 줄, 자동 상태/기존 로컬 모델 준비 진입, 번역 시간/다듬기 사용 불가/문장 수 한 흐름. 물음표 제거, 설명은 selector title에 유지. 환율 제공사·기준일·지연/저장 여부·보조 제공사와 원문 링크를 줄임 없이 인라인 줄바꿈 | Google/DeepL 버튼은 기존 Windows에 없으므로 추가하지 않음. Mac 설정 링크 없음 |
| 모델/개인정보 | 기존 M2M100 418M q8/WASM·브라우저별 저장소·허용된 최초 모델 다운로드 유지. 중간 결과/캐시는 메모리만 사용. 권한·계정·전송 동의 확대 없음 | Windows 네이티브 시스템 공유 번역/다듬기 엔진은 기존 제품에 없음 |
| 버전 | manifest/help/README 0.4.0 → 0.4.1. 두 ZIP 내부 manifest도 0.4.1 | 설치 버전은 기기 부재로 미확인 |

## 빌드와 산출물

- `bash scripts/build.sh` 최종 종료 코드 **0**. 변경 JS 전체 문법, 41개 참조 자원, 로컬 WASM/원격 실행 코드 차단, 모델 고정 명세 639,977,588바이트, OCR enum·언어 자료, 버전·popup ID·권한·브라우저별 manifest·ZIP 검증 통과.
- `.sync/build-0.4.1.log`에 실제 결과. 첫 기능 빌드 통과 후, CUA가 발견한 팝업 라벨 줄바꿈/물음표 수정 및 페이지 자체 수정 노드 보호 보완 때문에 새 패키지로 갱신했다. 같은 소스의 반복 검사는 하지 않았다.
- `bash -n scripts/build.sh scripts/fetch-local-engine-assets.sh scripts/fetch-ocr-assets.sh` 종료 코드 **0**. 아래 추가 복구 뒤 두 fetch helper 문법도 종료 코드 **0**.
- `node --check .sync/preview-fixture.js` 종료 코드 **0**.
- 테스트 코드/러너를 만들거나 실행하지 않았다. 모델 가중치를 새로 받지 않았다.

| 패키지 | 바이트 | SHA-256 |
| --- | ---: | --- |
| Barobogi-Windows-Chrome | 23936983 | `64f8c558657e1706e3a48c651d3753bfcaa6fbb446aca2e071a899a6e803dbb5` |
| Barobogi-Windows-Whale | 23936971 | `9c56446fdb72994a33c29614d8a755da8fc952c822366cc740a58344761a697a` |

패키지 위치: `output/Barobogi-Windows-Chrome-0.4.1.zip`, `output/Barobogi-Windows-Whale-0.4.1.zip`. 각 ZIP 내부 최상위 manifest와 README.txt 포함, 모델 가중치 미포함. `output/release.json`은 로컬 메타데이터이며 배포하지 않았다.

## 화면 예시와 확인 한계

- `.sync/preview.html` 및 `.sync/preview.html?state=error`: 실제 popup HTML/CSS/JS와 로컬 읽기 전용 fixture API 어댑터(`preview-fixture.js`)를 사용한다. 상단에 “화면 예시 · 실제 번역 실행 아님” 명시. TM이 CUA로 확인했으며 최초 언어 라벨 줄바꿈을 지적해 수정했다.
- 실제 Windows OS/Chrome/Whale 기기가 없어 설치·모델 실행·첫 문장 적용 < 마지막 문장 완료를 측정하지 못했다. Windows에서 정상 패키지를 설치하고 기존 모델 준비 후 일반 번역을 실행해야 실제 state 숫자와 화면을 확인할 수 있다. fixture를 모델 실행 성공으로 보고하지 않는다.
- 별도 설치·실행·Git 커밋·푸시·PR·릴리즈·홈페이지 반영은 하지 않았다.

## 삭제 사고 복구와 재발 방지

- 이전 Gemini Windows 중재 명령에서 mktemp 생성이 거부됐고, 기존 중첩 `cd "$(mktemp -d)"` 구문이 실패를 숨겨 프로젝트 루트를 staging으로 잡았다. EXIT trap의 rm -rf가 프로젝트 내용을 삭제했다. 이는 정상 빌드/정리 성공이 아니다. 실제 오류 근거는 TM이 보존한 `/Users/armsone/.local/state/gemini-accounts/command-evidence/3fce2e4f-98af-43ed-a4dd-9643a7b29f12.json`이다.
- TM 복원 기준본 `/tmp/barobogi-sync-20261022/windows-recovered-original`을 사용했다. 검증된 기존 Chrome 0.3.0 공개 ZIP 자산 + 사고 전 원본 읽기 기록 + 실제 완료됐던 FX 패치 이력을 재적용한 원본이다. TM이 사고 전 관찰한 5,421줄의 일치를 확인했다. 사고 뒤 축약 재작성된 snapshot을 전체 덮어쓰기 근거로 쓰지 않았다.
- `scripts/build.sh`의 checked standalone mktemp 할당·디렉터리 확인·루트/프로젝트 경로 배제 후 trap 등록 수리를 보존했다. 이번 build 실제 종료 코드 0, 정상 생성된 전용 임시 디렉터리만 정리했다.
- **원본 두 fetch helper의 정확한 내용은 복구하지 못했다.** 허용된 Gemini 두 task DB 및 전달받은 세 Claude tool-result를 확인했으나 이름/README/줄 수만 발견됐다. TM 승인으로 `scripts/fetch-local-engine-assets.sh`, `scripts/fetch-ocr-assets.sh`를 재생성했다. 정확 원문 복원이라고 주장하지 않는다.
- 재생성 helper는 복원된 모든 vendor/OCR 파일의 실제 SHA-256을 내장하고 기존 파일을 덮어쓰지 않는다. 최초에는 정확한 npm 재번들링/버전 근거가 없는 자료의 재다운로드가 미완성이었다. 아래 17:15 추가 복구에서 **고정된 기존 공식 Barobogi 공개 배포 ZIP을 통한 동등한 빈 자원 폴더 복원 경로까지 완료**했다. 원본 npm recipe/스크립트 문구를 되찾았다고 주장하지 않는다.
- `.sync/restored-asset-hashes.json`: 복원 자산 25개의 해시 목록. 실제 helper 실행/HTTP 다운로드/빈 폴더 복원은 아래 추가 근거를 따른다.
- 기준 복원본과 최종 소스 비교에서 원본 경로 누락은 없었다(원본 fetch helper 두 개는 기준본 자체에 없었고 위 재생성 대상이다). 버전/기능/안전 수리 대상 외 48개 원본 파일은 바이트 그대로 보존했다.

## 17:15 추가 사고 복구 — 빈 자원 폴더 재구축 완료

- 공개 배포 파일 `https://hanstree.com/apps/barobogi/downloads/Barobogi-Windows-Chrome-0.3.0.zip`을 HTTPS로 실제 받아 HTTP **200**, **23,910,008바이트** 확인. 리디렉션 없이 같은 URL이다.
- 전체 SHA-256 **3bd5e8ee37885879eb4072739826eb6745e40d3530460a8ab58afb34ba181d5d**. 읽기 전용 로컬 공식 배포 ZIP과 일치한다. 사이트/공개 파일을 수정하거나 게시하지 않았다.
- 두 helper는 필요한 기존 자원이 없을 때만 이 고정 ZIP을 한 번 받고 전체 ZIP 해시를 확인한다. 이어 정확한 항목 하나씩 staging에 읽고 항목별 고정 해시도 확인한 뒤 누락 파일만 만든다. 전체 ZIP을 프로젝트에 풀지 않는다. 기존 파일은 일치 검증만 하며 다른 내용이면 덮어쓰지 않고 실패한다. `BAROBOGI_RECOVERY_ARCHIVE`로 같은 해시의 이미 받은 ZIP을 재사용할 수 있다. 640MB 모델은 포함/다운로드하지 않는다.
- 프로젝트 자원을 지우지 않고 별도의 빈 `/tmp/barobogi-sync-20261022/windows-helper-recovery-*` 작업 폴더에 실제 helper 두 개를 복사해 실행했다. 최초 한 번 아카이브 재사용 guard의 암묵적 return 1 때문에 격리 확인이 실패했다. `return 0`으로 수정하고 같은 범위 복구를 재개했다. 실제 프로젝트에는 영향이 없었다. 실패와 복구 이력도 로그에 남겼다.
- 수정 후 `fetch-local-engine-assets.sh` **종료 코드 0**, vendor/franc/라이선스/WASM 등 **14개** 전체 복원. `fetch-ocr-assets.sh` **종료 코드 0**, OCR 코드/core/5개 언어/라이선스 **11개** 전체 복원. **25개 파일 모두 원래 고정 해시와 일치**한다.
- 격리 폴더의 기존 자원 하나를 확인용 값으로 바꾼 뒤 helper 실행은 의도대로 **종료 코드 1**, 해당 값 보존. 실제 프로젝트 자원 25개의 해시도 모두 그대로다. 격리 복원물과 확인용 값은 작업 폴더와 함께 정리 완료.
- 근거: `.sync/helper-recovery-evidence.json`, `.sync/helper-recovery.log`. 이번은 승인된 실제 다운로드/파일 복원 확인이며 테스트 스위트/가짜 모델 실행이 아니다.
- runtime ZIP에는 helper가 들어가지 않으므로 0.4.1 ZIP을 불필요하게 다시 만들지 않았다. 아래 해시를 실제 파일과 다시 대조해 이전 최종 ZIP이 그대로임을 확인했다.

남은 사용자/외부 확인: 실제 Windows 설치·모델/OCR 실행과 시간 순서. 원본 helper 정확 문구와 원본 npm 재번들링 방법은 되찾지 못했지만, 동등한 고정 공개 배포본 기반의 모든 선언 자산 복원 기능은 완료했다. 현재 승인된 소스·패키지·사고 복구 작업에 남은 필수 작업 없음.

최종 ZIP 변경 없음 확인:
- `/Users/armsone/git/Barobogi-Win/output/Barobogi-Windows-Chrome-0.4.1.zip`: `64f8c558657e1706e3a48c651d3753bfcaa6fbb446aca2e071a899a6e803dbb5`
- `/Users/armsone/git/Barobogi-Win/output/Barobogi-Windows-Whale-0.4.1.zip`: `9c56446fdb72994a33c29614d8a755da8fc952c822366cc740a58344761a697a`
