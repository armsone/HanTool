import SwiftUI
import WebKit
import AppKit
import HTTThemeCore

/// A saved per-site geolocation decision. The absence of a value means the default "allow"; `ask` is an explicit
/// stored choice because it must be remembered, while a stored `allow` would be redundant.
enum SiteLocationDecision: String, Equatable {
    case allow
    case deny
    case ask
}

extension Notification.Name {
    /// Posted whenever a stored site-location decision changes, so every tab's menu follows the shared choice.
    static let siteLocationDecisionDidChange = Notification.Name("com.local.screentranslator.siteLocationDecisionDidChange")
}

/// Presentation state for the location control of the current page.
enum SiteLocationStatus: Equatable {
    case unavailable
    case unsupported
    case ask
    case allowed
    case denied
}

/// A normalized http(s) origin. The host is lower-cased and the port is the effective port (443 for https).
struct SiteLocationOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int

    var storageKey: String {
        "\(scheme.lowercased())|\(host.lowercased())|\(port)"
    }

    var displayHost: String {
        let defaultPort = scheme.lowercased() == "https" ? 443 : 80
        return port == defaultPort ? host : "\(host):\(port)"
    }
}

/// Persists only an explicit deny or ask choice; the absence of a stored value is the default "allow".
enum SiteLocationPolicy {
    private static let defaultsPrefix = "com.local.screentranslator.siteLocationDecision.v1."

    static func origin(for url: URL) -> SiteLocationOrigin? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return SiteLocationOrigin(scheme: scheme, host: host, port: port)
    }

    static func decision(for origin: SiteLocationOrigin) -> SiteLocationDecision? {
        // Location decisions are meaningful (and stored) for secure pages only. A value left by an older build is
        // ignored rather than promoted for an insecure origin.
        guard origin.scheme == "https" else { return nil }
        guard let value = UserDefaults.standard.string(forKey: defaultsPrefix + origin.storageKey) else { return nil }
        return SiteLocationDecision(rawValue: value)
    }

    @discardableResult
    static func set(_ choice: SiteLocationDecision?, for origin: SiteLocationOrigin) -> SiteLocationDecision? {
        let previous = decision(for: origin)
        guard origin.scheme == "https" else { return previous }
        let key = defaultsPrefix + origin.storageKey
        let normalized = choice ?? .allow
        let current = UserDefaults.standard.string(forKey: key)
        let changed: Bool
        if normalized == .allow {
            // Allow is the default, so choosing it removes any stored value instead of writing one.
            changed = current != nil
            if changed { UserDefaults.standard.removeObject(forKey: key) }
        } else {
            changed = current != normalized.rawValue
            if changed { UserDefaults.standard.set(normalized.rawValue, forKey: key) }
        }
        if changed {
            NotificationCenter.default.post(
                name: .siteLocationDecisionDidChange,
                object: nil,
                userInfo: ["storageKey": origin.storageKey]
            )
        }
        return previous
    }

    static func status(for origin: SiteLocationOrigin) -> SiteLocationStatus {
        guard origin.scheme == "https" else { return .unsupported }
        switch decision(for: origin) {
        case .allow: return .allowed
        case .deny: return .denied
        case .ask: return .ask
        case nil: return .allowed
        }
    }
}

/// The address bar's location control: a site-scoped menu (allow / deny / ask every time) that keeps no coordinates.
struct SiteLocationMenu: View {
    @ObservedObject var model: LoginBrowserModel
    @Environment(\.bkPalette) private var palette

    private var origin: SiteLocationOrigin? { model.locationOrigin }
    private var status: SiteLocationStatus { model.locationStatus }
    private var supportsHTTPS: Bool { origin?.scheme == "https" }

    private var iconName: String {
        switch status {
        case .allowed: return "location.fill"
        case .denied: return "location.slash"
        case .unsupported: return "location"
        case .ask, .unavailable: return "location"
        }
    }

    private var iconColor: Color {
        switch status {
        case .allowed: return palette.successColor
        case .denied, .unsupported: return palette.warnColor
        case .ask: return palette.text2Color
        case .unavailable: return palette.mutedColor
        }
    }

    private var detailText: String {
        switch status {
        case .unavailable:
            return "열린 페이지가 없습니다."
        case .unsupported:
            return "HTTPS 사이트에서만 위치 권한을 사용할 수 있습니다."
        case .ask:
            return "위치를 요청할 때마다 확인합니다. 이 선택은 이 사이트에 저장됩니다."
        case .allowed:
            return "이 사이트의 위치 요청을 이 브라우저에서 허용합니다. 차단하지 않은 사이트는 기본 허용 상태입니다."
        case .denied:
            return "이 사이트의 현재 위치 요청을 차단합니다. 이 차단은 이 사이트에 저장됩니다."
        }
    }

    private var helpText: String {
        guard let origin else { return "열린 페이지가 없습니다." }
        switch status {
        case .unsupported:
            return "\(origin.displayHost) 페이지에서는 이 브라우저의 위치 권한을 사용할 수 없습니다. HTTPS 주소에서만 지원됩니다."
        case .allowed:
            return "\(origin.displayHost)의 위치 요청을 이 브라우저에서 허용합니다. 차단하지 않은 사이트는 기본 허용됩니다."
        case .denied:
            return "\(origin.displayHost)의 위치 요청을 차단합니다. 이 차단은 이 사이트에 저장됩니다."
        case .ask:
            return "\(origin.displayHost)는 위치 요청 때마다 확인합니다. 이 선택은 영구 설정이며, 메뉴에서 허용 또는 차단으로 바꿀 수 있습니다."
        case .unavailable:
            return "열린 페이지가 없습니다."
        }
    }

    var body: some View {
        Menu {
            if let origin {
                Text("이 사이트: \(origin.displayHost)")
                Text(detailText)
                if status == .unsupported {
                    Text("이 브라우저는 HTTPS 사이트에서만 현재 위치를 지원합니다.")
                }
                Divider()
                Button(status == .allowed ? "✓ 허용 (기본값)" : "허용 (기본값)") {
                    model.setLocationPermission(.allow, expectedOrigin: origin)
                }
                .disabled(!supportsHTTPS)
                Button(status == .denied ? "✓ 차단" : "차단") {
                    model.setLocationPermission(.deny, expectedOrigin: origin)
                }
                .disabled(!supportsHTTPS)
                Button(status == .ask ? "✓ 매번 묻기" : "매번 묻기") {
                    model.setLocationPermission(.ask, expectedOrigin: origin)
                }
                .disabled(!supportsHTTPS)
            } else {
                Text("열린 페이지가 없습니다.")
                Button("위치 권한") { }
                    .disabled(true)
            }
        } label: {
            Image(systemName: iconName)
                .foregroundColor(iconColor)
                .frame(width: 22, height: 22)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(helpText)
        .accessibilityLabel(helpText)
        // The menu rows are native items built once; tie their identity to the page and its saved choice so a
        // navigation or a decision change never leaves the previous site's rows on screen.
        .id("site-location|\(origin?.storageKey ?? "-")|\(status)")
    }
}

extension LoginBrowserModel {
    /// The page's normalized origin, or nil on the home screen / outside a secure page.
    var locationOrigin: SiteLocationOrigin? {
        guard !isShowingHome, webView != nil, let url = currentURL,
              let origin = SiteLocationPolicy.origin(for: url) else { return nil }
        return origin
    }

    /// The site-specific status shown in the location menu. Reading `locationRevision` makes the menu rebuild when
    /// a decision changes; the stored policy itself remains the source of truth.
    var locationStatus: SiteLocationStatus {
        _ = locationRevision
        guard let origin = locationOrigin else { return .unavailable }
        return SiteLocationPolicy.status(for: origin)
    }

    /// Saves a decision for this page's origin only. Reloads for matching tabs that already requested location are
    /// driven by the `.siteLocationDecisionDidChange` notification so every affected tab updates once without duplicates.
    func setLocationPermission(_ decision: SiteLocationDecision?, expectedOrigin: SiteLocationOrigin? = nil) {
        guard let origin = locationOrigin else { return }
        if let expectedOrigin, expectedOrigin != origin {
            notice = "표시된 페이지와 실제 주소가 달라 위치 설정을 변경하지 않았습니다."
            return
        }
        guard origin.scheme == "https" else {
            notice = "이 브라우저에서는 HTTPS 사이트에서만 현재 위치를 사용할 수 있습니다."
            return
        }
        // The menu was drawn from the displayed URL. Never write a decision for a different live WebView origin.
        guard let wv = webView,
              let liveURL = wv.url,
              let liveOrigin = SiteLocationPolicy.origin(for: liveURL),
              liveOrigin == origin else {
            notice = "표시된 페이지와 실제 주소가 달라 위치 설정을 변경하지 않았습니다."
            return
        }
        let choice = decision ?? .allow
        _ = SiteLocationPolicy.set(choice, for: origin)
    }

    /// The page already asked for location but cannot be reloaded without replaying a POST or an unsafe request.
    /// Keep the tab open so unsaved work is not lost, and explain that saving and refreshing will end ongoing sharing.
    func stopLocationRequestAfterUnrefreshableChange() {
        notice = "위치 차단이 저장되었습니다. 진행 중인 공유를 끝내려면 작성 내용을 저장한 뒤 페이지를 새로고침하세요."
    }

    /// Presents the one-time geolocation permission sheet for `BrowserGeolocationCoordinator`.
    func requestSiteLocationPermission(for origin: SiteLocationOrigin, pageURL: URL,
                                       generation: Int, completion: @escaping (Bool) -> Void) {
        presentLocationPermissionAlert(for: origin, pageURL: pageURL, generation: generation) { decision in
            completion(decision == .grant)
        }
    }

    /// Asks once for the current request. The sheet is intentionally not remembered: a saved choice is applied
    /// directly in the delegate method, so this path always represents "ask every time".
    private func presentLocationPermissionAlert(for origin: SiteLocationOrigin, pageURL: URL,
                                               generation: Int, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard let wv = webView else {
            decisionHandler(.deny)
            return
        }
        let context = (origin: origin, generation: generation, webView: ObjectIdentifier(wv))
        if pendingLocationPermissionSheet != nil {
            if let existing = pendingLocationSheetContext,
               existing.origin == context.origin,
               existing.generation == context.generation,
               existing.webView == context.webView {
                pendingLocationSheetWaiters.append(decisionHandler)
            } else {
                decisionHandler(.deny)
            }
            return
        }
        guard isCurrentActiveBrowser,
              let window = wv.window, window.isVisible else {
            decisionHandler(.deny)
            return
        }
        let alert = NSAlert()
        alert.messageText = "\(origin.displayHost) 사이트의 위치 사용 요청"
        alert.informativeText = "이 사이트가 현재 위치를 요청했습니다. 이번 요청에만 허용하거나 거절할 수 있습니다. 이 선택은 이 사이트에 이미 저장된 '매번 묻기' 설정을 바꾸지 않습니다."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "이번만 허용")
        alert.addButton(withTitle: "거절")
        let capturedWebView = wv
        let sheetWindow = alert.window
        pendingLocationPermissionSheet = sheetWindow
        pendingLocationSheetContext = context
        pendingLocationSheetWaiters = [decisionHandler]
        alert.beginSheetModal(for: window) { [weak self, weak sheetWindow] response in
            guard let self else {
                decisionHandler(.deny)
                return
            }
            guard let sheetWindow, self.pendingLocationPermissionSheet === sheetWindow else {
                return
            }
            self.pendingLocationPermissionSheet = nil
            self.pendingLocationSheetContext = nil
            let waiters = self.pendingLocationSheetWaiters
            self.pendingLocationSheetWaiters.removeAll()
            guard !waiters.isEmpty else { return }

            let finalDecision: WKPermissionDecision
            if response == .alertFirstButtonReturn,
               self.webView === capturedWebView,
               self.generation == generation,
               let liveURL = capturedWebView.url,
               SiteLocationPolicy.origin(for: liveURL) == origin,
               self.isCurrentActiveBrowser,
               SiteLocationPolicy.decision(for: origin) != .deny {
                // Re-check the saved policy after the sheet: a menu decision made while the sheet was open (for example a
                // deny for this origin) must win over the one-time grant button.
                finalDecision = .grant
            } else {
                finalDecision = .deny
            }
            for waiter in waiters {
                waiter(finalDecision)
            }
        }
    }

    /// WKUIDelegate entry point for geolocation. Only a main-frame request whose security origin, request URL and
    /// current page URL all describe the same https origin is eligible; every other request is denied.
    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard webView === self.webView else {
            decisionHandler(.deny)
            return
        }
        guard frame.isMainFrame,
              let requestURL = frame.request.url,
              let pageURL = webView.url else {
            decisionHandler(.deny)
            return
        }

        let originScheme = origin.protocol.lowercased()
        let requestScheme = requestURL.scheme?.lowercased()
        let pageScheme = pageURL.scheme?.lowercased()
        guard originScheme == requestScheme, originScheme == pageScheme else {
            decisionHandler(.deny)
            return
        }
        let originHost = origin.host.lowercased()
        guard !originHost.isEmpty,
              originHost == requestURL.host?.lowercased(),
              originHost == pageURL.host?.lowercased(),
              requestURL.user == nil, requestURL.password == nil,
              pageURL.user == nil, pageURL.password == nil else {
            decisionHandler(.deny)
            return
        }

        // Geolocation is only offered for secure pages. Same-origin http(s) requests get a clear explanation; a
        // cross-origin or malformed request is denied without a user-facing error.
        if originScheme != "https" {
            notice = "이 브라우저에서는 HTTPS 사이트에서만 현재 위치를 사용할 수 있습니다."
            decisionHandler(.deny)
            return
        }

        let originPort = origin.port == 0 ? 443 : origin.port
        let requestPort = requestURL.port ?? 443
        let pagePort = pageURL.port ?? 443
        guard originPort == requestPort, originPort == pagePort else {
            decisionHandler(.deny)
            return
        }

        locationRequestedGeneration = generation
        let locationOrigin = SiteLocationOrigin(scheme: "https", host: originHost, port: originPort)
        // No stored value is the default allow. Only an explicit ask keeps the sheet; an explicit deny blocks the page.
        if let saved = SiteLocationPolicy.decision(for: locationOrigin) {
            switch saved {
            case .allow:
                decisionHandler(.grant)
            case .deny:
                decisionHandler(.deny)
            case .ask:
                presentLocationPermissionAlert(for: locationOrigin, pageURL: pageURL, generation: generation,
                                               decisionHandler: decisionHandler)
            }
        } else {
            decisionHandler(.grant)
        }
    }
}
