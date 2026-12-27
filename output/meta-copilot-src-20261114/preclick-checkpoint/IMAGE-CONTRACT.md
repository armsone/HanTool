# Meta 페이지 이미지 출력 계약 — 정적 추적 (2026-11-14, 빌드 전, 소스 변경 없음)

결론: 정적 코드상 이미지 누락·인자 순서 오류·MIME/확장자/인코딩 불일치는 증명되지 않음. 수정 없음. 런타임 바이트 수는 모름.

| # | 단계 (파일:줄) | 타입 / 인자 | 바이트 관계 |
|---|---|---|---|
| 1 | `AIPageVisualCapture.capture` AIPageContext.swift:836-839 | `AIPageVisualContext.jpeg: Data` = `NSBitmapImageRep.representation(.jpeg, 0.85→0.6)` | N ≤ 3,000,000, JPEG(SOI FF D8 FF) |
| 2 | `promptWithCurrentPage` GlobalAssistantDock.swift:574 → `handleAssistantPageContext` :490-492 | `PagePrompt.image = visual?.jpeg` → `AssistantWebPagePayload(text:, image: supportsPageImage ? image : nil)`; meta ∈ supportsPageImage (AWS:192) | N 그대로 |
| 3 | 바인딩 GlobalAssistantDock.swift:462,471 (유일한 `onPageContext` 대입) ← AppModel.swift:465 `thirdPartyAIHost.attachPlanner` → AIService.swift:494 `AssistantWebSession(hostID:"third-party-panel")`, kind=`"meta"` (AWS:1352) | `((AssistantWebPageContextRequest) async -> Result<AssistantWebPagePayload, AIPageCaptureError>)`, 오버로드 없음 | 런타임 `cb-call`은 `guard let onPageContext` 이후에만 찍힘 |
| 4 | `AssistantWebSession` AWS:557-579 | `cb-ok image` = `payload.image != nil`; 가드 `count ≤ 8,000,000`(실패 시 `h-image`); `imageArgument = base64EncodedString()` (옵션 없음 = 줄바꿈 없음) | L = 4·⌈N/3⌉ (패딩 포함) |
| 5 | Native→JS AWS:1161-1164, 579 | `callAsyncJavaScript(..., ["fn": "submitPageContextPrompt", "args": [doc, request, formattedPrompt, imageArgument]])` → `__afPlanner[fn](...args)` | 4번째 위치 = String(비어 있지 않음) / NSNull |
| 6 | `submitPageContextPrompt(docID, req, promptText, imageB64)` AWS:2359-2368 → `submitPageContextNow(docID, p, promptText, imageB64)` :2707 | 문자열·비어있지 않음일 때만 전달, 아니면 null; meta는 `textFirst` → 글 쓰기 후 `attachPageImage` | 그대로 L |
| 7 | `attachPageImage` AWS:2626-2701, `IMG_ROUTE.meta` :2535 | `atob` → `Uint8Array(N)` → `new File([bytes], 'hp-'+8자+'.jpg', {type:'image/jpeg'})` → `DataTransfer` → `input.files` (multiple, accept image/*) + `change` | File.size = N; MIME·확장자·바이트(JPEG) 일치 |

정적 함의: meta에서 `textFirst` 첨부가 실패하면 `sub-fail <reason>`으로 끝남. 따라서 같은 코드에서 `sub-unconfirmed`에 도달했다면 클릭 전
`imgFind`가 alt에 우리 파일 이름이 든 항목 1개를 찾았고(`imgNameMatches`), 그 img가 로드됨(`naturalWidth>0`), 전송 버튼이 활성이었다는 뜻.
클릭 후 이미지 카드가 남아 있는지는 다음 실행의 `q` 9번째 비트로 확인 (런타임 미증명).

설치본(94da3b67 계열)과의 관계: `meta-preclick-aws.patch`, `variant-vs-worktree.diff`는 위 계약 줄(atob/new File/imageB64/
attachPageImage/base64EncodedString/IMG_ROUTE/imgFind)을 건드리지 않음. 빌드 변형 d9c375b9…와 작업 트리의 `attachPageImage` 본문과 호출 지점이 동일함.
해시 (변경 없음): AWS 11948180…, AIService 1bb4e093…, 빌드 변형 d9c375b9…, AIPageContext 53779f46…, GlobalAssistantDock 0762d06a….
