# 바로보기 문장별 표시·다듬기 동기화 기록

후속 최신 판정: [복구·후속 검증](2026-10-22-recovery-verification-followup.md). Windows 실제 실행은 사용자 지시로 다음 PC로 이관했고, iPhone 마지막2진단도 연결 복구 후19:20~19:23 실기기로 통과했다. 아래는17:21까지의 기록이다.

확인 시각 2026-10-22 17:20:13 KST · Codex 팀장. **소스 반영과 빌드·설치는 완료했지만, 전체 플랫폼의 실제 실행·짝 화면 비교까지 끝난 동기화라고 판정하지 않는다.**

## 범위·시간·버전
- 사용자가 요청한 Mac0.8.7 개선을 등록된4제품에 적용하는 한정 동기화다. 과거 141개 미완료 화면 행을 이번에 완료했다고 확대하지 않는다.
- 착수 기록16:16 KST. 단조시계는 착수 뒤16:20~16:21 단계에서 기록되어 전체 경과의 측정치가 아니다. 해당 단조시계부터 현재까지 3591.1초. 전체 시작~종료의 정확한 단조 경과는 미측정이다.
- Mac0.8.7(기존 확인본 유지), iOS0.9.1(46)→0.9.2(47), Android0.2.2(9)→0.2.3(10), Windows0.4.0→0.4.1.
- iPhone이 실제 연결되어 Device Hub/devicectl을 사용했다. 시뮬레이터는 시작하지 않았다. Android2실기기, WindowsOS기기는 없음.
- 승인 범위: 소스·한정 실제 동작 계측·빌드·데이터 유지 설치/재실행. 테스트 러너/테스트 코드·커밋·푸시·PR·TestFlight·사이트/공개 배포 없음.

## 실제 동기화 표
| 항목·기준 | Mac | iOS | Android | Windows | 근거/판정 |
|---|---|---|---|---|---|
| 완료 단위부터 표시, Mac 개선 | Chromium 문장/문단 단위 확인; Safari 최종 호환 응답 유지 | 공유 큐 translate(batch:) AsyncSequence 적용 | 영역 완료 즉시 publish, 뒤 기본 결과가 앞 다듬기 결과를 덮어쓰지 않게 병합 | 기존 Worker 결과→라우터→offscreen→background→현재 DOM으로 partial 배선 | Apple/Android 실제 큐 측정, Windows 소스·빌드만. 전체 소비자 synchronized 아님 |
| 기본 결과 후 다듬기 | 실제 새 실행/변경/캐시 분리 | 실제 기본4개 후 새 다듬기4개(변경2·동일2), 캐시4 | 실제 기본3개 후 새 다듬기3개(동일3), 화면 재사용3 | 기존 엔진 없음: 사용불가/null시간 | iOS·Android production queue 직접 실측, Windows 기능 한계 명시 |
| 단계별 시간·횟수·상태 | 사용자가 정상 화면 확인 | web 상태+글/사진 하단 기존 큐 지표 표시 | 결과·web OCR 캡션, 실패/건너뜀/캐시 구분 | running/done/error/cancelled 시간, 다듬기 미지원 명시 | 실제 모바일 큐/Android 캡션, iOS 새 캡션 실화면·모든 실패 강제 fixture 미확인 |
| 작은 선택·출처 표시 | 작은 언어/글꼴 한 줄, 전체 FX 출처 자연 줄바꿈 | 기존 native 화면에 작은 캡션, 불필요한 새 선택 UI 없음 | 기존 native 캡션 통합 | 언어/글꼴 한 줄·? 제거·전체 FX 링크, 완료/오류 예시 실제 CSS 확인 | Windows 정적 예시는 엔진 실행 증거가 아님. iOS/Android 짝 비교 미완료 |
| 모델/언어 자원 관리 | 시스템 언어/지역 설정 안내 | 기존 시스템 Translation 다운로드 UI | 기존 MLKit 모델 관리/네트워크 동의 | 기존 로컬 모델 관리자 | Apple 공유모델과 각 플랫폼 기존 기능 유지, 잘못된 Mac URL 전파 안 함 |
| 세대·취소·원문·캐시 | 기존 보호 유지 | 기존 세대/취소 보호, 상태 누락 보완 | 기본/다듬기 상태 쓰기 직렬화·세대 취소 계수 방지·실패와 건너뜀 구분 | 요청·문서·epoch/pageGen/view 및 페이지 자체 변경 보호 | 소스 및 정상 경로 근거, 모든 이동/취소/negative fixture는 미실행 |

## 실제 수치와 한계
- Mac: 같은 작업에서 정상 Whale104항목 최초 partial400ms, 엔진 완료2793ms. 이후0.8.7 자연페이지는 사용자 화면114문장/기본5.0초/다듬기6.1초(신규8·변경8), 정상 확인을 재사용했다. 모든 Mac 입력 경로와 Safari를 측정한 수치는 아니다.
- iPhone BK_iPhone17pro: 공유 생산 큐의 공개 합성4문장 기본 반영422/467/517/599ms. 실제 Apple Intelligence 다듬기 완료2148/2767/3328/3850ms, 변경2·변경없음2·실패0; 재실행 캐시4/새요청0. 임시 진단 분기는 제거했다. 최종 정상 빌드·설치·실행 및 설치목록0.9.2(47) 확인. 홈 캡처 확보, 최종 글/사진 캡션·web/카메라 소비자별 실화면은 미확인.
- Android SM_F968N: 일반 TextResult 화면/공유 생산 큐3문장. 기본170/226/284ms(첫·마지막 로그 기준), 다듬기1697/2159/2468ms(단계 시작 기준), Completed동일3·실패0. 다음 실행 실제 화면은 `다듬기 재사용3`. 개인정보 없는 수치 로그와 공개 합성 결과 캡처를 보존했다. 마지막 변경은 건너뜀을 실패 캐시에 넣지 않는 한 줄이며 해당 성공/재사용 경로를 바꾸지 않았다.
- Android SM_F956N: 최종0.2.3(10) 교체 설치·정상 실행 명령 성공. Dozing 상태로 해당 기기 실제 번역/화면은 미확인. 진단 입력은 프로세스 종료/정상 재실행으로 정리했다.
- Windows: 실제 모델을 새로640MB 받거나 Mac의 사용 중인 확장을 덮어쓰지 않았다. WindowsOS/브라우저 실제 실행 미확인. Chrome/Whale 정상 ZIP 생성과 완료/오류 팝업 정적 화면만 확인했다.

## 빌드·설치·무결성
| 대상 | 실제 결과 |
|---|---|
| iOS | xcodebuild 최종 footer변경 BUILD SUCCEEDED exit0; Device Hub 교체 설치/정상 재실행 exit0; 앱/사진 확장0.9.2(47) |
| Android | assembleDebug 최종 BUILD SUCCESSFUL exit0, 실제2기기 adb install-r Success, 일반 재실행. APK662,706,099바이트 SHA256 f65bf2bf8b773ed44d8f9c03ced08cf802e38a2f44bd9e6862fb228794ca1d45 |
| Windows | 기존 build.sh 최종 exit0, JS/자원/모델명세/OCR/버전/ZIP 검사 통과. Chrome64f8c558657e1706e3a48c651d3753bfcaa6fbb446aca2e071a899a6e803dbb5; Whale9c56446fdb72994a33c29614d8a755da8fc952c822366cc740a58344761a697a |
| Git 기준 | Mac HEAD644db9caf36591edcdbfa007f684724f10435ff7+dirty, Android 아직 커밋/HEAD 없음, iOS/Windows Git 저장소 아님. 이 HEAD가 변경 전체를 대표하지 않으므로 새 verified baseline 없음 |

## 오류와 조치
| 단계 | 관찰한 오류·원인 | 조치·결과 | 남은 제한 |
|---|---|---|---|
| Jev plan | 실제 malformed_response, android probability 합 불일치 | 반복 호출 대신 기존 같은 업무의 Sonnet/Flash medium 선택 재사용, 요청 근거 보존 | plan성공으로 보고하지 않음 |
| Gemini PRIMARY 준비 | globalagy1.4.3 provider_unverified | 문서에 정한 task한정 검증된1.4.0 pin+원래권한 사용 | 전역 계정/보안 설정 변경 없음 |
| Claude | shared 단기100% used/잔여0 실제16:31 확인 | 체크포인트 보존, 사용자의 Claude0→Codex 지시에 따라 Codex 수행 | 시작3→종료0, 사용량은 제공사공유 |
| Android Gemini 빌드 | localhost Gradle소켓 Operation not permitted, exit1 | 원래 sandbox우회 없이 보고, Codex 승인범위 일반호스트 빌드 성공 | wrapper task_success만으로 빌드 성공으로 치지 않음 |
| **Windows 삭제 사고** | 중재 sandbox에서 mktemp 거부. 기존 중첩cd가 실패를 숨겨 cwd를 STAGE_DIR로 잡고 EXIT trap이 프로젝트 내용 삭제 | 즉시 중단·잔존본 보존. 공개0.3ZIP 자산+사고 전 전체/부분 읽기+완료된 FX패치 기록으로 복구. 관찰된5,421줄 모두 일치. 임시폴더 생성/경로 검증 후에만 trap 등록하도록 수리. 정상 build exit0 | 원본 helper2개 문구는 미복구; 아래 동등 기능은 복구 |
| Windows helper복구 | 원래 스크립트 원문 미발견; 첫 격리 실행 cacheguard return1 | 고정 공식 공개0.3ZIP 전체SHA 일치. guard return0 수정, 빈 격리 폴더에서 vendor14+OCR11=25자원 모두 hash일치 exit0, 변경된 기존 파일은 exit1로 보존, 임시물 정리 | 원래 npm 재번들 recipe/문구와 동일하다고 주장 안 함 |
| 중단 작업 정리 | Windows Gemini cleanup ambiguous·task_success false, recover대기 | 실제 worker.cancel 재호출 stopped, 원래 실패 판정/명령 증거 보존하고 cleanup종료 기록. recover --status ok/대기없음 | 원래 명령 실패를 성공으로 바꾸지 않음 |
| Codex Windows 담당 | 모델 capacity오류 한 번 | 동일 작업/모델 재개 후 완료 | 사용량 소진으로 오표기 안 함 |
| CUA native | failedToCreateImageDestination로 native 화면 제어 불가 | 요청대로 Device Hub CLI 사용. 사용자 잠금 해제 후 홈 캡처 | 자동 클릭 불가, 모든 경로 UI 확인 아님 |
| Device Hub 캡처 | screen-record 미지원1001; Mirroring 점유 잠금/검은 캡처 | 실행된 Mirroring 종료, 잘못된 캡처 폐기, 실제 홈만 증거 사용 | 잘못된 캡처는 앱 성공 근거 아님 |
| Android 캡처 | multi-display 경고가 PNG 앞 stdout에 붙음, 다른 기기 Dozing 검은 화면 | 텍스트 경고 prefix만 분리(픽셀 불변), 이후 명시 display-id. 검은 캡처 폐기 | 잠긴 기기 동작 확인으로 확대 안 함 |
| adb fastdeploy | API호환 경고로 fastdeploy 무시 | 표준 Streamed Install Success로 대체, 실제전송완료 기다림 | 데이터 삭제 없음 |
| ledger | 기존 camera3행 reopen history reason만 있어 필드 누락 exit2 | 기존 reason보존+같은 뜻의 description/observed_by=user 추가. 재검사 structureOK142rows·gate exit3 | 142행 open, 새 완료판정 없음 |
| 팝업 시각검사 | Windows 언어 라벨 줄바꿈/물음표 남음 | nowrap/flex수리, tooltip으로 안내 이동, 재패키징 및 CUA확인 | 실제 Windows popup실행 아님 |

## 담당자·사용량
| 담당자/모델 | 맡은 일·결과 | 시작→종료 잔여 |
|---|---|---|
| Claude CLI 요청/실제 Sonnet5.5 medium | iOS소스·첫 기본번역실측·설치, 이후 quota0에서 Codex인계 | shared단기3%→0%(3%p 감소), 주간50%→50%;16:17→17:11. 모델별수치는미노출, shared를Sonnet전용으로오인 안 함 |
| Gemini PRIMARY 요청Flashmedium/실제모델세부 unexposed | Android 소스완료, sandbox Gradle실패; Codex에서 실제빌드·수정·설치 | 초기shared단기100/주간18.8와 종료Flash그룹단기93.6/주간17.0는범위가달라 감소계산불가 |
| Gemini SECONDARY 요청Flashmedium/실제모델세부 unexposed | Windows 중재명령실패·삭제사고, 중단/복구; task_success false | Flash그룹 단기97.3→91.4%(5.9%p), 주간38.0→36.3%(1.7%p);16:18→17:10 |
| Codex TM+Windows 담당 | iOS추가다듬기실측/표시, Android통합, Windows복구·완결/최종판정 | 요청/실제세부모델·작업별잔여 미노출. 임의 토큰/타제공사환산 없음 |

제공사 공유 감소를 개인 태스크에 나누어 귀속하지 않는다. 동시 다른 작업 영향을 배제할 수 없다.

## Matchup·동기화 판정과 남은 항목
- 기존141행과 reopen 이력을 보존하고 이번 작은 지표 행1개 및 해당행 시도·실측 근거를 추가했다. 최종142행 모두 open, gate exit3. 이번에 요청한 기능의 소스/한정 런타임이 증명됐어도 모든 기존 화면을 matched로 닫지 않는다.
- **남은 필수 확인**: WindowsOS에서 실제 모델/OCR 실행 및 최초표시<마지막완료 기록, iOS/Android 실제 대응 상태의 짝 캡처, 웹/사진/카메라 소비자별 동작과 취소/실패 경로. 기기/화면 제어가 가능할 때 동일 공개 고정입력으로 확인하고 해당행만 갱신한다.
- Mac Safari는 기존 최종 응답 호환경로를 유지한다. Chromium에서 측정한 문장별 표출을 Safari에서도 확인했다고 하지 않는다.
- helper원문 문구는 복구하지 못했지만 고정 공개배포본을 이용한 동등 자원복구 기능25개 실제 복원은 완료했다. 사용자 실사용 데이터 변경/삭제·권한 확대 없음. 작업용 합성내용/잘못된 캡처/서버 등은 정리한다.
- 결과: **요청한 적용 가능한 소스 변경·빌드·지원기기 설치는 반영. 전체 runtime/visual synchronized 판정은 보류.**

## 파일
- 계약: `/Users/armsone/git/Barobogi-MacOS/.sync/product-contract.yaml`
- iOS: `/Users/armsone/git/Barobogi-iOS/.sync/progressive-sync-ios-result.md`
- Android: `/Users/armsone/git/Barobogi-Android/.sync/android-result.md`
- Windows: `/Users/armsone/git/Barobogi-Win/.sync/windows-result.md`
- 근거: `/Users/armsone/git/Barobogi-MacOS/.sync/reports/evidence/progressive-sync-20261022`

최종 기록 종료: 2026-10-22 17:21:14 KST; 늦게 기록된 단조시계 이후 3651.7초. 전체 경과로 대체하지 않는다. 설치/파일 정리 뒤 기존 필수 항목을 대조했고 외부/화면 확인 잔여는 위 목록 그대로다.
