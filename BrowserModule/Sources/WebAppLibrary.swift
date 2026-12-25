// "설치한 앱": "앱으로 설치"로 만든 웹 앱만 골라 보여주고, 열거나 휴지통으로 옮긴다.
// 목록에 올리는 조건을 모두 만족하지 않는 앱·링크는 건드리지 않는다. 사용자 설정·로그인 자료는 지우지 않는다.
import AppKit
import CryptoKit
import Security

enum WebAppLibrary {
    typealias Failure = WebAppIcon.Failure

    /// 확인한 바로 그 앱인지 실행·삭제 직전에 다시 맞춰 보는 값.
    struct Identity: Equatable {
        let folder: String      // 장치·inode
        let contents: String
        let plist: String       // SHA-256
        let code: Data          // 서명 해시(cdhash)
    }

    struct App: Identifiable {
        var id: String { url.path }
        let url: URL
        let bundleID: String
        let name: String
        let host: String
        let identity: Identity
    }

    static var defaultRoots: [URL] {
        [URL(fileURLWithPath: "/Applications", isDirectory: true),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
    }

    static var changed: Failure { Failure(message: "앱이 옮겨졌거나 바뀌어 작업하지 않았습니다. 새로 고친 목록에서 다시 확인해 주세요.") }

    /// 응용 프로그램 폴더 바로 아래만 본다. unreadable = 있는데 읽지 못한 폴더.
    static func scan(roots: [URL] = defaultRoots, support: URL = WebAppInstaller.supportDirectory) -> (apps: [App], unreadable: [String]) {
        var apps: [App] = []
        var unreadable: [String] = []
        for root in roots {
            do {
                for name in try FileManager.default.contentsOfDirectory(atPath: root.path) where name.hasSuffix(".app") {
                    if let app = inspect(root.appendingPathComponent(name, isDirectory: true), support: support) { apps.append(app) }
                }
            } catch CocoaError.fileReadNoSuchFile {
            } catch {
                unreadable.append(root.path)
            }
        }
        return (apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, unreadable)
    }

    /// 내 소유의 실제 항목(링크 아님)일 때만 상태를 돌려준다.
    private static func own(_ url: URL, _ type: mode_t) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == type, info.st_uid == getuid() else { return nil }
        return info
    }

    private static func smallFile(_ url: URL, limit: Int) -> Data? {
        guard let info = own(url, S_IFREG), info.st_size <= limit else { return nil }
        return try? Data(contentsOf: url)
    }

    /// 생성 규격 + 사용자 전용 설정 파일 + 실행기 서명을 모두 확인한다. 하나라도 다르면 nil.
    static func inspect(_ url: URL, support: URL = WebAppInstaller.supportDirectory) -> App? {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let executable = macOS.appendingPathComponent("webapp")
        let plistURL = contents.appendingPathComponent("Info.plist")
        guard let folder = own(url, S_IFDIR), let inner = own(contents, S_IFDIR), own(macOS, S_IFDIR) != nil,
              own(executable, S_IFREG) != nil, let plistData = smallFile(plistURL, limit: 64 * 1024),
              let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String, bundleID.hasPrefix(WebAppInstaller.identifierPrefix),
              let uuid = UUID(uuidString: String(bundleID.dropFirst(WebAppInstaller.identifierPrefix.count))),
              bundleID == WebAppInstaller.identifierPrefix + uuid.uuidString,
              plist["CFBundleExecutable"] as? String == "webapp", plist["CFBundlePackageType"] as? String == "APPL",
              plist["CFBundleIconFile"] as? String == "AppIcon" else { return nil }

        let configURL = support.appendingPathComponent(uuid.uuidString + ".json")
        guard own(support, S_IFDIR) != nil, let config = own(configURL, S_IFREG), config.st_mode & 0o077 == 0,
              let data = smallFile(configURL, limit: 64 * 1024),
              let values = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], values["name"] is String,
              let address = values["url"] as? String, let parts = URLComponents(string: address),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.user == nil, parts.password == nil,
              let host = parts.host, !host.isEmpty else { return nil }

        // 실행기가 확인하는 식별자 접두어가 들어 있고, 한툴이 하는 그대로의 로컬(ad-hoc) 서명이 온전해야 한다.
        guard let binary = smallFile(executable, limit: 32 * 1024 * 1024),
              binary.range(of: Data(WebAppInstaller.identifierPrefix.utf8)) != nil,
              let code = signature(of: url, identifier: bundleID) else { return nil }

        return App(url: url, bundleID: bundleID, name: url.deletingPathExtension().lastPathComponent, host: host,
                   identity: Identity(folder: "\(folder.st_dev):\(folder.st_ino)", contents: "\(inner.st_dev):\(inner.st_ino)",
                                      plist: SHA256.hash(data: plistData).map { String(format: "%02x", $0) }.joined(), code: code))
    }

    private static func signature(of app: URL, identifier: String) -> Data? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), nil) == errSecSuccess
        else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any], values[kSecCodeInfoIdentifier as String] as? String == identifier,
              values[kSecCodeInfoTeamIdentifier as String] == nil,
              let flags = (values[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value,
              flags & 0x2 != 0, flags & 0x10000 != 0      // adhoc, hardened runtime
        else { return nil }
        return values[kSecCodeInfoUnique as String] as? Data
    }

    static func icon(of app: App) -> NSImage? {
        let resources = app.url.appendingPathComponent("Contents/Resources", isDirectory: true)
        guard own(resources, S_IFDIR) != nil,
              let data = smallFile(resources.appendingPathComponent("AppIcon.icns"), limit: 16 * 1024 * 1024) else { return nil }
        return NSImage(data: data)
    }

    static func verify(_ app: App, support: URL = WebAppInstaller.supportDirectory) throws {
        guard inspect(app.url, support: support)?.identity == app.identity else { throw changed }
    }

    /// 앱을 실행하지 않고 아이콘만 바꾼다. pick이 nil(취소)이면 아무것도 건드리지 않는다.
    @discardableResult
    static func changeIcon(_ app: App, support: URL = WebAppInstaller.supportDirectory, pick: () -> URL?) throws -> Bool {
        try verify(app, support: support)
        guard let file = pick() else { return false }
        guard let data = try? Data(contentsOf: file), let image = WebAppIcon.image(from: data) else {
            throw Failure(message: "이 그림은 쓸 수 없습니다. 4MB·4096px 이하의 그림을 골라 주세요.")
        }
        // 원래 앱과 고칠 사본이 모두 목록에서 확인한 그 앱일 때만 맞바꾼다.
        try WebAppIcon.replace(image, in: app.url, check: { url in
            guard let found = inspect(url, support: support)?.identity, found.plist == app.identity.plist,
                  found.code == app.identity.code, url != app.url || found == app.identity else { throw changed }
        }, displaced: { contents in
            var info = stat()
            return lstat(contents.path, &info) == 0 && "\(info.st_dev):\(info.st_ino)" == app.identity.contents
        })
        return true
    }

    /// 이 번들에서 실행 중인 프로세스. 위치를 알 수 없는 같은 식별자도 실행 중으로 본다.
    static func running(_ app: App) -> [NSRunningApplication] {
        let path = app.url.resolvingSymlinksInPath().path
        return NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).filter {
            !$0.isTerminated && ($0.bundleURL.map { $0.resolvingSymlinksInPath().path == path } ?? true)
        }
    }

    /// 열려 있으면 앞으로 가져오고, 아니면 실행한다.
    static func open(_ app: App, support: URL = WebAppInstaller.supportDirectory, activates: Bool = true,
                     completion: @escaping (Error?) -> Void) {
        do { try verify(app, support: support) } catch { return completion(error) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activates
        configuration.addsToRecentItems = activates
        NSWorkspace.shared.openApplication(at: app.url, configuration: configuration) { _, error in
            DispatchQueue.main.async { completion(error) }
        }
    }

    /// 정확히 이 번들만 휴지통으로 옮긴다. 실행 중이면 옮기지 않는다. 설정·로그인 자료는 그대로 둔다.
    @discardableResult
    static func trash(_ app: App, support: URL = WebAppInstaller.supportDirectory) throws -> URL {
        try verify(app, support: support)
        guard running(app).isEmpty else {
            throw Failure(message: "‘\(app.name)’ 앱이 실행 중입니다. 앱을 종료한 뒤 다시 삭제해 주세요.")
        }
        var result: NSURL?
        do {
            try FileManager.default.trashItem(at: app.url, resultingItemURL: &result)
        } catch {
            throw Failure(message: "휴지통으로 옮기지 못했습니다. 권한을 확인하거나 Finder에서 직접 옮겨 주세요.\n\(error.localizedDescription)")
        }
        guard let moved = result as URL? else { throw changed }
        // 확인과 이동 사이에 다른 항목으로 바뀌었으면 제자리에 되돌린다(이미 새 항목이 있으면 덮어쓰지 않는다).
        var info = stat()
        if lstat(moved.path, &info) != 0 || "\(info.st_dev):\(info.st_ino)" != app.identity.folder {
            let restored = renamex_np(moved.path, app.url.path, UInt32(RENAME_EXCL)) == 0
            throw Failure(message: restored ? changed.message
                          : "옮기는 동안 앱이 바뀌었습니다. 휴지통의 ‘\(moved.lastPathComponent)’ 항목을 확인해 주세요.")
        }
        return moved
    }
}
