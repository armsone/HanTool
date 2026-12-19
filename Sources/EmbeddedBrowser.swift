import AppKit
import Foundation
import HTTHTDCore
import UniformTypeIdentifiers

/// HTT 내부에 통합된 HTTHTDCore 브라우저 모듈 인터페이스.
/// - 기존 NSWorkspace 자식 프로세스 실행 대신 모듈 내부로 직접 라우팅한다.
/// - URL 유효성 검증 및 비공개 플래그 거부를 보존한다.
/// - 기존 호출자 API(open, forwardableWebURLs, isEmbeddedRunning)를 온전히 유지한다.
/// - updater 가드는 활성 브라우저 작업/Planner 유무(hasActiveWork)를 점검하여 진행 중인 작업을 절대 자동 강제 종료하지 않는다.

/// 두 번 누르기 대상이 추가 브라우저 창일 때 그 창에서 할 라운지 동작.
public enum AdditionalWindowLoungeAction: Equatable {
    case none
    case toggleIfFrontmost
    case openIfAddressFocused
}

/// HTT 내부에 통합된 브라우저 모듈 인터페이스(메인 액터).
@MainActor
public enum EmbeddedBrowser {
    public static let bundleIdentifier = "com.hanstree.HttpsDown"

    /// '브라우저 열기'. urls가 있으면 유효성을 확인한 뒤 통합 브라우저 모듈로 전달한다.
    public static func open(urls: [URL] = []) {
        // 주소 전달 시 비공개 플래그(--args) 확인
        if !urls.isEmpty, hasUnsupportedPrivateFlag(CommandLine.arguments) {
            showFailure("비공개 모드 옵션은 지원하지 않아 주소를 전달하지 않았습니다.")
            return
        }

        // 이전 앱 중복 실행 확인 및 마이그레이션 점검
        guard UnifiedBrowserManager.shared.ensureReady() else {
            return
        }

        let validURLs = urls.isEmpty ? [] : forwardableURLs(urls)
        MailWindowCoordinator.shared.openBrowserMain(urls: validURLs)
    }

    /// '새 브라우저 창'(⌘N·메뉴). 활성 창은 그대로 두고, 세션·로그인을 공유하는 독립된 브라우저 창을 하나 더 연다.
    public static func openNewWindow() {
        _ = UnifiedBrowserManager.shared.openNewBrowserWindow()
    }

    /// 두 번 누르기 호출용: 열린 한브라 창 중 연 순서 기준(`oldestFirst` 면 가장 먼저, 아니면 가장 나중에 연 창)으로 고른 창이
    /// 추가 브라우저 창이면 그 창을 앞으로 가져오고 주소줄에 포커스한다. 포커스가 어디 있든 같다. 대상이 주 창이거나 열린 창이
    /// 없으면 false(호출한 쪽이 기존 열기 방식을 그대로 쓴다: 창이 없으면 만든다).
    @discardableResult
    public static func openAdditionalInvocationTarget(oldestFirst: Bool, lounge: AdditionalWindowLoungeAction = .none) -> Bool {
        let manager = UnifiedBrowserManager.shared
        guard let window = manager.invocationTargetWindow(oldestFirst: oldestFirst),
              manager.isAdditionalBrowserWindow(window) else { return false }
        // 두 번 누르기가 대상 창에만 가도록, 그 창이 앞에 있을 때의 라운지 동작도 그 창 모델에 한다(주 창은 건드리지 않는다).
        if HanstreePlaygroundStore.shared.isConnected {
            switch lounge {
            case .toggleIfFrontmost:
                if manager.toggleLoungeIfFrontmost(additionalWindow: window) { return true }
            case .openIfAddressFocused:
                if manager.openLoungeIfAddressEditorFocused(additionalWindow: window) { return true }
            case .none:
                break
            }
        }
        return manager.focusAdditionalBrowserWindow(window, closingLounge: lounge == .openIfAddressFocused)
    }

    /// 비서 두 번 누르기 호출용: 호출 대상 창(연 순서 기준)이 추가 브라우저 창이면 그 창에 비서 대화창을 보이고 true.
    /// `toggleClose` 면 그 창에 비서가 이미 보일 때는 닫고 주소줄로 돌아간다. 대상이 주 창이거나 열린 창이 없으면 false(기존 열기 그대로).
    @discardableResult
    public static func openAssistantInAdditionalInvocationTarget(oldestFirst: Bool, toggleClose: Bool) -> Bool {
        let manager = UnifiedBrowserManager.shared
        guard let window = manager.invocationTargetWindow(oldestFirst: oldestFirst),
              manager.isAdditionalBrowserWindow(window) else { return false }
        return manager.showAssistant(inAdditionalWindow: window, toggleClose: toggleClose)
    }

    /// '비서 열기'. 브라우저 창을 전면으로 가져오고 비서 입력창에 포커스한다.
    public static func openAssistant() {
        guard UnifiedBrowserManager.shared.ensureReady() else {
            return
        }
        MailWindowCoordinator.shared.openBrowserAssistant()
    }

    /// 실행 인자(argv0 제외)에 지원하지 않는 비공개 플래그가 있는지 확인.
    private static func hasUnsupportedPrivateFlag(_ arguments: [String]) -> Bool {
        let flags: Set<String> = ["--private", "-private", "--inprivate"]
        return arguments.dropFirst().contains { flags.contains($0.lowercased()) }
    }

    /// 전달 가능한 브라우저 대상 URL(웹 주소 및 안전한 로컬 HTML 파일)을 고른다.
    /// 앞쪽 64개만 검사해 최대 10개까지 허용한다.
    public static func forwardableURLs(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        for url in urls.prefix(64) {
            if let htmlFile = forwardableHTMLFileURL(url) {
                result.append(htmlFile)
            } else if let web = forwardableWebURLs([url]).first {
                result.append(web)
            }
            if result.count == 10 { break }
        }
        return result
    }

    /// 안전하게 열 수 있는 로컬 HTML 파일 URL인지 검증한다:
    /// - file: 스킴 및 로컬 일반 파일 존재
    /// - .html, .htm, .xhtml 확장자 (또는 public.html UTType 적합)
    /// - 읽기 범위는 해당 파일 자체로 한정(디스크 전체나 홈 디렉터리 전체 임의 접근 불가)
    /// - 제어 문자 없음 및 경로 길이 제한(4096자 이하)
    public static func forwardableHTMLFileURL(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let standardized = url.standardizedFileURL.resolvingSymlinksInPath()
        let path = standardized.path
        guard path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return nil
        }
        let ext = standardized.pathExtension.lowercased()
        let isHTML = ext == "html" || ext == "htm" || ext == "xhtml" ||
            (UTType(filenameExtension: ext)?.conforms(to: .html) == true)
        guard isHTML else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return standardized
    }

    /// 전달 가능한 웹 주소만 고른다: http/https, 계정 정보·제어 문자 없음, 주소 4096자·호스트 253자 이하,
    /// 앞쪽 64개만 검사해 최대 10개. 그 밖의 스킴(file·mailto 등)은 무시한다.
    public static func forwardableWebURLs(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        for url in urls.prefix(64) {
            let text = url.absoluteString
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  text.utf8.count <= 4096,
                  !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == " " }),
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.user == nil, components.password == nil,
                  let host = components.host, !host.isEmpty, host.utf8.count <= 253 else { continue }
            result.append(url)
            if result.count == 10 { break }
        }
        return result
    }

    /// 브라우저 모듈 내에서 진행 중인 활성 작업(다운로드/Planner 등)이 있는지 확인 (업데이터 가드용).
    /// 진행 중인 작업이 있으면 업데이트 설치 시 자동 종료하지 않고 사용자에게 완료를 요청한다.
    public static func isEmbeddedRunning() -> Bool {
        UnifiedBrowserManager.shared.hasActiveWork
    }

    private static func showFailure(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "브라우저를 열 수 없습니다"
        alert.informativeText = message
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }
}
