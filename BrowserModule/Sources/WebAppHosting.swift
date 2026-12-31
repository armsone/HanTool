// 설치한 웹 앱을 한툴 브라우저의 전용 창으로 열고, 예전에 복사해 둔 실행기를 새 것으로 바꾼다.
// 밖에서 받는 값은 앱 ID(UUID)뿐이며, 주소는 설치가 확인된 앱의 사용자 전용 설정 파일에서만 읽는다.
import AppKit

public enum WebAppHosting {
    public static let scheme = "hantool-webapp"
    /// 실행기 → 한툴이 새로 켜질 때 붙이는 인자(브라우저 주 창을 따로 열지 않는다).
    public static let launchArgument = "--webapp-launch"
    /// 한툴 → 실행기: 전용 창이 닫혔다(object = 앱 ID). WebAppRunner/main.swift 와 같은 이름이어야 한다.
    static let closedNotification = Notification.Name("com.hantool.webapp.window-closed")

    public struct Request: Equatable {
        public let opens: Bool
        public let id: UUID
    }

    /// `hantool-webapp://open|close/<UUID>` 정확히 이 모양만 받는다.
    public static func request(from url: URL) -> Request? {
        guard url.scheme?.lowercased() == scheme,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil, parts.fragment == nil,
              let action = parts.host, action == "open" || action == "close",
              parts.path.hasPrefix("/"), let id = UUID(uuidString: String(parts.path.dropFirst())) else { return nil }
        return Request(opens: action == "open", id: id)
    }

    // MARK: - 설치 확인과 계정 선택

    private static func bundleID(_ id: UUID) -> String { WebAppInstaller.identifierPrefix + id.uuidString }

    /// 응용 프로그램 폴더, 그리고 시스템이 아는 같은 식별자의 위치(옮기거나 복사한 앱). 휴지통은 제외한다.
    private static func installed(_ id: UUID) -> [WebAppLibrary.App] {
        var urls = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID(id))
        urls += NSRunningApplication.runningApplications(withBundleIdentifier: bundleID(id)).compactMap(\.bundleURL)
        var seen: Set<String> = []
        return urls.compactMap { url in
            guard seen.insert(url.resolvingSymlinksInPath().path).inserted, !url.pathComponents.contains(".Trash"),
                  let app = WebAppLibrary.inspect(url), app.bundleID == bundleID(id) else { return nil }
            return app
        }
    }

    private static func configURL(_ app: WebAppLibrary.App) -> URL {
        WebAppInstaller.supportDirectory
            .appendingPathComponent(String(app.bundleID.dropFirst(WebAppInstaller.identifierPrefix.count)) + ".json")
    }

    private static func config(_ app: WebAppLibrary.App) -> [String: Any] {
        guard let data = try? Data(contentsOf: configURL(app)) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    static func usesSeparateAccount(_ app: WebAppLibrary.App) -> Bool { config(app)["account"] as? String == "separate" }

    @MainActor
    static func setSeparateAccount(_ separate: Bool, for app: WebAppLibrary.App) throws {
        try WebAppLibrary.verify(app)
        let url = configURL(app)
        // 기존 설정을 온전히 읽지 못하면 쓰지 않는다(빈 사전으로 덮으면 원본 주소가 지워진다).
        let data = try Data(contentsOf: url)
        guard var values = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let address = values["url"] as? String, BrowserPreferences.validateWebURL(address) != nil else {
            throw WebAppInstaller.Failure(message: "웹 앱 설정을 확인하지 못해 바꾸지 않았습니다. ‘앱으로 설치’를 다시 실행해 주세요.")
        }
        values["account"] = separate ? "separate" : "shared"
        try JSONSerialization.data(withJSONObject: values).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - 전용 창

    #if HTT_HOST
    private struct Hosted {
        weak var window: NSWindow?
        weak var model: AppModel?
        var observer: NSObjectProtocol
    }
    @MainActor private static var windows: [UUID: Hosted] = [:]

    /// 이미 열린 전용 창이 있으면 앞으로, 없으면 새로 만든다. 호출 전에 브라우저 자료 준비가 끝나 있어야 한다.
    @MainActor
    public static func open(_ id: UUID) {
        if let hosted = windows[id], let window = hosted.window, let model = hosted.model,
           BrowserWindowRegistry.shared.model(for: window) === model {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard let app = installed(id).first, let raw = config(app)["url"] as? String,
              let address = BrowserPreferences.validateWebURL(raw) else {
            let alert = NSAlert()
            alert.messageText = "웹 앱을 열 수 없습니다"
            alert.informativeText = "설치된 앱이나 그 설정을 확인하지 못했습니다. ‘앱으로 설치’를 다시 실행해 주세요."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }
        let model = BrowserWindowManager.shared.openWindow(webApp: (id, app.name))
        guard let window = model.browserWindow else { return }
        window.miniwindowImage = WebAppLibrary.icon(of: app)
        forget(id)   // 새 창을 연 뒤에만 예전 관찰자를 뗀다(실패하면 기존 것을 그대로 둔다).
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                              queue: .main) { _ in
            MainActor.assumeIsolated {
                forget(id)
                notifyClosed(id)
            }
        }
        windows[id] = Hosted(window: window, model: model, observer: observer)
        model.openExternalURLs([address])
    }

    @MainActor
    public static func close(_ id: UUID) {
        windows[id]?.window?.performClose(nil)
    }

    @MainActor
    private static func forget(_ id: UUID) {
        if let old = windows.removeValue(forKey: id) { NotificationCenter.default.removeObserver(old.observer) }
    }

    /// 한툴이 끝날 때: 실행기도 함께 끝나게 알린다(실행기가 한툴을 다시 켜지 않는다).
    @MainActor
    public static func hostWillTerminate() {
        windows.keys.forEach(notifyClosed)
    }

    private static func notifyClosed(_ id: UUID) {
        DistributedNotificationCenter.default().postNotificationName(closedNotification, object: id.uuidString,
                                                                     userInfo: nil, deliverImmediately: true)
    }
    #endif

    // MARK: - 예전 실행기 업그레이드

    private static let upgradeQueue = DispatchQueue(label: "com.hantool.webapp.upgrade", qos: .utility)
    @MainActor private static var terminationObserver: NSObjectProtocol?

    /// 한툴 시작 때 한 번 부른다. 실행 중이라 미룬 앱은 그 앱이 종료되면 다시 확인한다.
    @MainActor
    public static func startRunnerUpgrades() {
        guard terminationObserver == nil else { return }
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier?.hasPrefix(WebAppInstaller.identifierPrefix) == true else { return }
            let terminated = app?.bundleURL
            upgradeQueue.asyncAfter(deadline: .now() + 1) { upgradeAll(extra: terminated) }
        }
        upgradeQueue.async { upgradeAll() }
    }

    private static func upgradeAll(extra: URL? = nil) {
        var apps = WebAppLibrary.scan().apps
        let names = (try? FileManager.default.contentsOfDirectory(atPath: WebAppInstaller.supportDirectory.path)) ?? []
        for name in names where name.hasSuffix(".json") {
            if let id = UUID(uuidString: String(name.dropLast(5))) { apps += installed(id) }
        }
        if let extra, let app = WebAppLibrary.inspect(extra) { apps.append(app) }
        var seen: Set<String> = []
        for app in apps where seen.insert(app.url.resolvingSymlinksInPath().path).inserted {
            do { try upgrade(app) }
            catch { NSLog("HanTool web app runner upgrade failed: %@", app.bundleID) }
        }
    }

    private static func version(_ contents: URL) -> (plist: [String: Any], version: Int)? {
        guard let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return nil }
        return (plist, plist[WebAppInstaller.runnerVersionKey] as? Int ?? 1)
    }

    /// 자동 교체는 한툴이 설치하는 응용 프로그램 폴더 안의 앱만 한다. 그 폴더부터 앱까지 링크가 없어야 하고, 다른 앱 안은 안 된다.
    private static func insideInstallRoot(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.pathComponents
        return WebAppLibrary.defaultRoots.contains { root in
            let base = root.standardizedFileURL.pathComponents
            guard path.count > base.count, Array(path.prefix(base.count)) == base,
                  !path[base.count..<(path.count - 1)].contains(where: { $0.lowercased().hasSuffix(".app") }) else { return false }
            return (base.count...path.count).allSatisfy { count in
                var info = stat()
                return lstat(NSString.path(withComponents: Array(path.prefix(count))), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
        }
    }

    /// 이 사용자의 설정과 일치하고 설치 때의 구성 그대로인 앱만 바꾼다(이름이 다르거나 다른 실행 파일이 섞인 앱은 둔다).
    private static func upgradeable(_ app: WebAppLibrary.App, plist: [String: Any]) -> Bool {
        guard insideInstallRoot(app.url), let name = config(app)["name"] as? String,
              plist["CFBundleName"] as? String == name, plist["CFBundleDisplayName"] as? String == name,
              let executables = try? FileManager.default.contentsOfDirectory(
                  atPath: app.url.appendingPathComponent("Contents/MacOS").path)
        else { return false }
        return executables == ["webapp"]
    }

    /// 사본에서 실행 파일을 바꾸고 서명·확인한 뒤 Contents를 한 번에 맞바꾼다. 어느 단계든 실패하면 원래 앱이 남는다.
    /// 식별자(UUID)·아이콘·설정·사이트 저장소는 그대로다.
    private static func upgrade(_ app: WebAppLibrary.App, runner: URL = WebAppInstaller.runnerURL) throws {
        let current = app.url.appendingPathComponent("Contents", isDirectory: true)
        // 세대가 낮거나, 같은 세대인데 CFBundleVersion 만 어긋난 앱만 바꾼다(더 새 것은 낮추지 않고, 맞춘 앱은 다시 바꾸지 않는다).
        guard let installedVersion = version(current),
              installedVersion.version < WebAppInstaller.runnerVersion
                || (installedVersion.version == WebAppInstaller.runnerVersion
                    && installedVersion.plist["CFBundleVersion"] as? String != String(WebAppInstaller.runnerVersion)),
              upgradeable(app, plist: installedVersion.plist), WebAppLibrary.running(app).isEmpty else { return }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: app.url.path) else { throw WebAppLibrary.changed }
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app.url, create: true)
        var keepStaging = false
        defer { if !keepStaging { try? fm.removeItem(at: staging) } }
        let copy = staging.appendingPathComponent(app.url.lastPathComponent, isDirectory: true)
        try fm.copyItem(at: app.url, to: copy)
        guard let copied = WebAppLibrary.inspect(copy), copied.bundleID == app.bundleID,
              copied.identity.plist == app.identity.plist, copied.identity.code == app.identity.code
        else { throw WebAppLibrary.changed }
        let original = copy.appendingPathComponent("Contents", isDirectory: true)
        let executable = original.appendingPathComponent("MacOS/webapp")
        try Data(contentsOf: runner).write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        var plist = installedVersion.plist
        plist[WebAppInstaller.runnerVersionKey] = WebAppInstaller.runnerVersion
        plist["CFBundleVersion"] = String(WebAppInstaller.runnerVersion)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: original.appendingPathComponent("Info.plist"))
        try WebAppIcon.sign(copy)
        guard let upgraded = WebAppLibrary.inspect(copy) else { throw WebAppLibrary.changed }
        try WebAppLibrary.verify(app)
        guard upgradeable(app, plist: installedVersion.plist), WebAppLibrary.running(app).isEmpty else { return }
        guard renamex_np(original.path, current.path, UInt32(RENAME_SWAP)) == 0 else { throw WebAppLibrary.changed }
        // 맞바뀌어 나온 것이 확인한 원래 내용이고, 새 앱이 온전해야 확정한다.
        var info = stat()
        guard lstat(original.path, &info) == 0, "\(info.st_dev):\(info.st_ino)" == app.identity.contents,
              WebAppLibrary.inspect(app.url)?.identity.code == upgraded.identity.code else {
            keepStaging = renamex_np(original.path, current.path, UInt32(RENAME_SWAP)) != 0
            throw WebAppLibrary.changed
        }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: app.url.path)
        LSRegisterURL(app.url as CFURL, true)
    }
}
