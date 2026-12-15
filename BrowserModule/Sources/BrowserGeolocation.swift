import Foundation
import WebKit
import CoreLocation

/// Bridges `navigator.geolocation` in ordinary HTTPS main frames to CoreLocation on macOS,
/// enforcing `SiteLocationPolicy` and cancelling stale requests on navigation or tab teardown.
@MainActor
final class BrowserGeolocationCoordinator: NSObject, CLLocationManagerDelegate {
    static let handlerName = "hanToolGeolocation"

    private struct PendingRequest {
        let id: UUID
        let sessionToken: Int
        let generation: Int
        let origin: SiteLocationOrigin
        let decisionAtRequest: SiteLocationDecision?
        weak var webView: WKWebView?
        let watchID: Int?
        let highAccuracy: Bool
        let reply: (Any?, String?) -> Void
        var timeoutTask: Task<Void, Never>?
    }

    private weak var model: LoginBrowserModel?
    private var locationManager: CLLocationManager?
    private var pendingRequests: [UUID: PendingRequest] = [:]
    private var grantedWatchIDs: [Int: (sessionToken: Int, generation: Int, origin: SiteLocationOrigin)] = [:]
    private var awaitingAuthorization = false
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
    }

    func cancelAll(reasonCode: Int = 3, message: String = "Location request cancelled.") {
        let requests = pendingRequests
        pendingRequests.removeAll()
        grantedWatchIDs.removeAll()
        awaitingAuthorization = false
        for (_, req) in requests {
            req.timeoutTask?.cancel()
            req.reply(Self.errorPayload(code: reasonCode, message: message), nil)
        }
        stopLocationManagerIfIdle()
    }

    func cancelStale(currentSessionToken: Int, currentGeneration: Int) {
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
            finishRequest(id: id, payload: Self.errorPayload(code: 1, message: "User denied Geolocation."))
        }
    }

    func handleMessage(_ message: WKScriptMessage, sessionToken: Int, replyHandler: @escaping (Any?, String?) -> Void) {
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
        if (body["action"] as? String) == "clearWatch",
           let watchID = (body["watchId"] as? NSNumber)?.intValue {
            grantedWatchIDs.removeValue(forKey: watchID)
            let watchRequestIDs = pendingRequests.compactMap { id, req in
                req.watchID == watchID ? id : nil
            }
            for id in watchRequestIDs {
                finishRequest(id: id, payload: Self.errorPayload(code: 3, message: "Location request cancelled."))
            }
            replyHandler(["ok": true], nil)
            return
        }

        Task { @MainActor [weak self, weak wv] in
            guard let self, let model = self.model, let wv else {
                replyHandler(Self.errorPayload(code: 1, message: "Geolocation is only available in the active main frame."), nil)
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
            if let deniedURL = model.geolocationPermissionsPolicyDeniedURL, deniedURL == pageURL {
                replyHandler(Self.errorPayload(code: 1, message: "Geolocation has been disabled in this document by Permissions-Policy."), nil)
                return
            }
            guard policyAllowed else {
                replyHandler(Self.errorPayload(code: 1, message: "Geolocation has been disabled in this document by Permissions-Policy."), nil)
                return
            }
            guard model.sessionToken == sessionToken,
                  model.generation == capturedGeneration,
                  !model.isShowingHome,
                  model.webView === wv,
                  wv.url == pageURL else {
                replyHandler(Self.errorPayload(code: 3, message: "Location request cancelled."), nil)
                return
            }

            model.locationRequestedGeneration = capturedGeneration
            let siteOrigin = SiteLocationOrigin(scheme: "https", host: originHost, port: originPort)
            let watchID = (body["watchId"] as? NSNumber)?.intValue
            let highAccuracy = (body["enableHighAccuracy"] as? Bool) ?? false
            let rawTimeoutMs = (body["timeout"] as? NSNumber)?.doubleValue
            let requestedTimeoutSeconds: TimeInterval
            if let rawTimeoutMs, rawTimeoutMs.isFinite {
                if rawTimeoutMs <= 0 {
                    replyHandler(Self.errorPayload(code: 3, message: "Location request timed out."), nil)
                    return
                }
                requestedTimeoutSeconds = min(4.0, rawTimeoutMs / 1000.0)
            } else {
                requestedTimeoutSeconds = 4.0
            }

            let savedDecision = SiteLocationPolicy.decision(for: siteOrigin)
            switch savedDecision {
            case .deny:
                replyHandler(Self.errorPayload(code: 1, message: "User denied Geolocation."), nil)
                return
            case .ask:
                if let watchID,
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
                        watchID: watchID,
                        highAccuracy: highAccuracy,
                        timeoutSeconds: requestedTimeoutSeconds,
                        reply: replyHandler
                    )
                    return
                }
                model.requestSiteLocationPermission(for: siteOrigin, pageURL: pageURL, generation: capturedGeneration) { [weak self] granted in
                    guard let self, let model = self.model else {
                        replyHandler(Self.errorPayload(code: 1, message: "User denied Geolocation."), nil)
                        return
                    }
                    guard granted,
                          model.sessionToken == sessionToken,
                          model.generation == capturedGeneration,
                          !model.isShowingHome,
                          model.webView === wv,
                          wv.url == pageURL,
                          SiteLocationPolicy.decision(for: siteOrigin) != .deny else {
                        replyHandler(Self.errorPayload(code: 1, message: "User denied Geolocation."), nil)
                        return
                    }
                    if let watchID {
                        self.grantedWatchIDs[watchID] = (sessionToken: sessionToken, generation: capturedGeneration, origin: siteOrigin)
                    }
                    self.beginCoreLocationRequest(
                        sessionToken: sessionToken,
                        generation: capturedGeneration,
                        origin: siteOrigin,
                        decisionAtRequest: savedDecision,
                        webView: wv,
                        watchID: watchID,
                        highAccuracy: highAccuracy,
                        timeoutSeconds: requestedTimeoutSeconds,
                        reply: replyHandler
                    )
                }
            case .allow, .none:
                self.beginCoreLocationRequest(
                    sessionToken: sessionToken,
                    generation: capturedGeneration,
                    origin: siteOrigin,
                    decisionAtRequest: savedDecision,
                    webView: wv,
                    watchID: watchID,
                    highAccuracy: highAccuracy,
                    timeoutSeconds: requestedTimeoutSeconds,
                    reply: replyHandler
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
        watchID: Int?,
        highAccuracy: Bool,
        timeoutSeconds: TimeInterval,
        reply: @escaping (Any?, String?) -> Void
    ) {
        let manager = ensureLocationManager()
        let status = manager.authorizationStatus
        if status == .denied || status == .restricted {
            reply(Self.errorPayload(code: 1, message: "Location permission denied in macOS."), nil)
            return
        }

        let id = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard let self, !Task.isCancelled else { return }
            self.finishRequest(id: id, payload: Self.errorPayload(code: 3, message: "Location request timed out."))
        }

        pendingRequests[id] = PendingRequest(
            id: id,
            sessionToken: sessionToken,
            generation: generation,
            origin: origin,
            decisionAtRequest: decisionAtRequest,
            webView: webView,
            watchID: watchID,
            highAccuracy: highAccuracy,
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

    private func finishRequest(id: UUID, payload: [String: Any]) {
        guard let req = pendingRequests.removeValue(forKey: id) else { return }
        req.timeoutTask?.cancel()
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
                self.cancelAll(reasonCode: 1, message: "Location permission denied in macOS.")
            case .authorizedAlways, .authorizedWhenInUse:
                self.awaitingAuthorization = false
                if !self.pendingRequests.isEmpty {
                    manager.desiredAccuracy = self.hasAnyHighAccuracyRequest
                        ? kCLLocationAccuracyBest
                        : kCLLocationAccuracyHundredMeters
                    manager.startUpdatingLocation()
                }
            @unknown default:
                self.cancelAll(reasonCode: 2, message: "Location authorization unavailable.")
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
            let payload = Self.positionPayload(from: latest)
            for id in readyIDs {
                guard let req = self.pendingRequests[id] else { continue }
                guard let model = self.model,
                      model.sessionToken == req.sessionToken,
                      model.generation == req.generation,
                      !model.isShowingHome,
                      let wv = model.webView,
                      wv === req.webView,
                      let liveURL = wv.url,
                      let liveOrigin = SiteLocationPolicy.origin(for: liveURL),
                      liveOrigin == req.origin,
                      liveOrigin.scheme == "https" else {
                    self.finishRequest(id: id, payload: Self.errorPayload(code: 3, message: "Location request cancelled."))
                    continue
                }
                let currentDecision = SiteLocationPolicy.decision(for: req.origin)
                if currentDecision == .deny || (currentDecision == .ask && req.decisionAtRequest != .ask) {
                    self.finishRequest(id: id, payload: Self.errorPayload(code: 1, message: "User denied Geolocation."))
                    continue
                }
                self.finishRequest(id: id, payload: payload)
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
                    self.cancelAll(reasonCode: 1, message: "Location permission denied in macOS.")
                    return
                }
            }
            self.cancelAll(reasonCode: 2, message: "Location unavailable.")
        }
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
        if (!nav || !nav.geolocation) return;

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
                nav.geolocation.getCurrentPosition = geo.getCurrentPosition;
                nav.geolocation.watchPosition = geo.watchPosition;
                nav.geolocation.clearWatch = geo.clearWatch;
            } catch (_) {}
        }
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
