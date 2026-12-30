import AppKit
import SwiftUI

/// HTT 1.0.0 인앱 사용 방법 안내 뷰 (HTTGuideView).
/// 사용자 작업 중심의 짧은 단계별 설명과 예시, 상세 토글(DisclosureGroup),
/// 그리고 관련 워크벤치 섹션으로 바로 이동하는 버튼을 제공한다.
public struct HTTGuideView: View {
    @ObservedObject var settingsStore: SettingsSectionStore
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.colorScheme) private var colorScheme

    public init(settingsStore: SettingsSectionStore) {
        self.settingsStore = settingsStore
    }

    private var palette: HTTThemePalette {
        appearance.palette(for: colorScheme)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                guideHeader
                overviewSection
                browserAndLoungeSection
                downloadsAndAssistantSection
                plannerAndToolsSection
                permissionSection
                screenTranslationSection
                mailTranslationSection
                browserTranslationSection
                inputHelperSection
                macAndSystemSection
                standaloneCoexistenceSection
                updateAndSupportSection
                productHistorySection
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 헤더

    private var guideHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("모든 기능은 이 창 하나에서 사이드바로 이동합니다. 작업별 핵심 단계와 단축키, 안전 수칙을 확인하고 해당 섹션으로 바로 이동하세요.")
                .font(.callout)
                .foregroundStyle(palette.text2)
        }
        .padding(.bottom, 6)
    }

    // 1. 한브라(한툴) 사이드바와 화면 구성
    private var overviewSection: some View {
        guideCard(
            iconId: "home",
            title: "한브라(한툴) 사이드바와 화면 구성",
            badge: "기본 안내"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("한브라(한툴)는 내장 브라우저와 라운지, 다운로드, 플래너, 번역, 입력 도우미, Mac 관리, USB 드라이브, 서버 현황, 클립보드, 캡처·녹화, 받아쓰기를 한 창에서 바로 오가며 쓰는 통합 작업 공간입니다.")
                    .font(.body)

                Text("• 왼쪽 사이드바: 위쪽에서는 브라우저 탭과 라운지를, 가운데에서는 다운로드·플래너·번역·입력 도우미·Mac 관리·USB 드라이브·서버 현황·클립보드·캡처·녹화·받아쓰기를 바로 엽니다. 아래쪽에는 설정과 사용 안내가 있습니다.")
                Text("• 화면 우측 비서 패널: 어느 메뉴를 보든 오른쪽 비서 버튼을 눌러 '비서' 패널을 열고 닫을 수 있으며, 닫아도 대화 내용은 유지됩니다.")
                Text("• 독립 실행과 데이터 보존: 각 도구는 필요한 것만 켜서 쓸 수 있고, 다른 메뉴로 이동해도 진행 중인 작업은 이어집니다. 기존 독립 앱의 설정·개인 사전·Mac 관리 기록도 안전하게 보존합니다.")
                Text("• 한툴 메뉴 배터리 안내: 한툴 메뉴에서 충전 중에는 완충까지 시간을, 배터리 사용 중에는 잔량과 예상 남은 시간을 바로 확인할 수 있습니다.")

                HStack(spacing: 12) {
                    Button("홈 화면 보기") {
                        settingsStore.section = .home
                    }
                    Button("브라우저 설정") {
                        settingsStore.section = .general
                    }
                    Button("앱 설정 열기") {
                        settingsStore.section = .appSettings
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // 2. 브라우저와 라운지
    private var browserAndLoungeSection: some View {
        guideCard(
            iconId: "browser",
            title: "브라우저와 라운지 — 탭·제스처·모아보기·라이브위젯",
            badge: "브라우저"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• 브라우저 탭과 즐겨찾기: 사이드바에서 열린 탭을 파비콘으로 빠르게 전환하고 즐겨찾기 분류를 펼쳐 바로 열 수 있습니다.")
                Text("• 주소창 명령과 제스처: 주소창에서 웹 주소 입력과 검색을 바로 실행하며, 마우스 제스처와 단축키는 브라우저 설정에서 확인하고 바꿀 수 있습니다.")
                Text("• 탭별 모바일 모드: 보고 있는 탭마다 모바일 화면 모드를 따로 켜고 끌 수 있어 모바일 전용 페이지도 편하게 확인합니다.")
                Text("• 라운지: 연결된 놀이터 소식과 브리핑, 회원들이 나눈 즐겨찾기 모음(내 즐겨찾기로 복사 가능), 날씨·플레이어·라이브위젯(장터·결재 등 저장한 영역)을 한곳에서 모아 봅니다. Esc로 보던 탭으로 돌아갑니다.")

                HStack(spacing: 12) {
                    Button("브라우저 설정") {
                        settingsStore.section = .general
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // 3. 다운로드와 비서 패널
    private var downloadsAndAssistantSection: some View {
        guideCard(
            iconId: "browser",
            title: "다운로드와 비서 패널 — 영상·토렌트·AI 대화",
            badge: "다운로드·비서"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• 다운로드(진행 중·토렌트·완료기록): 사이드바 '다운로드'에서 진행 중인 작업과 토렌트, 완료기록을 관리합니다. 실패하거나 중단된 작업은 '다시 시도'로 이어받거나 원래 페이지를 새 탭에서 다시 열 수 있습니다.")
                Text("• 링크 붙여넣고 받기·페이지 영상: '링크 붙여넣고 받기'는 버튼을 눌렀을 때만 클립보드 주소를 읽어 받기를 시작합니다. 브라우저 툴바의 '이 페이지의 영상' 버튼으로 현재 페이지의 영상을 찾아 받을 수도 있습니다.")
                Text("• 우측 비서 패널: 오른쪽 비서 패널에서 기본 AI 서비스를 빠르게 골라 바로 대화할 수 있습니다. 연결과 세부 옵션은 비서 설정에서 바꿉니다.")
            }
        }
    }

    // 4. 플래너·캡처·녹화·받아쓰기·클립보드
    private var plannerAndToolsSection: some View {
        guideCard(
            iconId: "edit",
            title: "플래너·캡처·녹화·받아쓰기·클립보드",
            badge: "작업 도구"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• 플래너: 사이드바 '플래너'에서 프로젝트별 항목을 펼쳐 할 일과 진행 상황을 관리하고 새 프로젝트를 만들 수 있습니다.")
                Text("• 캡처·녹화: 사이드바 '캡처·녹화' 또는 메뉴 막대에서 스튜디오를 열어 전체 화면(⇧⌘3), 영역·창 선택(⇧⌘4), 화면 녹화(⇧⌘5)를 실행합니다.")
                Text("• 받아쓰기: 앱에 포함된 TinyASR 한국어 모델로 바로 씁니다. 🌐(Fn)를 두 번 눌러 시작하면 말하는 동안 중간 결과가 보이고, 한 번 누르면 최종 문장을 한 번 입력합니다. 메뉴 막대에서 '마지막 받아쓰기 복사'도 바로 쓸 수 있습니다.")
                Text("• 클립보드: 사이드바 '클립보드'에서 복사해 둔 텍스트와 이미지 기록을 다시 찾아 붙여넣고, 보관 개수와 기간·배경 테마를 정할 수 있습니다.")

                HStack(spacing: 12) {
                    Button("캡처·녹화") {
                        settingsStore.section = .capture
                    }
                    Button("받아쓰기") {
                        settingsStore.section = .dictation
                    }
                    Button("클립보드") {
                        settingsStore.section = .clipboardHistory
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // 2. 권한 안내 (조용한 초기 실행)
    private var permissionSection: some View {
        guideCard(
            iconId: "shield",
            title: "시스템 권한 — 필요할 때만 요청 (조용한 초기 실행)",
            badge: "보안·권한"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("한툴은 앱을 처음 설치하거나 실행했을 때 미리 권한 팝업을 띄우지 않습니다. 해당 기능을 실제로 사용할 때 시스템 권한 허용 대화상자가 나타납니다.")

                DisclosureGroup("권한별 요청 시점 및 목적 자세히 보기") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("• 화면 기록 권한: 화면 번역의 '선택 영역 번역'과 '캡처·녹화'(스크린샷·화면 녹화)를 실행할 때 요청되며, 지정한 화면 영역을 읽는 데만 쓰입니다.")
                        Text("• 마이크 권한: '받아쓰기' 기능에서 음성을 입력받을 때 요청됩니다.")
                        Text("• 손쉬운 사용 권한: 입력 도우미(한글 오타 교정, 첫 단어 복구, 트랙패드 보호)를 켤 때 필요합니다. 화면 번역이나 메일 번역에는 요구되지 않습니다.")
                        Text("• Apple Events 권한: 'Mail에서 선택한 메일 번역'을 실행할 때 선택된 메시지의 내용을 읽기 위해 요청됩니다.")
                    }
                    .font(.callout)
                    .foregroundStyle(palette.text2)
                    .padding(.top, 4)
                }
            }
        }
    }

    // 3. 화면 번역
    private var screenTranslationSection: some View {
        guideCard(
            iconId: "browser",
            title: "화면 번역 — 캡처 모드로 선택 영역 번역",
            badge: "전역 단축키 ⌃⌥⇧⌘T"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• 캡처 모드: 화면 번역은 현재 보고 있는 브라우저 웹페이지나 다른 앱 화면 위에 바로 투명한 캡처 영역을 띄우는 방식입니다. 영역의 닫기 버튼이나 Esc로 끝낼 수 있으며, 다른 앱에서 단축키로 시작했다면 끝낸 뒤 이 창을 자동으로 열지 않습니다.")
                Text("• 캡처 중 로그인·수동 진행·웹 번역 화면이 필요하면 캡처 영역만 잠시 내려가고(진행 중인 번역은 유지) 이 창에 해당 화면이 나타납니다. 모두 닫히면 다른 섹션으로 이동하지 않은 경우 캡처 모드로 돌아옵니다. 다른 섹션으로 이동하거나 취소·창 닫기를 하면 진행 중인 화면 번역은 취소됩니다.")
                Text("1. 캡처 모드 시작: 전역 단축키 ⌃⌥⇧⌘T는 어느 앱에서든 캡처 영역을 표시하며, 한툴 앱 활성 시에는 ⌘0으로도 시작할 수 있습니다 (메뉴 막대에서는 시작/끝내기 토글 가능). 번역하려는 글자 위에 테두리를 맞춥니다.")
                Text("2. 선택 영역 번역 (Return / Enter 또는 주 버튼): 영역 안의 글자를 인식하고, 원문 줄 위치에 정확히 겹쳐 번역문을 표시합니다.")
                Text("3. 원문보기 (Space 키): 번역 완료 후 Space를 누르면 번역 패치가 숨겨져 아래 실제 화면과 즉시 비교할 수 있습니다.")

                HStack(spacing: 12) {
                    Button("화면 번역") {
                        MailWindowCoordinator.shared.startCaptureModeFromWorkbench()
                    }
                    Button("번역 확장 설정") {
                        settingsStore.section = .browser
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // 4. 메일 번역
    private var mailTranslationSection: some View {
        guideCard(
            iconId: "browser",
            title: "메일·이미지 번역 — Mail에서 선택한 메일 번역 vs 파일 열기",
            badge: "단축키 ⇧⌘T"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• Mail에서 선택한 메일 번역: 메뉴 막대의 ‘메일 번역’을 누르거나, 한툴 앱 활성 시 ⇧⌘T로 Mail의 선택 메시지를 즉시 번역합니다. 서식·표·이미지를 그대로 보존하며 이 창의 '번역>메일번역' 섹션에 결과를 보여줍니다 (이미지 번역 기능 유지).")
                Text("• 번역>메일번역 보기: 같은 섹션에서 이메일 파일(.eml)이나 이미지 파일을 직접 열거나 끌어다 놓아 번역할 수 있습니다. 다른 섹션으로 이동해도 번역은 이어지며, 메일 화면의 상단 메일 번역 버튼은 언어·원문 보기 등을 펼치며, Mail에서 가져오기는 별도의 명확한 명령입니다. 이미 표시된 문서를 다른 선택 메일로 자동 바꾸지 않습니다.")
                Text("• 내용 지우기: 한툴 창을 닫거나 '현재 내용 지우기'(⌘⌫)를 하면 메일 내용이 앱 메모리에서 사라집니다.")
                Text("• Mail 옆 플로팅 번역 버튼: Mail 창 옆에 떠 있는 플로팅 번역 버튼을 띄워 바로 메일 번역을 실행할 수 있습니다 (앱 설정에서 켜기/끄기).")

                HStack(spacing: 12) {
                    Button("메일 번역") {
                        AppModel.shared.translateSelectedMail()
                    }
                    Button("메일·이미지 번역 보기") {
                        settingsStore.section = .mail
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // 5. 브라우저 번역
    private var browserTranslationSection: some View {
        guideCard(
            iconId: "browser",
            title: "브라우저 번역 — Chrome, Whale, Safari 연동",
            badge: "확장 프로그램"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• Chrome 및 Whale: 네이티브 브라우저 도우미와 압축 해제된 확장 프로그램을 등록하여 웹페이지 글자 및 이미지 속 글자 번역을 지원합니다.")
                Text("• Safari: 번들된 Safari 웹 확장을 시스템 확장 설정에서 켜서 사용합니다. Safari 자체 번역 기능을 쓰려면 macOS에서 해당 번역 언어 팩이 준비되어 있어야 합니다.")
                Text("• 요청 기반 번역: 사용자가 요청하거나 페이지가 바뀔 때 필요한 영역을 번역합니다.")
                Text("• 웹 번역 전송 동의: 외부 웹 번역 서비스를 이용할 경우 사전에 명시적 전송 동의를 거치며, 동의 없이 외부로 텍스트를 전송하지 않습니다.")

                HStack(spacing: 12) {
                    Button("브라우저 번역 설정") {
                        settingsStore.section = .browser
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // 6. 입력 도우미
    private var inputHelperSection: some View {
        guideCard(
            iconId: "edit",
            title: "입력 도우미 — 오타 교정, 단어 변환, 문장 번역, 트랙패드 보호",
            badge: "트랙패드 잠금 해제 ⌃⌥⌘⎋"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• 옵션별 선택 활성화: 사이드바 '입력 도우미' 화면 상단 바(환경설정은 설정 › 입력도우미)에서 '앱별 언어 전환', '한글 오타 교정', '개인 사전', '트랙패드 잠금'을 선택하여 자동 교정, 단어 변환, 문장 번역, 첫 단어 복구, 트랙패드 보호 등 원하는 기능을 각각 켜고 끌 수 있습니다.")
                Text("• 오타 교정 및 첫 단어 복구: 영문 자판 상태에서 입력한 한글(예: dkssud → 안녕)이나 한글 자판 상태의 영문을 자동으로 교정하며, 앱별 입력 언어 자동 전환을 지원합니다.")
                Text("• 단어 변환(접미사 ''): 단어 뒤에 따옴표 두 번을 붙여 입력하면 수동 변환 또는 한영 번역됩니다 (예: 사과'' → apple 또는 tjqltm'' → 서비스, 5월'' → May).")
                Text(verbatim: "• 문장 번역(문장 뒤 \\\\): 문장 뒤에 역슬래시 두 번(\\\\)을 입력하면 앞 줄 전체 문장을 번역합니다. 번역 모델이 준비되지 않았거나 실패할 경우 원문을 유지합니다.")
                Text("• 개인 사전 및 직후 삭제(Delete) 원복: 원치 않는 교정이 일어났을 때 즉시 삭제(Delete/⌫) 키를 누르면 원래 타이핑으로 즉시 원복됩니다. 개인 변환 사전은 단어 단위로만 적용되며 기기 내에만 로컬로 저장됩니다. 사이드바 '입력 도우미' 화면 상단 헤더의 '개인 사전'에서 단어를 직접 추가·수정·삭제할 수 있습니다.")
                Text("• 트랙패드 잠금 비상 해제: ⌃⌥⌘⎋ (Control-Option-Command-Escape, Shift 불필요)를 누르면 잠긴 트랙패드가 즉시 강제 해제됩니다 (입력 도우미 기능은 일시정지되거나 꺼지지 않고 정상 유지됩니다).")

                HStack(spacing: 12) {
                    Button("입력 도우미 설정") {
                        settingsStore.section = .input
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // 10. Mac 관리·USB 드라이브·서버 현황
    private var macAndSystemSection: some View {
        guideCard(
            iconId: "device_files",
            title: "Mac 관리·USB 드라이브·서버 현황",
            badge: "시스템 관리"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• Mac 관리: 사이드바 'Mac 관리'에서 시스템 저장 공간 상태와 정리 대상 항목을 확인하고 직접 선택한 항목만 정리합니다. 지원되는 파일(DerivedData, XCTest 기기 캐시)은 휴지통으로 이동하지만, 시뮬레이터 삭제·초기화는 되돌릴 수 없으므로 신중히 확인하세요.")
                Text("• USB 드라이브: 사이드바 'USB 드라이브'에서 연결된 외장 USB 드라이브의 숨김 파일을 정리하고 안전하게 추출할 수 있습니다.")
                Text("• 서버 현황: 사이드바 '서버 현황'에서 연결된 서버의 실시간 상태를 확인하고, '서버 현황' 설정에서 서버 구성을 관리합니다.")

                HStack(spacing: 12) {
                    Button("Mac 관리") {
                        settingsStore.section = .macManagement
                    }
                    Button("USB 드라이브") {
                        settingsStore.section = .cleanUSB
                    }
                    Button("서버 현황") {
                        settingsStore.section = .serverStatus
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // 8. 독립 앱 공존 및 1회 이전
    private var standaloneCoexistenceSection: some View {
        guideCard(
            iconId: "shield",
            title: "독립 앱과의 안전한 공존 — 자동 일시정지와 1회 설정 이전",
            badge: "충돌 방지"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• 독립 앱 실행 시 일시정지: 기존 독립 InputMate(TrackpadGuard) 또는 독립 BTN(BackToNormal)이 실행 중이면, 중복 관측과 이벤트 충돌을 방지하기 위해 한툴 내 해당 모듈이 자동으로 일시정지됩니다. 독립 앱이 종료되면 즉시 원래 설정대로 복구됩니다.")
                Text("• 1회 안전 데이터 이전: 기존 독립 앱의 설정, 개인 사전, 보호 목록을 1회 안전하게 가져옵니다. 원본 파일은 읽기만 하며 변경하지 않고, 기존 한툴 설정값이 이미 존재할 경우 한툴 설정값이 항상 우선합니다.")
            }
        }
    }

    // 9. 업데이트 및 지원
    private var updateAndSupportSection: some View {
        guideCard(
            iconId: "settings",
            title: "업데이트 및 지원",
            badge: "자동 업데이트"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("• 메뉴 막대에서 '업데이트 확인…'을 눌러 최신 안정화 버전을 간편하게 업데이트할 수 있습니다 (업데이트 창은 시스템 표준 방식으로 표시됩니다). '한툴 정보'는 앱 설정 맨 위의 버전 정보로 이동합니다.")
                Text("• 백그라운드 자동 업데이트 확인을 원하시면 메뉴 막대의 '권한·연결 상태' 메뉴 또는 설정에서 켤 수 있습니다.")

                HStack(spacing: 12) {
                    Button("업데이트 확인…") {
                        (NSApp.delegate as? AppDelegate)?.checkForUpdates()
                    }
                    Button("앱 설정 열기") {
                        settingsStore.section = .appSettings
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
    }

    // MARK: - 카드 컨테이너 도우미

    // 10. 제품 개발 히스토리
    private var productHistorySection: some View {
        guideCard(
            iconId: "help",
            title: "제품 개발 히스토리",
            badge: "개발 기록"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(historyEntries, id: \.date) { entry in
                    Text("• \(entry.date): \(entry.description)")
                }
            }
        }
    }

    // MARK: - 제품 개발 히스토리 데이터

    private let historyEntries = [
        HistoryEntry(date: "2026-10-08", description: "선택한 화면의 글자를 번역하고 원문과 비교하는 기능으로 시작했습니다. 다국어 글자 인식과 메일·브라우저 번역을 더했습니다."),
        HistoryEntry(date: "2026-10-09", description: "이미지 번역 텍스트 서체 개선, 번역 상태 표시 개선, 설정 간소화"),
        HistoryEntry(date: "2026-10-10", description: "앱 이름을 '바로보기'로 변경"),
        HistoryEntry(date: "2026-10-11", description: "이미지 텍스트 배치 개선 및 브라우저 번역 복구 기능 추가"),
        HistoryEntry(date: "2026-10-13", description: "브라우저 연결 복구 기능 수정"),
        HistoryEntry(date: "2026-10-17", description: "중단된 브라우저 연결 복구·첨부 개선"),
        HistoryEntry(date: "2026-10-22", description: "메일 번역 버튼이 메일 창을 따라 이동하도록 개선, 웹 및 메일에서 외화를 원화로 환산하는 기능 추가"),
        HistoryEntry(date: "2026-10-24", description: "선택한 메일을 휴지통으로 이동"),
        HistoryEntry(date: "2026-10-25", description: "이미지 속 문단 번역 순서 개선, 중복 및 빈 말풍선 문제 해결"),
        HistoryEntry(date: "2026-10-31", description: "입력 도우미와 Mac 관리 통합. 10월31일에 홈 화면과 사용 안내 추가도 기재."),
        HistoryEntry(date: "2026-11-01", description: "작업 공간 통합 및 개인 사전 편집 기능 추가, 입력 도우미 탭 이동 기능 개선"),
        HistoryEntry(date: "2026-11-02", description: "번역 창 포커스 문제 해결, 사전 위치 이동 및 편집 간소화"),
        HistoryEntry(date: "2026-11-03", description: "내장 번역 브라우저와 즐겨찾기"),
        HistoryEntry(date: "2026-11-04", description: "번역 뒤에도 원래 링크 클릭"),
        HistoryEntry(date: "2026-11-05", description: "USB 정리·사이트 숨기기·통합 주소 및 검색창·하나 비서와 단축키"),
        HistoryEntry(date: "2026-11-06", description: "AI 선택과 로그인 세션 공유"),
        HistoryEntry(date: "2026-11-10", description: "공통 어시스턴트 플래너 통합 및 브라우저/서버 상태 통합"),
        HistoryEntry(date: "2026-11-11", description: "앱 이름을 HTT에서 한툴로 바꾸고, 하려는 일에 따라 메뉴를 찾을 수 있게 정리했습니다."),
        HistoryEntry(date: "2026-11-12", description: "저장 로그인 자동 입력·탭별 번역 엔진"),
        HistoryEntry(date: "2026-11-13", description: "클립보드·개발용 저장 공간 정리"),
        HistoryEntry(date: "2026-11-14", description: "비서와 웹페이지 본문 연동"),
        HistoryEntry(date: "2026-11-15", description: "탭 요약 및 브라우저 창 위치 기억 기능 추가, 웹페이지 확대 단축키 추가"),
        HistoryEntry(date: "2026-11-16", description: "앱 아이콘 업데이트 및 클립보드 히스토리 단축키 추가"),
        HistoryEntry(date: "2026-11-17", description: "다운로드 진행 상태 및 파일 경로 유지 기능 개선"),
        HistoryEntry(date: "2026-11-18", description: "저장된 로그인 정보 제공 기능 추가"),
        HistoryEntry(date: "2026-11-26", description: "통합 주소 명령·테마·타이핑 중 트랙패드 보호 복구"),
        HistoryEntry(date: "2026-11-27", description: "AliExpress 검색 사진 로드 문제 해결"),
        HistoryEntry(date: "2026-11-29", description: "접힌 사이드바에 마우스를 올려 펼치기"),
        HistoryEntry(date: "2026-12-01", description: "한브라 라운지·읽기 화면·프로필 동기화·토렌트·브리핑"),
        HistoryEntry(date: "2026-12-02", description: "외국어 페이지 자동 번역·우클릭 원문"),
        HistoryEntry(date: "2026-12-04", description: "공유 모음 순서 변경·환율/코스피/금·비공개 판매"),
        HistoryEntry(date: "2026-12-05", description: "라운지 관련 버그 수정 및 업데이트"),
        HistoryEntry(date: "2026-12-06", description: "파일 업로드 복구·캡처 스튜디오·반복 캡처·받아쓰기·Mac 저장 공간 관리"),
        HistoryEntry(date: "2026-12-07", description: "북마크 미리보기 유지·시세 차트·판매 목표·로컬 주소 명령·놀이터 로그인"),
        HistoryEntry(date: "2026-12-08", description: "시장 차트 일관성 및 드래그 재정렬 기능 추가"),
        HistoryEntry(date: "2026-12-09", description: "다운로드 재시도·마지막 탭 닫은 뒤 돌아가기·캡처 복사"),
        HistoryEntry(date: "2026-12-10", description: "브라우저 탭별 모바일 디바이스 에뮬레이션 기능 추가"),
        HistoryEntry(date: "2026-12-11", description: "라운지 실시간 위젯 동작 개선 및 제품 개발 히스토리 추가"),
        HistoryEntry(date: "2026-12-12", description: "창 자원 관리·공유 글꼴 개선 및 로그인 후 UniPost 위젯 새로고침"),
        HistoryEntry(date: "2026-12-13", description: "로그인 시 암호화 프로필 자동 동기화, NAS 자동 새로고침, 빠른 키보드 입력·두 번 누르기 단축키 개선"),
        HistoryEntry(date: "2026-12-14", description: "홈 외부 폴더 단축키 동기화, 전체 화면 사이드바 자동 숨김, 탭 유지·하단 중앙 알림·서버 현황 개선"),
        HistoryEntry(date: "2026-12-15", description: "허용된 HTTPS 사이트 위치 처리, 안전한 받아쓰기 대상 감지, NAS 전용 EXAONE 사용 기록 추가"),
        HistoryEntry(date: "2026-12-16", description: "사용량 공백과 측정된 0 값 구분 표시 개선"),
        HistoryEntry(date: "2026-12-17", description: "이미지 자동 번역, 사용량 출처 선택 유지, Google 계정 사이트 자동 입력 통합, 한툴 메뉴 배터리 상태(충전 중 완충까지 시간·사용 중 잔량과 예상 남은 시간) 표시"),
        HistoryEntry(date: "2026-12-19", description: "새 브라우저 창(⌘N)과 탭을 끌어 다른 창으로 옮기거나 새 창으로 분리, ⌘W 두 번으로 홈·라운지에서 창 닫기, 한브라 두 번 누르기가 부를 창(가장 나중/먼저 연 창) 선택")
    ]

    private struct HistoryEntry: Identifiable {
        let date: String
        let description: String

        var id: String {
            date
        }
    }

    private func guideCard<Content: View>(
        iconId: String,
        title: String,
        badge: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HTTIconView(id: iconId, size: 22)
                    Text(title)
                        .font(.headline)
                    Spacer()
                    Text(badge)
                        .font(.caption2.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.accentSoft, in: Capsule())
                        .foregroundStyle(palette.accentStrong)
                }
                Divider()
                content()
            }
            .padding(8)
        }
    }
}
