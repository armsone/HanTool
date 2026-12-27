# TEXTOCR FREEZE (2026-11-14 06:50 KST) — 이미지 업로드 중단, 텍스트+로컬 OCR만

## 해시
- AIPageContext.swift  53779f46…f25 (이전) → 2824caf51391eceb9bc6cee646d6a5756535de5dbc4ce9d1bc9c6a4a8fbf38d3
- GlobalAssistantDock.swift 0762d06a…dc1 (이전) → 2e808f8fc8d47972ba1a3d9da3c4242b5f2ed792f553a0959935cb6b62cafbdf
- AssistantWebSession.swift 559ca0ed… (변경 없음; 빌드 시 기존 변형 3a6326b7… 사용, Claude 미검증 2블록 제외 유지)
- AIService.swift 1bb4e093… (변경 없음)
- 소스 백업 cp는 권한 거부 → 아래 정확한 old/new로 되돌림 가능.

## 패치 (정확한 문자열)
### GlobalAssistantDock.swift handleAssistantPageContext
- old: `let withImage = session.supportsPageImage` / `includeVisual: withImage` / `image: withImage ? prompt.image : nil`
- new: 주석 "Text only: …never uploaded." / `includeVisual: true` / `image: nil`
### GlobalAssistantDock.swift promptWithCurrentPage 끝
- old: `format(..., visualFailure: includeVisual ? visualFailure : nil)` / `PagePrompt(text: text, image: visual?.jpeg)`
- new: `format(..., visualFailure: includeVisual ? visualFailure : nil, imageAttached: false)` / `PagePrompt(text: text, image: nil)`
  (Hana askHanaAboutCurrentPage도 이 함수 사용 → 이미지 nil)
### AIPageContext.swift AIPagePromptFormatter.format
- 시그니처에 `imageAttached: Bool = true` 추가
- `if let visual, !imageAttached { OCR 결과만(이 기기 인식, 이미지 미첨부 명시) / 없으면 안내 } else if let visual { 기존 첨부 문구 그대로 }`
- 이미지 지침 줄: `visual == nil || !imageAttached ? "" : …`

## 요약
- 모든 AI(7종 + Hana) 페이지 질문은 image=nil → AWS 기존 NSNull 텍스트 경로("cb-ok text", "질문과 페이지 본문을 전송했습니다.")
- 마스킹 캡처/OCR(AIPageVisualCapture.capture + hostedImageTextRecognizer) 그대로 재사용, OCR은 마스킹된 이미지에서만, 겹침 제거·4000자 제한·오인식 경고 유지
- 탭ID/URL/웹뷰/nonce 소유 검사, 비신뢰 데이터 경고 변경 없음
