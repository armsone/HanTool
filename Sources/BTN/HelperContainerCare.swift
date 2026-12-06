import AppKit
import Foundation

struct VerifiedHelperContainer: Equatable, Sendable {
    let helperBundleID: String
    let parentAppName: String
    let parentBundleID: String
}

enum HelperContainerCare {
    private static let maxMetadataBytes: Int64 = 64 * 1024

    private static let theineBundleID = "de.martinlexow.Theine"
    private static let theineLauncherBundleID = "de.ixeau.TheineLauncher"
    private static let bartenderHelperBundleID = "com.surteesstudios.Bartender5StartAtLoginHelper"
    private static let bartenderParentBundleID = "com.surteesstudios.Bartender"

    private struct VerifiedOwner {
        let parentBundleID: String
        let parentAppName: String
        let isWidget: Bool
        let isDeletedMainApp: Bool
        let isUpgradedHelper: Bool
    }

    private static let exactHelperToParent: [String: (parentBundleID: String, parentAppName: String, isWidget: Bool)] = [
        "de.ixeau.TheineLauncher": ("de.martinlexow.Theine", "Theine", false),
        "eu.exelban.Stats.Widgets": ("eu.exelban.Stats", "Stats", true)
    ]

    private static let widgetExtensionPoints: Set<String> = [
        "com.apple.widgetkit-extension",
        "com.apple.notificationcenter.widget"
    ]

    private static let allowedDataEmptyDirs: Set<String> = [
        "Documents", "Downloads", "Desktop", "Movies", "Music", "Pictures", "Public",
        "Library", "SystemData", "tmp"
    ]

    private static let allowedDataSymlinks: Set<String> = [
        ".CFUserTextEncoding",
        "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public"
    ]

    private static let allowedLibraryEmptyDirs: Set<String> = [
        "Application Support", "Application Scripts", "Caches", "Preferences",
        "Saved Application State", "Logs", "WebKit", "HTTPStorages", "Cookies",
        "SyncedPreferences", "SplashBoard", "Containers", "Group Containers",
        "Calendars", "PDF Services", "Keychains", "ColorPickers", "QuickLook",
        "Mail", "Compositions", "Favorites", "FontCollections", "Sounds", "Audio",
        "Colors", "Fonts", "Spelling", "Input Methods", "Filters", "KeyBindings",
        "ColorSync", "Components", "Keyboard Layouts", "Images",
        "Autosave Information", "Contextual Menu Items", "Dictionaries",
        "InputManagers", "KeyboardServices", "LaunchAgents", "PreferencePanes",
        "Printers", "Screen Savers", "Services", "Voices"
    ]

    private static let allowedLibrarySymlinks: Set<String> = [
        "Calendars", "PDF Services", "Keychains", "ColorPickers", "QuickLook",
        "Mail", "Compositions", "Favorites", "FontCollections", "Sounds", "Audio",
        "Colors", "Fonts", "Spelling", "Input Methods", "Filters", "KeyBindings",
        "ColorSync", "Components", "Keyboard Layouts", "Dictionaries"
    ]

    private static let allowedLibraryNestedSymlinks: [String: Set<String>] = [
        "Application Support": ["SyncServices", "AddressBook", "iCloud"],
        "Preferences": ["com.apple.security.plist", "com.apple.security_common.plist"],
        "Images": ["People"]
    ]

    nonisolated static func verifyCandidate(
        at containerURL: URL,
        bundleID: String,
        currentUID: uid_t,
        runningBundleIDs: Set<String>,
        trashedApps: [String: String],
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> VerifiedHelperContainer? {
        guard !Task.isCancelled else { return nil }
        guard let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return nil
        }
        let containersRoot = libraryURL.appendingPathComponent("Containers", isDirectory: true).standardizedFileURL.path
        let stdPath = containerURL.standardizedFileURL.path
        guard containerURL.deletingLastPathComponent().standardizedFileURL.path == containersRoot,
              containerURL.lastPathComponent == bundleID,
              !hasSymlinkAncestor(stdPath) else {
            return nil
        }

        guard let owner = resolveVerifiedOwner(
            helperBundleID: bundleID,
            runningBundleIDs: runningBundleIDs,
            trashedApps: trashedApps,
            hasSymlinkAncestor: hasSymlinkAncestor,
            lstatInfo: lstatInfo
        ) else {
            return nil
        }

        if runningBundleIDs.contains(bundleID)
            || !RetiredAppLocator.allInstalledNonTrashURLs(for: bundleID).isEmpty
            || RetiredAppLocator.isInstalledOnMissingVolume(bundleID) {
            return nil
        }

        if !owner.isUpgradedHelper {
            if runningBundleIDs.contains(owner.parentBundleID)
                || !RetiredAppLocator.allInstalledNonTrashURLs(for: owner.parentBundleID).isEmpty
                || RetiredAppLocator.isInstalledOnMissingVolume(owner.parentBundleID) {
                return nil
            }
        }

        if bundleID == theineBundleID {
            if runningBundleIDs.contains(theineLauncherBundleID)
                || !RetiredAppLocator.allInstalledNonTrashURLs(for: theineLauncherBundleID).isEmpty
                || RetiredAppLocator.isInstalledOnMissingVolume(theineLauncherBundleID) {
                return nil
            }
        }

        guard hasValidContainerManifest(
            at: containerURL,
            bundleID: bundleID,
            allowChronoArtifacts: owner.isWidget,
            allowMainAppPreferences: owner.isDeletedMainApp,
            currentUID: currentUID,
            lstatInfo: lstatInfo
        ) else {
            return nil
        }

        guard hasNoInstalledAppContainingHelperOrParent(
            helperBundleID: bundleID,
            parentBundleID: owner.isUpgradedHelper ? nil : owner.parentBundleID,
            hasSymlinkAncestor: hasSymlinkAncestor,
            lstatInfo: lstatInfo
        ) else {
            return nil
        }

        if bundleID == theineBundleID {
            guard hasNoInstalledAppContainingHelperOrParent(
                helperBundleID: theineLauncherBundleID,
                parentBundleID: nil,
                hasSymlinkAncestor: hasSymlinkAncestor,
                lstatInfo: lstatInfo
            ), hasNoNonTrashPluginkitRegistration(bundleID: theineLauncherBundleID) else {
                return nil
            }
        }

        guard hasNoNonTrashPluginkitRegistration(bundleID: bundleID) else {
            return nil
        }

        if owner.isUpgradedHelper {
            guard hasNoActiveLegacyOrBackgroundRegistration(bundleID: bundleID) else {
                return nil
            }
        }

        guard hasNoOpenFiles(at: stdPath) else {
            return nil
        }

        return VerifiedHelperContainer(
            helperBundleID: bundleID,
            parentAppName: owner.parentAppName,
            parentBundleID: owner.parentBundleID
        )
    }

    nonisolated static func revalidateBeforeTrash(
        at containerURL: URL,
        expected: VerifiedHelperContainer,
        currentUID: uid_t,
        runningBundleIDs: Set<String>,
        trashedApps: [String: String],
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        guard !Task.isCancelled else { return false }
        guard let verified = verifyCandidate(
            at: containerURL,
            bundleID: expected.helperBundleID,
            currentUID: currentUID,
            runningBundleIDs: runningBundleIDs,
            trashedApps: trashedApps,
            hasSymlinkAncestor: hasSymlinkAncestor,
            lstatInfo: lstatInfo
        ) else {
            return false
        }
        return verified == expected
    }

    nonisolated private static func resolveVerifiedOwner(
        helperBundleID: String,
        runningBundleIDs: Set<String>,
        trashedApps: [String: String],
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> VerifiedOwner? {
        if let exact = exactHelperToParent[helperBundleID] {
            if let deleted = RetiredAppLocator.confirmedDeletedApp(
                bundleID: exact.parentBundleID,
                trashedApps: trashedApps,
                runningBundleIDs: runningBundleIDs
            ) {
                return VerifiedOwner(
                    parentBundleID: exact.parentBundleID,
                    parentAppName: deleted.appName,
                    isWidget: exact.isWidget,
                    isDeletedMainApp: false,
                    isUpgradedHelper: false
                )
            }
            return VerifiedOwner(
                parentBundleID: exact.parentBundleID,
                parentAppName: exact.parentAppName,
                isWidget: exact.isWidget,
                isDeletedMainApp: false,
                isUpgradedHelper: false
            )
        }

        if helperBundleID == theineBundleID {
            guard !RetiredAppLocator.isInstalledOrRunningAppOrHelper(
                theineBundleID,
                runningBundleIDs: runningBundleIDs
            ) else {
                return nil
            }
            let deleted = RetiredAppLocator.confirmedDeletedApp(
                bundleID: theineBundleID,
                trashedApps: trashedApps,
                runningBundleIDs: runningBundleIDs
            )
            return VerifiedOwner(
                parentBundleID: theineBundleID,
                parentAppName: deleted?.appName ?? "Theine",
                isWidget: false,
                isDeletedMainApp: true,
                isUpgradedHelper: false
            )
        }

        if let deleted = RetiredAppLocator.confirmedDeletedApp(
            bundleID: helperBundleID,
            trashedApps: trashedApps,
            runningBundleIDs: runningBundleIDs
        ) {
            guard !RetiredAppLocator.isInstalledOrRunningAppOrHelper(
                helperBundleID,
                runningBundleIDs: runningBundleIDs
            ) else {
                return nil
            }
            return VerifiedOwner(
                parentBundleID: helperBundleID,
                parentAppName: deleted.appName,
                isWidget: false,
                isDeletedMainApp: true,
                isUpgradedHelper: false
            )
        }

        if helperBundleID == bartenderHelperBundleID,
           isBartenderVerifiedReplacementInstalled(
                hasSymlinkAncestor: hasSymlinkAncestor,
                lstatInfo: lstatInfo
           ) {
            return VerifiedOwner(
                parentBundleID: bartenderParentBundleID,
                parentAppName: "Bartender",
                isWidget: false,
                isDeletedMainApp: false,
                isUpgradedHelper: true
            )
        }

        let fm = FileManager.default
        guard let trashURL = fm.urls(for: .trashDirectory, in: .userDomainMask).first?.standardizedFileURL,
              let entries = try? fm.contentsOfDirectory(at: trashURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }

        for entry in entries where entry.pathExtension.lowercased() == "app" {
            if Task.isCancelled { return nil }
            let appPath = entry.standardizedFileURL.path
            guard !hasSymlinkAncestor(appPath),
                  let st = lstatInfo(appPath),
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                  let parentBundle = Bundle(url: entry),
                  let parentID = parentBundle.bundleIdentifier,
                  !parentID.isEmpty else {
                continue
            }
            if let isWidget = appBundleContainsHelper(
                appURL: entry,
                helperBundleID: helperBundleID,
                hasSymlinkAncestor: hasSymlinkAncestor,
                lstatInfo: lstatInfo
            ) {
                let displayName = (parentBundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (parentBundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? entry.deletingPathExtension().lastPathComponent
                let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let appName = trimmed.isEmpty ? entry.deletingPathExtension().lastPathComponent : trimmed

                if RetiredAppLocator.allInstalledNonTrashURLs(for: parentID).isEmpty {
                    guard !RetiredAppLocator.isInstalledOrRunningAppOrHelper(
                        parentID,
                        runningBundleIDs: runningBundleIDs
                    ) else {
                        return nil
                    }
                    return VerifiedOwner(
                        parentBundleID: parentID,
                        parentAppName: appName,
                        isWidget: isWidget,
                        isDeletedMainApp: false,
                        isUpgradedHelper: false
                    )
                }

                if isUpgradedParentValid(
                    parentBundleID: parentID,
                    oldParentBundle: parentBundle,
                    helperBundleID: helperBundleID,
                    hasSymlinkAncestor: hasSymlinkAncestor,
                    lstatInfo: lstatInfo
                ) {
                    return VerifiedOwner(
                        parentBundleID: parentID,
                        parentAppName: appName,
                        isWidget: isWidget,
                        isDeletedMainApp: false,
                        isUpgradedHelper: true
                    )
                }
            }
        }
        return nil
    }

    nonisolated private static func appBundleContainsHelper(
        appURL: URL,
        helperBundleID: String,
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> Bool? {
        let fm = FileManager.default
        let pluginsURL = appURL.appendingPathComponent("Contents/PlugIns", isDirectory: true)
        if let plugins = try? fm.contentsOfDirectory(at: pluginsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for plugin in plugins where plugin.pathExtension.lowercased() == "appex" {
                let path = plugin.standardizedFileURL.path
                guard !hasSymlinkAncestor(path),
                      let st = lstatInfo(path),
                      (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                      let bundle = Bundle(url: plugin),
                      bundle.bundleIdentifier == helperBundleID,
                      let extDict = bundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
                      let extPoint = extDict["NSExtensionPointIdentifier"] as? String,
                      widgetExtensionPoints.contains(extPoint) else {
                    continue
                }
                return true
            }
        }

        let loginItemsURL = appURL.appendingPathComponent("Contents/Library/LoginItems", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: loginItemsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for item in items where item.pathExtension.lowercased() == "app" {
                let path = item.standardizedFileURL.path
                guard !hasSymlinkAncestor(path),
                      let st = lstatInfo(path),
                      (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                      let bundle = Bundle(url: item),
                      bundle.bundleIdentifier == helperBundleID else {
                    continue
                }
                return false
            }
        }
        return nil
    }

    nonisolated private static func isBartenderVerifiedReplacementInstalled(
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        let urls = RetiredAppLocator.allInstalledNonTrashURLs(for: bartenderParentBundleID)
        guard !urls.isEmpty, !RetiredAppLocator.isInstalledOnMissingVolume(bartenderParentBundleID) else {
            return false
        }
        var candidateURLs = urls
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bartenderParentBundleID {
            guard let appURL = app.bundleURL,
                  let execURL = app.executableURL,
                  execURL.standardizedFileURL.path.hasPrefix(appURL.standardizedFileURL.path + "/") else {
                return false
            }
            candidateURLs.append(appURL)
        }
        for url in candidateURLs {
            let path = url.standardizedFileURL.path
            guard !hasSymlinkAncestor(path),
                  let st = lstatInfo(path),
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                  let bundle = Bundle(url: url),
                  bundle.bundleIdentifier == bartenderParentBundleID,
                  (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) == "6.6.2",
                  (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) == "662000",
                  newParentBundleExcludesHelper(
                      appURL: url,
                      helperBundleID: bartenderHelperBundleID,
                      lstatInfo: lstatInfo
                  ) else {
                return false
            }
        }
        return true
    }

    nonisolated private static func isUpgradedParentValid(
        parentBundleID: String,
        oldParentBundle: Bundle,
        helperBundleID: String,
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        guard let oldVersion = oldParentBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !oldVersion.isEmpty else {
            return false
        }
        let urls = RetiredAppLocator.allInstalledNonTrashURLs(for: parentBundleID)
        guard !urls.isEmpty, !RetiredAppLocator.isInstalledOnMissingVolume(parentBundleID) else {
            return false
        }
        var candidateURLs = urls
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == parentBundleID {
            guard let appURL = app.bundleURL,
                  let execURL = app.executableURL,
                  execURL.standardizedFileURL.path.hasPrefix(appURL.standardizedFileURL.path + "/") else {
                return false
            }
            candidateURLs.append(appURL)
        }
        for url in candidateURLs {
            let path = url.standardizedFileURL.path
            guard !hasSymlinkAncestor(path),
                  let st = lstatInfo(path),
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                  let bundle = Bundle(url: url),
                  bundle.bundleIdentifier == parentBundleID,
                  let newVersion = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                  isStrictlyNewerVersion(newVersion, than: oldVersion),
                  newParentBundleExcludesHelper(
                      appURL: url,
                      helperBundleID: helperBundleID,
                      lstatInfo: lstatInfo
                  ) else {
                return false
            }
        }
        return true
    }

    nonisolated private static func newParentBundleExcludesHelper(
        appURL: URL,
        helperBundleID: String,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        guard let st = lstatInfo(contentsURL.standardizedFileURL.path),
              (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            return false
        }
        let contentsRoot = contentsURL.resolvingSymlinksInPath().standardizedFileURL.path
        return inspectDirectoryExcludingHelper(
            at: contentsURL,
            contentsRoot: contentsRoot,
            helperBundleID: helperBundleID,
            lstatInfo: lstatInfo
        )
    }

    nonisolated private static func inspectDirectoryExcludingHelper(
        at dirURL: URL,
        contentsRoot: String,
        helperBundleID: String,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        if Task.isCancelled { return false }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return false
        }
        for entry in entries {
            if Task.isCancelled { return false }
            guard let st = lstatInfo(entry.path) else { return false }
            let kind = st.st_mode & mode_t(S_IFMT)
            let name = entry.lastPathComponent

            if kind == mode_t(S_IFDIR) {
                guard inspectDirectoryExcludingHelper(
                    at: entry,
                    contentsRoot: contentsRoot,
                    helperBundleID: helperBundleID,
                    lstatInfo: lstatInfo
                ) else {
                    return false
                }
            } else if kind == mode_t(S_IFREG) {
                if name == "Info.plist" {
                    guard let data = try? Data(contentsOf: entry, options: [.mappedIfSafe]),
                          let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                          let dict = plist as? [String: Any] else {
                        return false
                    }
                    if let rawID = dict["CFBundleIdentifier"] {
                        guard let bid = rawID as? String, bid != helperBundleID else {
                            return false
                        }
                    }
                }
            } else if kind == mode_t(S_IFLNK) {
                let resolvedURL = entry.resolvingSymlinksInPath().standardizedFileURL
                let resolvedPath = resolvedURL.path
                guard resolvedPath.hasPrefix(contentsRoot + "/"),
                      let targetStat = lstatInfo(resolvedPath) else {
                    return false
                }
                let targetKind = targetStat.st_mode & mode_t(S_IFMT)
                guard targetKind == mode_t(S_IFREG) || targetKind == mode_t(S_IFDIR) else {
                    return false
                }
                if name == "Info.plist" && resolvedURL.lastPathComponent != "Info.plist" {
                    return false
                }
            } else {
                return false
            }
        }
        return true
    }

    nonisolated private static func parseNumericVersion(_ version: String) -> [Int]? {
        guard !version.isEmpty else { return nil }
        let rawParts = version.split(separator: ".", omittingEmptySubsequences: false)
        var parts: [Int] = []
        parts.reserveCapacity(rawParts.count)
        for part in rawParts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part) else {
                return nil
            }
            parts.append(value)
        }
        return parts.isEmpty ? nil : parts
    }

    nonisolated private static func isStrictlyNewerVersion(_ lhs: String, than rhs: String) -> Bool {
        guard let lhsParts = parseNumericVersion(lhs),
              let rhsParts = parseNumericVersion(rhs) else {
            return false
        }
        let maxCount = max(lhsParts.count, rhsParts.count)
        for idx in 0..<maxCount {
            let l = idx < lhsParts.count ? lhsParts[idx] : 0
            let r = idx < rhsParts.count ? rhsParts[idx] : 0
            if l != r { return l > r }
        }
        return false
    }

    nonisolated private static func hasNoInstalledAppContainingHelperOrParent(
        helperBundleID: String,
        parentBundleID: String?,
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        let fm = FileManager.default
        for app in NSWorkspace.shared.runningApplications {
            if Task.isCancelled { return false }
            guard let appURL = app.bundleURL else { continue }
            if installedAppMatches(
                appURL: appURL,
                helperBundleID: helperBundleID,
                parentBundleID: parentBundleID,
                hasSymlinkAncestor: hasSymlinkAncestor,
                lstatInfo: lstatInfo
            ) {
                return false
            }
        }

        var roots: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true)
        ]
        if let userApps = fm.urls(for: .applicationDirectory, in: .userDomainMask).first {
            roots.append(userApps)
        }

        for root in roots {
            if Task.isCancelled { return false }
            guard fm.fileExists(atPath: root.path) else { continue }
            guard scanApplicationsDirectory(
                at: root,
                helperBundleID: helperBundleID,
                parentBundleID: parentBundleID,
                hasSymlinkAncestor: hasSymlinkAncestor,
                lstatInfo: lstatInfo
            ) else {
                return false
            }
        }
        return true
    }

    nonisolated private static func scanApplicationsDirectory(
        at dirURL: URL,
        helperBundleID: String,
        parentBundleID: String?,
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        if Task.isCancelled { return false }
        let dirPath = dirURL.standardizedFileURL.path
        guard !hasSymlinkAncestor(dirPath),
              let dirStat = lstatInfo(dirPath),
              (dirStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            return true
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        for entry in entries {
            if Task.isCancelled { return false }
            let entryPath = entry.standardizedFileURL.path
            guard !hasSymlinkAncestor(entryPath),
                  let st = lstatInfo(entryPath),
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                continue
            }
            if entry.pathExtension.lowercased() == "app" {
                if installedAppMatches(
                    appURL: entry,
                    helperBundleID: helperBundleID,
                    parentBundleID: parentBundleID,
                    hasSymlinkAncestor: hasSymlinkAncestor,
                    lstatInfo: lstatInfo
                ) {
                    return false
                }
            } else if !scanApplicationsDirectory(
                at: entry,
                helperBundleID: helperBundleID,
                parentBundleID: parentBundleID,
                hasSymlinkAncestor: hasSymlinkAncestor,
                lstatInfo: lstatInfo
            ) {
                return false
            }
        }
        return true
    }

    nonisolated private static func installedAppMatches(
        appURL: URL,
        helperBundleID: String,
        parentBundleID: String?,
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        let appPath = appURL.standardizedFileURL.path
        guard !hasSymlinkAncestor(appPath),
              let st = lstatInfo(appPath),
              (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            return false
        }
        if let bundle = Bundle(url: appURL),
           let bundleID = bundle.bundleIdentifier,
           bundleID == helperBundleID || (parentBundleID != nil && bundleID == parentBundleID) {
            return true
        }
        return appBundleContainsHelper(
            appURL: appURL,
            helperBundleID: helperBundleID,
            hasSymlinkAncestor: hasSymlinkAncestor,
            lstatInfo: lstatInfo
        ) != nil
    }

    nonisolated private static func hasNoNonTrashPluginkitRegistration(bundleID: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = ["-m", "-A", "-D", "-i", bundleID]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return false
        }
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 && outputData.isEmpty
    }

    nonisolated private static func hasNoActiveLegacyOrBackgroundRegistration(bundleID: String) -> Bool {
        guard hasNoBackgroundTaskManagementRegistration(bundleID: bundleID) else {
            return false
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["list"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return false
        }
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let output = String(data: outputData, encoding: .utf8),
              !output.contains(bundleID) else {
            return false
        }
        return true
    }

    nonisolated private static func hasNoBackgroundTaskManagementRegistration(bundleID: String) -> Bool {
        let btmDirURL = URL(fileURLWithPath: "/private/var/db/com.apple.backgroundtaskmanagement", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: btmDirURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        let btmFiles = entries.filter { $0.pathExtension.lowercased() == "btm" }
        guard !btmFiles.isEmpty else {
            return false
        }

        let maxBTMBytes: Int64 = 16 * 1024 * 1024
        let targetLower = bundleID.lowercased()
        var rawPatterns: [Data] = []
        for candidate in Set([bundleID, targetLower]) {
            rawPatterns.append(Data(candidate.utf8))
            if let le = candidate.data(using: .utf16LittleEndian) { rawPatterns.append(le) }
            if let be = candidate.data(using: .utf16BigEndian) { rawPatterns.append(be) }
        }

        var hasIndex = false
        var userStoreCount = 0

        for fileURL in btmFiles {
            if Task.isCancelled { return false }
            let name = fileURL.lastPathComponent
            let isIndex = name == "BackgroundItems-v18.btm"
            let isUserStore: Bool
            if !isIndex,
               name.hasPrefix("BackgroundItems-v18-"),
               name.hasSuffix(".btm") {
                let start = name.index(name.startIndex, offsetBy: "BackgroundItems-v18-".count)
                let end = name.index(name.endIndex, offsetBy: -".btm".count)
                isUserStore = start < end && UUID(uuidString: String(name[start..<end])) != nil
            } else {
                isUserStore = false
            }
            guard isIndex || isUserStore else {
                return false
            }

            var st = stat()
            guard lstat(fileURL.path, &st) == 0,
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  st.st_size > 0,
                  Int64(st.st_size) <= maxBTMBytes,
                  let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
                  data.count <= Int(maxBTMBytes),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let root = plist as? [String: Any],
                  let top = root["$top"] as? [String: Any],
                  let objects = root["$objects"] as? [Any] else {
                return false
            }

            if isIndex {
                guard let versionNum = top["version"] as? NSNumber,
                      CFGetTypeID(versionNum) == CFNumberGetTypeID(),
                      !CFNumberIsFloatType(versionNum),
                      top["infoByUserIdentifier"] != nil,
                      top["mdmPayloadsByIdentifier"] != nil else {
                    return false
                }
                hasIndex = true
            } else {
                guard top["userStore"] != nil else {
                    return false
                }
                var userStoreClassCount = 0
                var hasUserStoreInstance = false
                for obj in objects {
                    guard let dict = obj as? [String: Any] else { continue }
                    if dict["recordTable"] != nil {
                        return false
                    }
                    if (dict["$classname"] as? String) == "BTMUserStore" {
                        userStoreClassCount += 1
                    }
                    if dict["$class"] != nil,
                       dict["records"] != nil,
                       dict["userIdentifier"] != nil,
                       dict["userSettings"] != nil,
                       dict["lastUsedDate"] != nil {
                        hasUserStoreInstance = true
                    }
                }
                guard userStoreClassCount == 1, hasUserStoreInstance else {
                    return false
                }
                userStoreCount += 1
            }

            for obj in objects {
                if archiveObjectContainsBundleID(
                    obj,
                    targetLower: targetLower,
                    rawPatterns: rawPatterns
                ) {
                    return false
                }
            }
        }
        return hasIndex && userStoreCount >= 1
    }

    nonisolated private static func archiveObjectContainsBundleID(
        _ object: Any,
        targetLower: String,
        rawPatterns: [Data]
    ) -> Bool {
        if let str = object as? String {
            return str.lowercased().contains(targetLower)
        }
        if let data = object as? Data {
            if let str = String(data: data, encoding: .utf8), str.lowercased().contains(targetLower) {
                return true
            }
            return rawPatterns.contains { data.range(of: $0) != nil }
        }
        if let array = object as? [Any] {
            return array.contains {
                archiveObjectContainsBundleID(
                    $0,
                    targetLower: targetLower,
                    rawPatterns: rawPatterns
                )
            }
        }
        if let dict = object as? [String: Any] {
            return dict.values.contains {
                archiveObjectContainsBundleID(
                    $0,
                    targetLower: targetLower,
                    rawPatterns: rawPatterns
                )
            }
        }
        return false
    }

    nonisolated private static func hasNoOpenFiles(at dirPath: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "+D", dirPath]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return false
        }
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 1 && outputData.isEmpty
    }

    nonisolated private static func hasValidContainerManifest(
        at containerURL: URL,
        bundleID: String,
        allowChronoArtifacts: Bool,
        allowMainAppPreferences: Bool,
        currentUID: uid_t,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        let metadataURL = containerURL.appendingPathComponent(".com.apple.containermanagerd.metadata.plist", isDirectory: false)
        guard let metaStat = lstatInfo(metadataURL.path),
              (metaStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              metaStat.st_uid == currentUID,
              metaStat.st_nlink == 1,
              metaStat.st_size > 0,
              Int64(metaStat.st_size) <= maxMetadataBytes,
              let metaData = try? Data(contentsOf: metadataURL, options: [.mappedIfSafe]),
              metaData.count <= Int(maxMetadataBytes),
              let plist = try? PropertyListSerialization.propertyList(from: metaData, options: [], format: nil),
              let dict = plist as? [String: Any],
              let mcmID = dict["MCMMetadataIdentifier"] as? String,
              mcmID == bundleID else {
            return false
        }

        return validateDirectory(
            at: containerURL,
            relativePrefix: "",
            bundleID: bundleID,
            allowChronoArtifacts: allowChronoArtifacts,
            allowMainAppPreferences: allowMainAppPreferences,
            currentUID: currentUID,
            lstatInfo: lstatInfo
        )
    }

    nonisolated private static func validateDirectory(
        at dirURL: URL,
        relativePrefix: String,
        bundleID: String,
        allowChronoArtifacts: Bool,
        allowMainAppPreferences: Bool,
        currentUID: uid_t,
        lstatInfo: (String) -> stat?
    ) -> Bool {
        if Task.isCancelled { return false }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return false
        }

        for entry in entries {
            if Task.isCancelled { return false }
            let name = entry.lastPathComponent
            let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            guard let st = lstatInfo(entry.path), st.st_uid == currentUID else {
                return false
            }
            let kind = st.st_mode & mode_t(S_IFMT)

            if kind == mode_t(S_IFLNK) {
                guard isAllowedSymlink(at: entry, relPath: relPath, bundleID: bundleID) else {
                    return false
                }
            } else if kind == mode_t(S_IFREG) {
                guard st.st_nlink == 1 else {
                    return false
                }
                if allowMainAppPreferences && relPath == "Data/Library/Preferences/\(bundleID).plist" {
                    let validPref = bundleID == theineBundleID
                        ? isValidTheinePreferences(at: entry, stat: st, currentUID: currentUID)
                        : PlainPreferencePolicy.isPlainSafePreference(at: entry, stat: st, currentUID: currentUID)
                    guard validPref else { return false }
                } else if !isAllowedRegularFile(relPath: relPath, allowChronoArtifacts: allowChronoArtifacts) {
                    return false
                }
            } else if kind == mode_t(S_IFDIR) {
                guard isAllowedDirectory(relPath: relPath, allowChronoArtifacts: allowChronoArtifacts),
                      validateDirectory(
                        at: entry,
                        relativePrefix: relPath,
                        bundleID: bundleID,
                        allowChronoArtifacts: allowChronoArtifacts,
                        allowMainAppPreferences: allowMainAppPreferences,
                        currentUID: currentUID,
                        lstatInfo: lstatInfo
                      ) else {
                    return false
                }
            } else {
                return false
            }
        }
        return true
    }

    nonisolated private static func isAllowedRegularFile(relPath: String, allowChronoArtifacts: Bool) -> Bool {
        if relPath == ".com.apple.containermanagerd.metadata.plist" {
            return true
        }
        if allowChronoArtifacts && isChronoWidgetArtifact(relPath: relPath) {
            return true
        }
        return false
    }

    private static let theineBoolKeys: Set<String> = [
        "allowScreensaver", "autoStartState", "onboardingPresentedV3.8",
        "defaultDurationIsInfinite", "acousticFeedback", "currentCaffeineState",
        "deactivateWhenBatteryLow", "deactivateWhenLocked"
    ]

    private static let theineNumberKeys: Set<String> = [
        "appLaunches", "NSStatusItem Preferred Position Item-0"
    ]

    nonisolated private static func isValidTheinePreferences(
        at url: URL,
        stat st: stat,
        currentUID: uid_t
    ) -> Bool {
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              st.st_uid == currentUID,
              st.st_nlink == 1,
              Int64(st.st_size) <= 4096,
              let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count <= 4096,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else {
            return false
        }
        for (key, value) in dict {
            if theineBoolKeys.contains(key) {
                guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return false }
            } else if theineNumberKeys.contains(key) {
                let ref = value as CFTypeRef
                guard CFGetTypeID(ref) == CFNumberGetTypeID(),
                      let num = value as? NSNumber,
                      num.doubleValue.isFinite else {
                    return false
                }
            } else if key == "app.uid" {
                guard let uidData = value as? Data,
                      uidData.count == 36,
                      let uidStr = String(data: uidData, encoding: .ascii),
                      UUID(uuidString: uidStr) != nil else {
                    return false
                }
            } else {
                return false
            }
        }
        return true
    }

    nonisolated private static func isAllowedDirectory(relPath: String, allowChronoArtifacts: Bool) -> Bool {
        if relPath == "Data" { return true }
        let parts = relPath.split(separator: "/").map(String.init)
        guard parts.first == "Data" else { return false }

        if parts.count == 2 {
            return allowedDataEmptyDirs.contains(parts[1])
        }
        if parts.count == 3 && parts[1] == "Library" {
            return allowedLibraryEmptyDirs.contains(parts[2])
        }
        return allowChronoArtifacts && isChronoWidgetPath(parts: parts)
    }

    nonisolated private static func isChronoWidgetPath(parts: [String]) -> Bool {
        guard parts.count >= 3,
              parts[0] == "Data",
              parts[1] == "SystemData",
              parts[2] == "com.apple.chrono" else {
            return false
        }
        if parts.count == 3 { return true }
        if parts[3] == "relevance" {
            return parts.count == 4
        }
        if parts[3] == "placeholders" {
            if parts.count == 4 { return true }
            if parts.count == 5 {
                return !parts[4].isEmpty
                    && !parts[4].hasSuffix(".chrono-relevance")
                    && !parts[4].hasSuffix(".chrono-timeline")
            }
            return false
        }
        return false
    }

    nonisolated private static func isChronoWidgetArtifact(relPath: String) -> Bool {
        let parts = relPath.split(separator: "/").map(String.init)
        if parts.count == 5,
           parts[0] == "Data", parts[1] == "SystemData", parts[2] == "com.apple.chrono",
           parts[3] == "relevance", parts[4].hasSuffix(".chrono-relevance") {
            return true
        }
        if parts.count == 6,
           parts[0] == "Data", parts[1] == "SystemData", parts[2] == "com.apple.chrono",
           parts[3] == "placeholders", !parts[4].isEmpty, parts[5].hasSuffix(".chrono-timeline") {
            return true
        }
        return false
    }

    nonisolated private static func isAllowedSymlink(at url: URL, relPath: String, bundleID: String) -> Bool {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else {
            return false
        }
        let parts = relPath.split(separator: "/").map(String.init)
        guard parts.first == "Data" else { return false }

        if parts.count == 2 && allowedDataSymlinks.contains(parts[1]) {
            return target == "../../../../\(parts[1])"
        }
        if parts.count == 3 && parts[1] == "Library" && allowedLibrarySymlinks.contains(parts[2]) {
            return target == "../../../../\(parts[2])" || target == "../../../../Library/\(parts[2])"
        }
        if parts.count == 4 && parts[1] == "Library" {
            let sub = parts[2]
            let leaf = parts[3]
            if sub == "Application Scripts" && leaf == bundleID {
                return target == "../../../../../\(sub)/\(leaf)" || target == "../../../../../Library/\(sub)/\(leaf)"
            }
            if let allowedLeaves = allowedLibraryNestedSymlinks[sub], allowedLeaves.contains(leaf) {
                return target == "../../../../../\(sub)/\(leaf)" || target == "../../../../../Library/\(sub)/\(leaf)"
            }
        }
        return false
    }
}
