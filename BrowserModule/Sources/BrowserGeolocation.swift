import Foundation
import WebKit
import CoreLocation

/// Bridges `navigator.geolocation` in ordinary HTTPS main frames to CoreLocation on macOS,
/// enforcing `SiteLocationPolicy` and cancelling stale requests on navigation or tab teardown.
/// Also handles user-initiated current-location clicks on desktop Naver Map (`https://map.naver.com/p`)
/// from the isolated `.defaultClient` content world.
@MainActor
final class BrowserGeolocationCoordinator: NSObject, CLLocationManagerDelegate {
    static let handlerName = "hanToolGeolocation"
    static let naverMapLocationHandlerName = "hanToolNaverMapLocation"

    private enum RequestKind {
        case pageGeolocation(watchID: Int?)
        case naverMapButton

        var watchID: Int? {
            if case .pageGeolocation(let watchID) = self { return watchID }
            return nil
        }

        var isNaverMapButton: Bool {
            if case .naverMapButton = self { return true }
            return false
        }
    }

    private struct PendingRequest {
        let id: UUID
        let sessionToken: Int
        let generation: Int
        let origin: SiteLocationOrigin
        let decisionAtRequest: SiteLocationDecision?
        weak var webView: WKWebView?
        let kind: RequestKind
        let highAccuracy: Bool
        let timeoutSeconds: TimeInterval
        let reply: (Any?, String?) -> Void
        var timeoutTask: Task<Void, Never>?
    }

    private weak var model: LoginBrowserModel?
    private var locationManager: CLLocationManager?
    private var pendingRequests: [UUID: PendingRequest] = [:]
    private var grantedWatchIDs: [Int: (sessionToken: Int, generation: Int, origin: SiteLocationOrigin)] = [:]
    private var awaitingAuthorization = false
    private var activeNaverMapFlight: (id: UUID, sessionToken: Int, generation: Int)?
    private var lastNaverMapFinished: (uptime: TimeInterval, sessionToken: Int, generation: Int)?
    nonisolated(unsafe) private var policyObserver: NSObjectProtocol?

    init(model: LoginBrowserModel) {
        self.model = model
        super.init()
        self.policyObserver = NotificationCenter.default.addObserver(
            forName: .siteLocationDecisionDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let storageKey = notification.userInfo?["storageKey"] as? String
            Task { @MainActor [weak self] in
                self?.handlePolicyDidChange(storageKey: storageKey)
            }
        }
    }

    deinit {
        if let policyObserver {
            NotificationCenter.default.removeObserver(policyObserver)
        }
    }

    static func install(into ucc: WKUserContentController, model: LoginBrowserModel, sessionToken: Int) {
        let script = WKUserScript(
            source: pageScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        ucc.addUserScript(script)
        ucc.addScriptMessageHandler(
            GeolocationScriptHandler(model: model, sessionToken: sessionToken),
            contentWorld: .page,
            name: handlerName
        )

        let naverMapScript = WKUserScript(
            source: naverMapClientScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .defaultClient
        )
        ucc.addUserScript(naverMapScript)
        ucc.addScriptMessageHandler(
            GeolocationScriptHandler(model: model, sessionToken: sessionToken),
            contentWorld: .defaultClient,
            name: naverMapLocationHandlerName
        )
    }

    func cancelAll(reasonCode: Int = 3, message: String = "Location request cancelled.") {
        cancelAllRequests(reasonCode: reasonCode, message: message, naverMapNotice: nil)
    }

    private func cancelAllRequests(reasonCode: Int, message: String, naverMapNotice: String?) {
        let requests = pendingRequests
        pendingRequests.removeAll()
        grantedWatchIDs.removeAll()
        awaitingAuthorization = false
        for (_, req) in requests {
            req.timeoutTask?.cancel()
            if req.kind.isNaverMapButton {
                setNoticeIfActive(naverMapNotice, sessionToken: req.sessionToken, generation: req.generation)
            }
            req.reply(Self.errorPayload(code: reasonCode, message: message), nil)
        }
        stopLocationManagerIfIdle()
    }

    func cancelStale(currentSessionToken: Int, currentGeneration: Int) {
        if let activeNaverMapFlight,
           activeNaverMapFlight.sessionToken != currentSessionToken || activeNaverMapFlight.generation != currentGeneration {
            self.activeNaverMapFlight = nil
        }
        let staleIDs = pendingRequests.compactMap { id, req in
            (req.sessionToken != currentSessionToken || req.generation != currentGeneration) ? id : nil
        }
        for id in staleIDs {
            if let req = pendingRequests.removeValue(forKey: id) {
                req.timeoutTask?.cancel()
                req.reply(Self.errorPayload(code: 3, message: "Location request cancelled."), nil)
            }
        }
        grantedWatchIDs = grantedWatchIDs.filter { _, info in
            info.sessionToken == currentSessionToken && info.generation == currentGeneration
        }
        stopLocationManagerIfIdle()
    }

    private func handlePolicyDidChange(storageKey: String?) {
        grantedWatchIDs = grantedWatchIDs.filter { _, info in
            if let storageKey, info.origin.storageKey != storageKey { return true }
            return false
        }
        let affectedIDs = pendingRequests.compactMap { id, req -> UUID? in
            if let storageKey, req.origin.storageKey != storageKey { return nil }
            let current = SiteLocationPolicy.decision(for: req.origin)
            if current == .deny || (current == .ask && req.decisionAtRequest != .ask) {
                return id
            }
            return nil
        }
        for id in affectedIDs {
            finishRequest(
                id: id,
                payload: Self.errorPayload(code: 1, message: "User denied Geolocation."),
                naverMapNotice: "네이버 지도(map.naver.com)의 위치 권한이 변경되어 위치 조회가 취소되었습니다."
            )
        }
    }

    func handleMessage(_ message: WKScriptMessage, sessionToken: Int, replyHandler: @escaping (Any?, String?) -> Void) {
        let isNaverMapMessage: Bool
        if message.name == Self.naverMapLocationHandlerName {
            guard message.world == .defaultClient else {
                replyHandler(Self.errorPayload(code: 1, message: "Geolocation is only available in the active main frame."), nil)
                return
            }
            isNaverMapMessage = true
        } else if message.name == Self.handlerName {
            guard message.world == .page else {
                replyHandler(Self.errorPayload(code: 1, message: "Geolocation is only available in the active main frame."), nil)
                return
            }
            isNaverMapMessage = false
        } else {
            replyHandler(Self.errorPayload(code: 1, message: "Geolocation is only available in the active main frame."), nil)
            return
        }

        guard let model,
              sessionToken == model.sessionToken,
              !model.isShowingHome,
              let wv = model.webView,
              message.webView === wv,
              message.frameInfo.isMainFrame,
              let frameURL = message.frameInfo.request.url,
              let pageURL = wv.url else {
            replyHandler(Self.errorPayload(code: 1, message: "Geolocation is only available in the active main frame."), nil)
            return
        }

        let origin = message.frameInfo.securityOrigin
        let originScheme = origin.protocol.lowercased()
        let frameScheme = frameURL.scheme?.lowercased()
        let pageScheme = pageURL.scheme?.lowercased()
        let originHost = origin.host.lowercased()
        let originPort = origin.port == 0 ? 443 : origin.port
        let framePort = frameURL.port ?? 443
        let pagePort = pageURL.port ?? 443

        guard originScheme == "https",
              frameScheme == "https",
              pageScheme == "https",
              !originHost.isEmpty,
              originHost == frameURL.host?.lowercased(),
              originHost == pageURL.host?.lowercased(),
              frameURL.user == nil, frameURL.password == nil,
              pageURL.user == nil, pageURL.password == nil,
              originPort == framePort,
              originPort == pagePort else {
            if originScheme != "https" && originScheme == frameScheme && originScheme == pageScheme {
                model.notice = "이 브라우저에서는 HTTPS 사이트에서만 현재 위치를 사용할 수 있습니다."
            }
            replyHandler(Self.errorPayload(code: 1, message: "Geolocation requires a valid HTTPS main frame."), nil)
            return
        }

        let capturedGeneration = model.generation
        let body = message.body as? [String: Any] ?? [:]
        if !isNaverMapMessage,
           (body["action"] as? String) == "clearWatch",
           let watchID = (body["watchId"] as? NSNumber)?.intValue {
            grantedWatchIDs.removeValue(forKey: watchID)
            let watchRequestIDs = pendingRequests.compactMap { id, req in
                req.kind.watchID == watchID ? id : nil
            }
            for id in watchRequestIDs {
                finishRequest(id: id, payload: Self.errorPayload(code: 3, message: "Location request cancelled."))
            }
            replyHandler(["ok": true], nil)
            return
        }

        if !isNaverMapMessage, (body["action"] as? String) == "queryPermission" {
            let siteOrigin = SiteLocationOrigin(scheme: "https", host: originHost, port: originPort)
            if let deniedURL = model.geolocationPermissionsPolicyDeniedURL,
               SiteLocationPolicy.origin(for: deniedURL) == siteOrigin {
                replyHandler(["state": "denied"], nil)
                return
            }
            let savedDecision = SiteLocationPolicy.decision(for: siteOrigin)
            if savedDecision == .deny {
                replyHandler(["state": "denied"], nil)
                return
            }
            let authStatus = ensureLocationManager().authorizationStatus
            if authStatus == .denied || authStatus == .restricted {
                replyHandler(["state": "denied"], nil)
                return
            }
            guard savedDecision == .allow,
                  authStatus == .authorizedAlways else {
                replyHandler(["state": "prompt"], nil)
                return
            }
            replyHandler(["state": "granted"], nil)
            return
        }

        guard model.isCurrentActiveBrowser else {
            replyHandler(Self.errorPayload(code: 1, message: "Geolocation is only available in the active main frame."), nil)
            return
        }

        let requestKind: RequestKind
        let highAccuracy: Bool
        let requestedTimeoutSeconds: TimeInterval
        let effectiveReply: (Any?, String?) -> Void

        if isNaverMapMessage {
            guard originHost == "map.naver.com",
                  originPort == 443,
                  Self.isNaverMapLocationPageURL(pageURL),
                  (body["action"] as? String) == "naverMapCurrentLocation",
                  (body["userInitiated"] as? Bool) == true else {
                replyHandler(Self.errorPayload(code: 1, message: "Naver Map location request is only valid on https://map.naver.com/p."), nil)
                return
            }

            let nowUptime = ProcessInfo.processInfo.systemUptime
            if let active = activeNaverMapFlight,
               active.sessionToken == sessionToken,
               active.generation == capturedGeneration {
                replyHandler(Self.errorPayload(code: 3, message: "Location request already in progress."), nil)
                return
            }
            if let last = lastNaverMapFinished,
               last.sessionToken == sessionToken,
               last.generation == capturedGeneration,
               (nowUptime - last.uptime) < 0.4 {
                replyHandler(Self.errorPayload(code: 3, message: "Location request throttled."), nil)
                return
            }

            let flightID = UUID()
            activeNaverMapFlight = (id: flightID, sessionToken: sessionToken, generation: capturedGeneration)
            var didReply = false
            effectiveReply = { [weak self] payload, errorMessage in
                guard !didReply else { return }
                didReply = true
                if let self, self.activeNaverMapFlight?.id == flightID {
                    self.activeNaverMapFlight = nil
                    self.lastNaverMapFinished = (
                        uptime: ProcessInfo.processInfo.systemUptime,
                        sessionToken: sessionToken,
                        generation: capturedGeneration
                    )
                }
                replyHandler(payload, errorMessage)
            }
            requestKind = .naverMapButton
            highAccuracy = true
            requestedTimeoutSeconds = 15.0
        } else {
            effectiveReply = replyHandler
            let watchID = (body["watchId"] as? NSNumber)?.intValue
            requestKind = .pageGeolocation(watchID: watchID)
            highAccuracy = (body["enableHighAccuracy"] as? Bool) ?? false
            let rawTimeoutMs = (body["timeout"] as? NSNumber)?.doubleValue
            if let rawTimeoutMs, rawTimeoutMs.isFinite {
                if rawTimeoutMs <= 0 {
                    replyHandler(Self.errorPayload(code: 3, message: "Location request timed out."), nil)
                    return
                }
                requestedTimeoutSeconds = max(0.05, min(30.0, rawTimeoutMs / 1000.0))
            } else {
                requestedTimeoutSeconds = 15.0
            }
        }

        Task { @MainActor [weak self, weak wv] in
            guard let self, let model = self.model, let wv else {
                effectiveReply(Self.errorPayload(code: 1, message: "Geolocation is only available in the active main frame."), nil)
                return
            }
            let js = "Boolean((document.permissionsPolicy || document.featurePolicy)?.allowsFeature?.('geolocation') ?? true)"
            let policyAllowed: Bool = await withCheckedContinuation { continuation in
                wv.evaluateJavaScript(js, in: message.frameInfo, in: .defaultClient) { (result: Result<Any, Error>) in
                    switch result {
                    case .success(let value):
                        if let allowed = value as? Bool {
                            continuation.resume(returning: allowed)
                        } else {
                            continuation.resume(returning: false)
                        }
                    case .failure:
                        continuation.resume(returning: false)
                    }
                }
            }
            if let deniedURL = model.geolocationPermissionsPolicyDeniedURL,
               SiteLocationPolicy.origin(for: deniedURL) == SiteLocationPolicy.origin(for: pageURL) {
                if requestKind.isNaverMapButton {
                    self.setNoticeIfActive(
                        "이 페이지의 보안 정책(Permissions-Policy)에서 위치 정보 사용이 차단되어 있습니다.",
                        sessionToken: sessionToken,
                        generation: capturedGeneration
                    )
                }
                effectiveReply(Self.errorPayload(code: 1, message: "Geolocation has been disabled in this document by Permissions-Policy."), nil)
                return
            }
            guard policyAllowed else {
                if requestKind.isNaverMapButton {
                    self.setNoticeIfActive(
                        "이 페이지의 보안 정책(Permissions-Policy)에서 위치 정보 사용이 차단되어 있습니다.",
                        sessionToken: sessionToken,
                        generation: capturedGeneration
                    )
                }
                effectiveReply(Self.errorPayload(code: 1, message: "Geolocation has been disabled in this document by Permissions-Policy."), nil)
                return
            }
            let siteOrigin = SiteLocationOrigin(scheme: "https", host: originHost, port: originPort)
            guard model.sessionToken == sessionToken,
                  model.generation == capturedGeneration,
                  model.isCurrentActiveBrowser,
                  !model.isShowingHome,
                  model.webView === wv,
                  let liveURL = wv.url,
                  SiteLocationPolicy.origin(for: liveURL) == siteOrigin,
                  (!requestKind.isNaverMapButton || Self.isNaverMapLocationPageURL(liveURL)) else {
                effectiveReply(Self.errorPayload(code: 3, message: "Location request cancelled."), nil)
                return
            }

            model.locationRequestedGeneration = capturedGeneration

            let savedDecision = SiteLocationPolicy.decision(for: siteOrigin)
            switch savedDecision {
            case .deny:
                if requestKind.isNaverMapButton {
                    self.setNoticeIfActive(
                        "네이버 지도(map.naver.com)의 위치 권한이 차단되어 있습니다. 주소창의 위치 설정에서 허용으로 바꾸거나 Shift+클릭으로 접속위치를 이용하세요.",
                        sessionToken: sessionToken,
                        generation: capturedGeneration
                    )
                }
                effectiveReply(Self.errorPayload(code: 1, message: "User denied Geolocation."), nil)
                return
            case .ask:
                if let watchID = requestKind.watchID,
                   let grantedInfo = self.grantedWatchIDs[watchID],
                   grantedInfo.sessionToken == sessionToken,
                   grantedInfo.generation == capturedGeneration,
                   grantedInfo.origin == siteOrigin {
                    self.beginCoreLocationRequest(
                        sessionToken: sessionToken,
                        generation: capturedGeneration,
                        origin: siteOrigin,
                        decisionAtRequest: savedDecision,
                        webView: wv,
                        kind: requestKind,
                        highAccuracy: highAccuracy,
                        timeoutSeconds: requestedTimeoutSeconds,
                        reply: effectiveReply
                    )
                    return
                }
                model.requestSiteLocationPermission(for: siteOrigin, pageURL: pageURL, generation: capturedGeneration) { [weak self] granted in
                    guard let self, let model = self.model else {
                        effectiveReply(Self.errorPayload(code: 1, message: "User denied Geolocation."), nil)
                        return
                    }
                    guard model.sessionToken == sessionToken,
                          model.generation == capturedGeneration,
                          model.isCurrentActiveBrowser,
                          !model.isShowingHome,
                          model.webView === wv,
                          let liveURL = wv.url,
                          SiteLocationPolicy.origin(for: liveURL) == siteOrigin,
                          (!requestKind.isNaverMapButton || Self.isNaverMapLocationPageURL(liveURL)) else {
                        effectiveReply(Self.errorPayload(code: 3, message: "Location request cancelled."), nil)
                        return
                    }
                    guard granted, SiteLocationPolicy.decision(for: siteOrigin) != .deny else {
                        if requestKind.isNaverMapButton {
                            self.setNoticeIfActive(
                                "네이버 지도의 위치 권한 요청을 허용하지 않아 Mac 현재 위치를 표시할 수 없습니다.",
                                sessionToken: sessionToken,
                                generation: capturedGeneration
                            )
                        }
                        effectiveReply(Self.errorPayload(code: 1, message: "User denied Geolocation."), nil)
                        return
                    }
                    if let watchID = requestKind.watchID {
                        self.grantedWatchIDs[watchID] = (sessionToken: sessionToken, generation: capturedGeneration, origin: siteOrigin)
                    }
                    self.beginCoreLocationRequest(
                        sessionToken: sessionToken,
                        generation: capturedGeneration,
                        origin: siteOrigin,
                        decisionAtRequest: savedDecision,
                        webView: wv,
                        kind: requestKind,
                        highAccuracy: highAccuracy,
                        timeoutSeconds: requestedTimeoutSeconds,
                        reply: effectiveReply
                    )
                }
            case .allow, .none:
                self.beginCoreLocationRequest(
                    sessionToken: sessionToken,
                    generation: capturedGeneration,
                    origin: siteOrigin,
                    decisionAtRequest: savedDecision,
                    webView: wv,
                    kind: requestKind,
                    highAccuracy: highAccuracy,
                    timeoutSeconds: requestedTimeoutSeconds,
                    reply: effectiveReply
                )
            }
        }
    }

    private func beginCoreLocationRequest(
        sessionToken: Int,
        generation: Int,
        origin: SiteLocationOrigin,
        decisionAtRequest: SiteLocationDecision?,
        webView: WKWebView,
        kind: RequestKind,
        highAccuracy: Bool,
        timeoutSeconds: TimeInterval,
        reply: @escaping (Any?, String?) -> Void
    ) {
        let manager = ensureLocationManager()
        let status = manager.authorizationStatus
        if status == .denied || status == .restricted {
            if kind.isNaverMapButton {
                setNoticeIfActive(
                    "macOS 시스템 설정에서 한툴의 위치 서비스 권한이 꺼져 있어 현재 위치를 가져올 수 없습니다.",
                    sessionToken: sessionToken,
                    generation: generation
                )
            }
            reply(Self.errorPayload(code: 1, message: "Location permission denied in macOS."), nil)
            return
        }

        let id = UUID()
        let timeoutTask: Task<Void, Never>? = status == .notDetermined
            ? makeTimeoutTask(id: id, seconds: 30.0)
            : makeTimeoutTask(id: id, seconds: timeoutSeconds)

        pendingRequests[id] = PendingRequest(
            id: id,
            sessionToken: sessionToken,
            generation: generation,
            origin: origin,
            decisionAtRequest: decisionAtRequest,
            webView: webView,
            kind: kind,
            highAccuracy: highAccuracy,
            timeoutSeconds: timeoutSeconds,
            reply: reply,
            timeoutTask: timeoutTask
        )

        manager.desiredAccuracy = hasAnyHighAccuracyRequest
            ? kCLLocationAccuracyBest
            : kCLLocationAccuracyHundredMeters

        if status == .notDetermined {
            if !awaitingAuthorization {
                awaitingAuthorization = true
                manager.requestWhenInUseAuthorization()
            }
        } else {
            manager.startUpdatingLocation()
        }
    }

    private func makeTimeoutTask(id: UUID, seconds: TimeInterval) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            let nanos = UInt64(max(0.05, seconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard let self, !Task.isCancelled else { return }
            self.finishRequest(
                id: id,
                payload: Self.errorPayload(code: 3, message: "Location request timed out."),
                naverMapNotice: "Mac 현재 위치를 확인하는 시간이 초과되었습니다. 잠시 후 다시 시도하거나 Shift+클릭으로 접속위치를 이용하세요."
            )
        }
    }

    private var hasAnyHighAccuracyRequest: Bool {
        pendingRequests.values.contains { $0.highAccuracy }
    }

    private func ensureLocationManager() -> CLLocationManager {
        if let locationManager {
            return locationManager
        }
        let manager = CLLocationManager()
        manager.delegate = self
        locationManager = manager
        return manager
    }

    private func stopLocationManagerIfIdle() {
        if pendingRequests.isEmpty {
            locationManager?.stopUpdatingLocation()
            awaitingAuthorization = false
        }
    }

    private func setNoticeIfActive(_ notice: String?, sessionToken: Int, generation: Int) {
        guard let notice,
              let model,
              model.isCurrentActiveBrowser,
              model.sessionToken == sessionToken,
              model.generation == generation,
              !model.isShowingHome else {
            return
        }
        model.notice = notice
    }

    private func finishRequest(id: UUID, payload: [String: Any], naverMapNotice: String? = nil) {
        guard let req = pendingRequests.removeValue(forKey: id) else { return }
        req.timeoutTask?.cancel()
        if req.kind.isNaverMapButton {
            setNoticeIfActive(naverMapNotice, sessionToken: req.sessionToken, generation: req.generation)
        }
        req.reply(payload, nil)
        stopLocationManagerIfIdle()
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self, self.locationManager === manager, manager.delegate === self else { return }
            let status = manager.authorizationStatus
            switch status {
            case .notDetermined:
                break
            case .denied, .restricted:
                self.cancelAllRequests(
                    reasonCode: 1,
                    message: "Location permission denied in macOS.",
                    naverMapNotice: "macOS 시스템 설정에서 한툴의 위치 서비스 권한이 꺼져 있어 현재 위치를 가져올 수 없습니다."
                )
            case .authorizedAlways:
                self.awaitingAuthorization = false
                if !self.pendingRequests.isEmpty {
                    for id in Array(self.pendingRequests.keys) {
                        if let req = self.pendingRequests[id] {
                            req.timeoutTask?.cancel()
                            self.pendingRequests[id]?.timeoutTask = self.makeTimeoutTask(id: id, seconds: req.timeoutSeconds)
                        }
                    }
                    manager.desiredAccuracy = self.hasAnyHighAccuracyRequest
                        ? kCLLocationAccuracyBest
                        : kCLLocationAccuracyHundredMeters
                    manager.startUpdatingLocation()
                }
            @unknown default:
                self.cancelAllRequests(
                    reasonCode: 2,
                    message: "Location authorization unavailable.",
                    naverMapNotice: "현재 Mac의 위치 정보를 가져올 수 없습니다. Wi-Fi 또는 위치 서비스 상태를 확인해 주세요."
                )
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            guard let self, self.locationManager === manager, manager.delegate === self, !self.pendingRequests.isEmpty else { return }
            guard let latest = locations.last(where: {
                CLLocationCoordinate2DIsValid($0.coordinate)
                    && !$0.coordinate.latitude.isNaN
                    && !$0.coordinate.longitude.isNaN
                    && $0.horizontalAccuracy >= 0
            }) else { return }
            let readyIDs = Array(self.pendingRequests.keys)
            var standardPayload: [String: Any]?
            var naverMapPayload: [String: Any]?
            for id in readyIDs {
                guard let req = self.pendingRequests[id] else { continue }
                guard let model = self.model,
                      model.sessionToken == req.sessionToken,
                      model.generation == req.generation,
                      model.isCurrentActiveBrowser,
                      !model.isShowingHome,
                      let wv = model.webView,
                      wv === req.webView,
                      let liveURL = wv.url,
                      let liveOrigin = SiteLocationPolicy.origin(for: liveURL),
                      liveOrigin == req.origin,
                      liveOrigin.scheme == "https",
                      (!req.kind.isNaverMapButton || Self.isNaverMapLocationPageURL(liveURL)) else {
                    self.finishRequest(id: id, payload: Self.errorPayload(code: 3, message: "Location request cancelled."))
                    continue
                }
                let currentDecision = SiteLocationPolicy.decision(for: req.origin)
                if currentDecision == .deny || (currentDecision == .ask && req.decisionAtRequest != .ask) {
                    self.finishRequest(
                        id: id,
                        payload: Self.errorPayload(code: 1, message: "User denied Geolocation."),
                        naverMapNotice: "네이버 지도(map.naver.com)의 위치 권한이 차단되어 있습니다. 주소창의 위치 설정에서 허용으로 바꾸거나 Shift+클릭으로 접속위치를 이용하세요."
                    )
                    continue
                }
                if req.kind.isNaverMapButton {
                    let payload = naverMapPayload ?? Self.naverMapPayload(from: latest)
                    naverMapPayload = payload
                    self.finishRequest(id: id, payload: payload)
                } else {
                    let payload = standardPayload ?? Self.positionPayload(from: latest)
                    standardPayload = payload
                    self.finishRequest(id: id, payload: payload)
                }
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.locationManager === manager, manager.delegate === self, !self.pendingRequests.isEmpty else { return }
            if let clError = error as? CLError {
                if clError.code == .locationUnknown {
                    return
                }
                if clError.code == .denied {
                    self.cancelAllRequests(
                        reasonCode: 1,
                        message: "Location permission denied in macOS.",
                        naverMapNotice: "macOS 시스템 설정에서 한툴의 위치 서비스 권한이 꺼져 있어 현재 위치를 가져올 수 없습니다."
                    )
                    return
                }
            }
            self.cancelAllRequests(
                reasonCode: 2,
                message: "Location unavailable.",
                naverMapNotice: "현재 Mac의 위치 정보를 가져올 수 없습니다. Wi-Fi 또는 위치 서비스 상태를 확인해 주세요."
            )
        }
    }

    private static func isNaverMapLocationPageURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "map.naver.com",
              url.user == nil,
              url.password == nil,
              (url.port ?? 443) == 443 else {
            return false
        }
        let path = url.path
        return path == "/p" || path.hasPrefix("/p/")
    }

    private static func formattedCoordinate(_ value: CLLocationDegrees) -> String {
        let rounded = (value * 100_000.0).rounded() / 100_000.0
        let clean = rounded == 0 ? 0.0 : rounded
        return String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), clean)
    }

    private static func naverMapPayload(from location: CLLocation) -> [String: Any] {
        [
            "ok": true,
            "lat": formattedCoordinate(location.coordinate.latitude),
            "lng": formattedCoordinate(location.coordinate.longitude)
        ]
    }

    private static func positionPayload(from location: CLLocation) -> [String: Any] {
        var coords: [String: Any] = [
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy
        ]
        if location.verticalAccuracy >= 0 {
            coords["altitude"] = location.altitude
            coords["altitudeAccuracy"] = location.verticalAccuracy
        }
        if location.course >= 0 {
            coords["heading"] = location.course
        }
        if location.speed >= 0 {
            coords["speed"] = location.speed
        }
        return [
            "ok": true,
            "coords": coords,
            "timestamp": Int64((location.timestamp.timeIntervalSince1970 * 1000.0).rounded())
        ]
    }

    private static func errorPayload(code: Int, message: String) -> [String: Any] {
        [
            "ok": false,
            "code": code,
            "message": message
        ]
    }

    private static let pageScriptSource = #"""
    (() => {
        const handlerName = 'hanToolGeolocation';
        if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers[handlerName]) {
            return;
        }
        const nav = window.navigator;
        if (!nav) return;

        function isPolicyAllowed() {
            if (window.isSecureContext === false) return false;
            try {
                const policy = document.permissionsPolicy || document.featurePolicy;
                if (policy && typeof policy.allowsFeature === 'function') {
                    return policy.allowsFeature('geolocation') !== false;
                }
            } catch (_) {}
            return true;
        }

        function normalizeOptions(options) {
            const opts = (options && typeof options === 'object') ? options : {};
            const out = { enableHighAccuracy: Boolean(opts.enableHighAccuracy) };
            if (typeof opts.timeout === 'number' && Number.isFinite(opts.timeout)) {
                out.timeout = Math.max(0, opts.timeout);
            }
            return out;
        }

        function makeError(code, message) {
            return {
                code: code,
                message: message || '',
                PERMISSION_DENIED: 1,
                POSITION_UNAVAILABLE: 2,
                TIMEOUT: 3
            };
        }

        function requestNative(options, onSuccess, onError, watchId) {
            if (typeof onSuccess !== 'function') {
                throw new TypeError('Failed to execute geolocation: callback is not a function.');
            }
            if (!isPolicyAllowed()) {
                if (typeof onError === 'function') {
                    queueMicrotask(() => onError(makeError(1, 'Geolocation has been disabled in this document by Permissions-Policy.')));
                }
                return;
            }
            const payload = normalizeOptions(options);
            if (typeof watchId === 'number') {
                payload.watchId = watchId;
            }
            window.webkit.messageHandlers[handlerName].postMessage(payload).then((res) => {
                if (res && res.ok && res.coords) {
                    onSuccess({
                        coords: {
                            latitude: res.coords.latitude,
                            longitude: res.coords.longitude,
                            altitude: res.coords.altitude ?? null,
                            accuracy: res.coords.accuracy,
                            altitudeAccuracy: res.coords.altitudeAccuracy ?? null,
                            heading: res.coords.heading ?? null,
                            speed: res.coords.speed ?? null
                        },
                        timestamp: res.timestamp || Date.now()
                    });
                } else if (typeof onError === 'function') {
                    onError(makeError((res && res.code) || 2, (res && res.message) || 'Location unavailable.'));
                }
            }).catch(() => {
                if (typeof onError === 'function') {
                    onError(makeError(2, 'Location unavailable.'));
                }
            });
        }

        let nextWatchId = 1;
        const activeWatches = new Map();

        const geo = {
            getCurrentPosition(successCallback, errorCallback, options) {
                requestNative(options, successCallback, errorCallback);
            },
            watchPosition(successCallback, errorCallback, options) {
                if (typeof successCallback !== 'function') {
                    throw new TypeError('Failed to execute watchPosition: callback is not a function.');
                }
                const id = nextWatchId++;
                const state = { cancelled: false, timer: null };
                activeWatches.set(id, state);

                const poll = () => {
                    if (state.cancelled) return;
                    requestNative(
                        options,
                        (pos) => {
                            if (state.cancelled) return;
                            successCallback(pos);
                            if (!state.cancelled) {
                                state.timer = setTimeout(poll, 5000);
                            }
                        },
                        (err) => {
                            if (state.cancelled) return;
                            if (typeof errorCallback === 'function') errorCallback(err);
                            if (!state.cancelled && err && err.code !== 1) {
                                state.timer = setTimeout(poll, 5000);
                            } else {
                                activeWatches.delete(id);
                                state.cancelled = true;
                            }
                        },
                        id
                    );
                };
                poll();
                return id;
            },
            clearWatch(watchId) {
                const state = activeWatches.get(watchId);
                if (!state) return;
                state.cancelled = true;
                if (state.timer !== null) {
                    clearTimeout(state.timer);
                    state.timer = null;
                }
                activeWatches.delete(watchId);
                try {
                    window.webkit.messageHandlers[handlerName].postMessage({ action: 'clearWatch', watchId }).catch(() => {});
                } catch (_) {}
            }
        };

        try {
            Object.defineProperty(nav, 'geolocation', {
                configurable: true,
                enumerable: true,
                get: () => geo
            });
        } catch (_) {
            try {
                if (nav.geolocation) {
                    nav.geolocation.getCurrentPosition = geo.getCurrentPosition;
                    nav.geolocation.watchPosition = geo.watchPosition;
                    nav.geolocation.clearWatch = geo.clearWatch;
                }
            } catch (_) {}
        }

        if (nav.permissions && typeof nav.permissions.query === 'function') {
            const origQuery = nav.permissions.query.bind(nav.permissions);
            nav.permissions.query = function(descriptor) {
                if (descriptor && descriptor.name === 'geolocation') {
                    if (!isPolicyAllowed()) {
                        return Promise.resolve({
                            name: 'geolocation',
                            state: 'denied',
                            onchange: null,
                            addEventListener() {},
                            removeEventListener() {},
                            dispatchEvent() { return true; }
                        });
                    }
                    return window.webkit.messageHandlers[handlerName]
                        .postMessage({ action: 'queryPermission' })
                        .then((res) => ({
                            name: 'geolocation',
                            state: (res && res.state) || 'prompt',
                            onchange: null,
                            addEventListener() {},
                            removeEventListener() {},
                            dispatchEvent() { return true; }
                        }))
                        .catch(() => ({
                            name: 'geolocation',
                            state: 'prompt',
                            onchange: null,
                            addEventListener() {},
                            removeEventListener() {},
                            dispatchEvent() { return true; }
                        }));
                }
                return origQuery(descriptor);
            };
        }
    })();
    """#

    private static let naverMapClientScriptSource = #"""
    (() => {
        const handlerName = 'hanToolNaverMapLocation';
        if (window.top !== window) return;
        if (window.location.protocol !== 'https:' ||
            window.location.hostname.toLowerCase() !== 'map.naver.com' ||
            (window.location.port !== '' && window.location.port !== '443') ||
            window.location.origin !== 'https://map.naver.com') {
            return;
        }
        if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers[handlerName]) {
            return;
        }

        const TOOLTIP_TEXT = '한툴 · Mac 현재 위치를 네이버 지도에 표시 (Shift+클릭은 접속위치)';
        const originalTitles = new WeakMap();
        let inFlight = false;
        let tooltipTimer = null;
        let observer = null;

        function isTargetPath() {
            const path = window.location.pathname;
            return path === '/p' || path.startsWith('/p/');
        }

        function isTargetLocationButton(btn) {
            if (!(btn instanceof Element) || btn.tagName !== 'BUTTON') return false;
            if (!btn.classList.contains('btn_location')) return false;
            const blinds = btn.querySelectorAll('.blind');
            for (const el of blinds) {
                if ((el.textContent || '').trim() === '접속위치') {
                    return true;
                }
            }
            return false;
        }

        function findTargetLocationButton(target) {
            const el = target instanceof Element ? target : (target && target.parentElement);
            if (!el) return null;
            const btn = el.closest('button.btn_location');
            if (!btn || !isTargetLocationButton(btn)) return null;
            return btn;
        }

        function syncTooltips() {
            tooltipTimer = null;
            const active = isTargetPath();
            const buttons = document.querySelectorAll('button.btn_location');
            for (const btn of buttons) {
                if (active && isTargetLocationButton(btn)) {
                    if (!originalTitles.has(btn)) {
                        originalTitles.set(btn, btn.hasAttribute('title') ? btn.getAttribute('title') : null);
                    }
                    if (btn.getAttribute('title') !== TOOLTIP_TEXT) {
                        btn.setAttribute('title', TOOLTIP_TEXT);
                    }
                } else if (originalTitles.has(btn)) {
                    const prev = originalTitles.get(btn);
                    originalTitles.delete(btn);
                    if (prev === null) {
                        btn.removeAttribute('title');
                    } else {
                        btn.setAttribute('title', prev);
                    }
                }
            }
        }

        function scheduleTooltipSync() {
            if (tooltipTimer !== null) return;
            tooltipTimer = window.setTimeout(syncTooltips, 120);
        }

        function ensureObserver() {
            const root = document.documentElement || document.body;
            if (!root) return;
            if (!observer && typeof MutationObserver === 'function') {
                observer = new MutationObserver(() => {
                    scheduleTooltipSync();
                });
                observer.observe(root, { childList: true, subtree: true });
            }
            syncTooltips();
        }

        function isValidCoordinateString(value, maxAbs) {
            if (typeof value !== 'string' || !/^-?\d+(?:\.\d{1,5})?$/.test(value)) {
                return false;
            }
            const num = Number(value);
            return Number.isFinite(num) && Math.abs(num) <= maxAbs;
        }

        if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', ensureObserver, { once: true });
        } else {
            ensureObserver();
        }
        window.addEventListener('load', ensureObserver, { once: true });
        window.addEventListener('popstate', scheduleTooltipSync, true);
        window.addEventListener('pointerover', (event) => {
            if (isTargetPath() && findTargetLocationButton(event.target)) {
                syncTooltips();
            }
        }, true);
        window.addEventListener('focusin', (event) => {
            if (isTargetPath() && findTargetLocationButton(event.target)) {
                syncTooltips();
            }
        }, true);

        window.addEventListener('click', (event) => {
            if (!event.isTrusted || event.shiftKey) return;
            if (window.top !== window || window.location.origin !== 'https://map.naver.com' || !isTargetPath()) return;

            const btn = findTargetLocationButton(event.target);
            if (!btn) return;
            if (btn.disabled || btn.getAttribute('aria-disabled') === 'true') return;

            event.preventDefault();
            event.stopPropagation();
            event.stopImmediatePropagation();

            if (inFlight) return;
            inFlight = true;

            window.webkit.messageHandlers[handlerName].postMessage({
                action: 'naverMapCurrentLocation',
                userInitiated: true,
                path: window.location.pathname
            }).then((res) => {
                if (!res || !res.ok) return;
                if (window.top !== window || window.location.origin !== 'https://map.naver.com' || !isTargetPath()) return;
                const lat = typeof res.lat === 'string' ? res.lat : '';
                const lng = typeof res.lng === 'string' ? res.lng : '';
                if (!isValidCoordinateString(lat, 90) || !isValidCoordinateString(lng, 180)) return;

                const params = new URLSearchParams();
                params.set('lat', lat);
                params.set('lng', lng);
                params.set('title', '현재 위치');
                window.location.replace('https://map.naver.com/p?' + params.toString());
            }).catch(() => {
            }).finally(() => {
                inFlight = false;
            });
        }, true);
    })();
    """#
}

@MainActor
private final class GeolocationScriptHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var model: LoginBrowserModel?
    let sessionToken: Int

    init(model: LoginBrowserModel, sessionToken: Int) {
        self.model = model
        self.sessionToken = sessionToken
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let model else {
            replyHandler(["ok": false, "code": 3, "message": "Tab closed."], nil)
            return
        }
        model.geolocationCoordinator.handleMessage(message, sessionToken: sessionToken, replyHandler: replyHandler)
    }
}
