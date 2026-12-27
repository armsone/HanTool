# Copilot 추가 정확 origin 근거 (2026-11-14, 수정 전 기록)
- 관찰 1: AI 창(ThirdPartyAIPanelHost)에서 Microsoft Copilot 선택 후 '대화창 새로 고침' 1회 → 여전히 'Microsoft Copilot | 로그인' 안내 화면(입력창 없음).
- 관찰 2: 같은 앱의 내 Copilot 탭 주소 = https://copilot.cloud.microsoft/chat?...&IdentityProvider=msa, 입력창 textfield 'Copilot에 메시지 보내기' 존재(로그인된 개인 계정 대화 화면).
- 원인(코드): AIService.swift decidePolicyFor 의 linkActivated 분기에서 copilot.cloud.microsoft 는 copilot.microsoft.com 의 관련 호스트가 아니므로 cancel + onOpenExternalURL(메인 새 탭).
- 최소 조치: copilot 서비스일 때만 정확한 호스트 copilot.cloud.microsoft 하나를 AI 창 내 이동 허용 + 페이지 브리지 신뢰 origin 에 https://copilot.cloud.microsoft 하나 추가. 와일드카드/일반 microsoft 인증 도메인은 브리지에 넣지 않음. 저장소·쿠키 이동 없음(같은 WKWebView/저장소).
