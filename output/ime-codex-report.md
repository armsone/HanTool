# InputMate × Codex 한글 입력 문제 — 수정 보고서 (재작성)

## 1. 원래 A/B 증거 (사용자 실측, 추측 아님)
- 스레드 01a1aa13-ad13-7950-be00-fd003559528c: 입력 도우미 전체를 끄면 한글 정상 → 1단계로 **앱별 기본 언어 자동 전환만 OFF** 했을 때 "1번에서 되었음".
- 즉 원인은 앱별 자동 전환(`AppInputLanguageController`) 쪽으로 격리됨. 이후 120ms 지연/수동 전환 취소 패치 뒤에도 재시작 후 재발했고, 이전 1.6.2 등의 호전은 일시적이었음.
- 설정(plist, 읽기 전용 확인): appRulesEnabled true, 규칙 `com.openai.codex` → `Korean.2SetKorean`, correctKoreanTypos/firstWordRecovery(codex) 켜짐. 설정과 규칙은 변경하지 않았음.

## 2. 제거한 위험한 추측 (이전 실행분)
- 비동기 ASCII 재동기화(`requestKoreanContextResync`, `beginKoreanContextResync`, `performKoreanContextResync`, `asciiCapableInputSource`, 정적 `koreanResyncTask`) 전부 삭제. 문제점: 80ms ASCII 공백에 사용자 입력 유입, await 뒤 복원 시 PID/보안 입력 재확인 없음, 사용자가 직접 같은 ASCII를 고른 경우와 구분 불가, 취소되지 않는 정적 Task가 stop/suspend 이후에도 유지, 200ms 정지가 조합 중 아님을 보장하지 않음, 불일치 증거 없이 활성화 경로가 무조건 순환.
- 기존 1.9.3 기준본에 있던 `select(..., refreshKoreanContext:)`의 ASCII 순환도 같은 이유로 함께 제거.
- `FirstWordRecovery.swift`: 내가 추가한 `isRomanEcho` 분기와 리싱크 호출을 되돌려 원래의 `guard let actualQwerty … isSubsequence` 형태로 복원.
- `KoreanTypoCorrector.swift`: 내가 추가한 `staleKoreanContext`, `resyncsKoreanContext` 파라미터, `defer` 리싱크를 제거. 1.9.3 기준 스냅샷(`output/theme-ime-sources-20261106/…`)과 `diff` 결과 동일함을 확인.
- firstword 쪽에서 관찰된 별도 현상은 **선택적 후속 과제**로만 남기며, 필수 부작용은 추가하지 않음.

## 3. 최소 변경 목록 (`AppInputLanguageController.swift`, 기준본 대비 diff로 확인)
1. 활성화 시 빠른 경로: 목표 소스가 이미 활성이면 한국어 포함 **모두** 스케줄 생략(예전 비한국어 한정 조건 제거).
2. 지연 120ms 이후 최종 확인: 동일하게 같은 ID면 한국어 포함 건너뜀.
3. 최종 선택 직전에 `IsSecureEventInputEnabled()` 보안 입력 가드 추가.
4. 실제로 ID가 다를 때만 `select(inputSourceID:)` 호출. `select`는 기준본의 `refreshKoreanContext` 인자와 ASCII 순환 없이 단순화.
- 유지: 120ms 지연, 수동 전환 알림 시 취소, 입력 시작(`keyWasPressed`) 시 중단, frontmost PID/번들/isActive 재확인, 규칙 재확인, 비활성/중지 가드. 현재 소스가 달라 정당한 앱별 전환이 필요한 경우는 그대로 동작.
- 알림 순서(활성화 vs 입력 소스 변경 알림 인큐)에 대한 generation 무효화는 필요성이 입증되지 않아 추가하지 않음.

## 4. 점검 (읽기/diff/grep만 사용)
- 구문: 편집 구간을 육안 확인(중괄호 균형, 남은 `targetPID` 사용 등). 컴파일/빌드는 허용 범위 밖이라 **실행하지 않았음**.
- 호출부: `requestKoreanContextResync|koreanResync|asciiCapable|refreshKoreanContext|resyncsKorean|isRomanEcho` 를 `Sources` 전체에서 검색, 잔여 참조 0건. `select(inputSourceID:)`·`isKoreanInputSourceID` 의 다른 외부 호출 없음.
- 범위: 수정 파일은 위 3개뿐(FirstWordRecovery, KoreanTypoCorrector, AppInputLanguageController). 설정, 규칙, Git, 빌드, 설치, 네트워크는 건드리지 않음.

## 5. 남은 검증 (필수)
- CUA가 `com.openai.codex` 제어를 거부하므로 Codex 실입력 시험은 **하지 못했음**. 빌드·설치 후 사용자가 Codex에서 실제로 한글 첫 글자 입력을 확인해야 함.
- 이번 변경은 "불필요한 전환을 하지 않는" 근본 예방이며 영구 해결을 약속하지 않음. 사용자 시험에서 재발하면 추가 원인(예: 현재 소스가 다를 때의 전환 시점)을 다시 조사해야 함.
