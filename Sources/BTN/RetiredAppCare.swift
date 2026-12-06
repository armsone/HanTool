import AppKit
import Foundation

struct ObservedDeletionRecord: Codable, Equatable, Sendable {
    let appName: String
    let observedAt: Date
}

struct PersonalContentEvidence: Equatable, Sendable {
    let categories: [String]

    var summaryText: String {
        categories.joined(separator: "·")
    }

    func promptQuestion(appName: String) -> String {
        let safeName = Self.sanitizedDisplayName(appName)
        let joined = categories.joined(separator: "와 ")
        return "\(safeName)의 남은 자료를 휴지통으로 옮길까요? \(joined)도 함께 이동합니다."
    }

    private static func sanitizedDisplayName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = cleaned.isEmpty ? "앱" : cleaned
        if fallback.count <= 48 { return fallback }
        return String(fallback.prefix(47)) + "…"
    }
}

enum RetiredAppLocator {
    private static let evidenceDefaultsKey = "HTT.BTN.retiredApp.deletionEvidence"

    nonisolated static func trashedApps(
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> [String: String] {
        let fm = FileManager.default
        guard let trashURL = fm.urls(for: .trashDirectory, in: .userDomainMask).first?.standardizedFileURL else {
            return [:]
        }
        guard let entries = try? fm.contentsOfDirectory(at: trashURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return [:]
        }
        var result: [String: String] = [:]
        for entry in entries where entry.pathExtension.lowercased() == "app" {
            let stdPath = entry.standardizedFileURL.path
            guard !hasSymlinkAncestor(stdPath),
                  let st = lstatInfo(stdPath),
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                continue
            }
            if let bundle = Bundle(url: entry), let id = bundle.bundleIdentifier, !id.isEmpty {
                if !allInstalledNonTrashURLs(for: id).isEmpty {
                    continue
                }
                let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? entry.deletingPathExtension().lastPathComponent
                let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                result[id] = trimmed.isEmpty ? entry.deletingPathExtension().lastPathComponent : trimmed
            }
        }
        return result
    }

    nonisolated static func allInstalledNonTrashURLs(for bundleID: String) -> [URL] {
        let fm = FileManager.default
        let trashPrefix = fm.urls(for: .trashDirectory, in: .userDomainMask).first?
            .standardizedFileURL.path
            .appending("/") ?? "/.Trash/"
        let urls = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
        return urls.filter { url in
            let path = url.standardizedFileURL.path
            return !path.hasPrefix(trashPrefix) && !path.contains("/.Trash/")
        }
    }

    nonisolated static func isInstalledOnMissingVolume(_ bundleID: String) -> Bool {
        let fm = FileManager.default
        for url in allInstalledNonTrashURLs(for: bundleID) {
            let path = url.standardizedFileURL.path
            if path.hasPrefix("/Volumes/") && !fm.fileExists(atPath: path) {
                return true
            }
            if let reachable = try? url.checkResourceIsReachable(), !reachable {
                return true
            }
        }
        return false
    }

    nonisolated static func isInstalledOrRunningAppOrHelper(_ bundleID: String, runningBundleIDs: Set<String>) -> Bool {
        if runningBundleIDs.contains(bundleID) { return true }
        if !allInstalledNonTrashURLs(for: bundleID).isEmpty { return true }
        let childPrefix = bundleID + "."
        if runningBundleIDs.contains(where: { $0.hasPrefix(childPrefix) }) { return true }
        let parts = bundleID.split(separator: ".")
        if parts.count >= 2 {
            for end in 2...parts.count {
                let prefixID = parts.prefix(end).joined(separator: ".")
                if runningBundleIDs.contains(prefixID) { return true }
                if !allInstalledNonTrashURLs(for: prefixID).isEmpty { return true }
            }
        }
        return false
    }

    nonisolated static func recordObservedTrashDeletions(
        _ trashedApps: [String: String],
        defaults: UserDefaults = BTNPreferences.resolveHTTDefaults() ?? .standard
    ) {
        var stored = loadDeletionEvidence(defaults: defaults)
        var changed = false
        let now = Date()
        for (bundleID, appName) in trashedApps {
            if stored[bundleID]?.appName != appName {
                stored[bundleID] = ObservedDeletionRecord(appName: appName, observedAt: now)
                changed = true
            }
        }
        // Prune records for apps that are now reinstalled outside Trash.
        for bundleID in Array(stored.keys) where !allInstalledNonTrashURLs(for: bundleID).isEmpty {
            stored.removeValue(forKey: bundleID)
            changed = true
        }
        if changed, let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: evidenceDefaultsKey)
        }
    }

    nonisolated static func confirmedDeletedApp(
        bundleID: String,
        trashedApps: [String: String],
        runningBundleIDs: Set<String>,
        defaults: UserDefaults = BTNPreferences.resolveHTTDefaults() ?? .standard
    ) -> (appName: String, inTrash: Bool)? {
        if let appName = trashedApps[bundleID] {
            return (appName, true)
        }
        let stored = loadDeletionEvidence(defaults: defaults)
        guard let record = stored[bundleID] else { return nil }
        guard !isInstalledOrRunningAppOrHelper(bundleID, runningBundleIDs: runningBundleIDs),
              !isInstalledOnMissingVolume(bundleID) else {
            return nil
        }
        return (record.appName, false)
    }

    nonisolated private static func loadDeletionEvidence(defaults: UserDefaults) -> [String: ObservedDeletionRecord] {
        guard let data = defaults.data(forKey: evidenceDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: ObservedDeletionRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

enum PlainPreferencePolicy {
    private static let maxPlainPreferenceBytes: Int64 = 256 * 1024

    private static let exactScalarKeys: Set<String> = [
        "AppleInterfaceStyle",
        "NSQuitAlwaysKeepsWindows",
        "NSNavPanelExpandedStateForSaveMode",
        "NSNavPanelExpandedStateForSaveMode2",
        "PMPrintingExpandedStateForPrint",
        "PMPrintingExpandedStateForPrint2",
        "SUEnableAutomaticChecks",
        "SUHasLaunchedBefore",
        "SULastCheckTime",
        "SUScheduledCheckInterval",
        "SUAutomaticallyUpdate",
        "SUAllowsAutomaticUpdates",
        "WebAutomaticSpellingCorrectionEnabled",
        "launchAtLogin",
        "startAtLogin",
        "autoStart",
        "autostart",
        "openAtLogin",
        "showInMenuBar",
        "menuBarOnly",
        "appearance",
        "theme",
        "colorScheme",
        "volume",
        "soundVolume",
        "muted",
        "isMuted",
        "notificationsEnabled",
        "analyticsEnabled",
        "telemetryEnabled",
        "hasCompletedOnboarding",
        "onboardingCompleted",
        "firstLaunch",
        "isFirstLaunch"
    ]

    private static let allowedPrefixes: [String] = [
        "NSWindow Frame ",
        "NSSplitView Subview Frames ",
        "NSTableView Columns "
    ]

    private static let stringAllowedExactKeys: Set<String> = [
        "AppleInterfaceStyle",
        "appearance",
        "theme",
        "colorScheme"
    ]

    nonisolated static func isPlainSafePreference(
        at url: URL,
        stat st: stat,
        currentUID: uid_t
    ) -> Bool {
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              st.st_uid == currentUID,
              st.st_nlink == 1,
              Int64(st.st_size) <= maxPlainPreferenceBytes else {
            return false
        }
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            return false
        }
        if data.isEmpty { return true }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else {
            return false
        }
        for (key, value) in dict {
            guard isAllowedKey(key), isAllowedScalarValue(value, forKey: key) else {
                return false
            }
        }
        return true
    }

    nonisolated private static func isAllowedKey(_ key: String) -> Bool {
        if exactScalarKeys.contains(key) { return true }
        return allowedPrefixes.contains { key.hasPrefix($0) }
    }

    private static let allowedAppearanceValues: Set<String> = [
        "dark", "light", "system", "auto", "automatic", "default", "graphite", "aqua"
    ]

    nonisolated private static func isAllowedScalarValue(_ value: Any, forKey key: String) -> Bool {
        if value is Bool || value is NSNumber || value is Date {
            return true
        }
        if let str = value as? String {
            guard str.count <= 128 && !str.contains("\n") && !str.contains("\r") else {
                return false
            }
            if stringAllowedExactKeys.contains(key) {
                return allowedAppearanceValues.contains(str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
            if key.hasPrefix("NSWindow Frame ") {
                let parts = str.split(separator: " ", omittingEmptySubsequences: true)
                return (parts.count == 4 || parts.count == 8) && parts.allSatisfy { Double($0)?.isFinite == true }
            }
            if allowedPrefixes.contains(where: { key.hasPrefix($0) }) {
                let allowedChars = CharacterSet(charactersIn: "0123456789.-, ")
                return !str.isEmpty && str.unicodeScalars.allSatisfy { allowedChars.contains($0) }
            }
            return false
        }
        return false
    }
}

enum RetiredAppContentScanner {
    private static let maxPlistBytes: Int64 = 256 * 1024

    private static let plistConversationKeys: Set<String> = [
        "conversations", "conversation", "messages", "chatHistory", "threads"
    ]
    private static let plistDraftKeys: Set<String> = [
        "drafts", "draft"
    ]
    private static let plistDocumentKeys: Set<String> = [
        "documents", "notes", "projects"
    ]

    private static let authoredDocumentExtensions: Set<String> = [
        "md", "markdown", "rtf", "rtfd", "pdf", "doc", "docx",
        "pages", "numbers", "key", "xls", "xlsx", "ppt", "pptx",
        "note", "notes", "chat", "draft"
    ]

    private static let genericDataExtensions: Set<String> = [
        "txt", "csv", "json", "sqlite", "db", "realm"
    ]

    private static let ignoredDirectoryNames: Set<String> = [
        "cache", "caches", "gpucache", "shadercache", "code cache", "dawngraphitecache", "dawnwebgpucache",
        "framework", "frameworks", "crash", "crashes", "crashreporter", "crashpad",
        "update", "updates", "updater", "autoupdate", "log", "logs", "temp", "tmp"
    ]

    private static let ignoredMetadataFileNames: Set<String> = [
        "settings.json", "config.json", "preferences.json", "manifest.json", "package.json",
        "license.txt", "readme.txt", "changelog.txt", "readme.md", "license.md", "changelog.md"
    ]

    nonisolated static func scanEvidence(
        at url: URL,
        isDirectory: Bool,
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> PersonalContentEvidence? {
        if !isDirectory {
            let stdPath = url.standardizedFileURL.path
            guard !hasSymlinkAncestor(stdPath),
                  let st = lstatInfo(stdPath),
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  st.st_nlink == 1,
                  st.st_size > 0,
                  Int64(st.st_size) <= maxPlistBytes else {
                return nil
            }
            return scanPlistEvidence(at: url)
        }
        return scanDirectoryEvidence(at: url, hasSymlinkAncestor: hasSymlinkAncestor, lstatInfo: lstatInfo)
    }

    nonisolated private static func scanPlistEvidence(at url: URL) -> PersonalContentEvidence? {
        guard url.pathExtension.lowercased() == "plist",
              let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else {
            return nil
        }
        var categories: [String] = []
        if dict.contains(where: { plistConversationKeys.contains($0.key) && isNonEmptyValue($0.value) }) {
            categories.append("대화")
        }
        if dict.contains(where: { plistDraftKeys.contains($0.key) && isNonEmptyValue($0.value) }) {
            categories.append("초안")
        }
        if dict.contains(where: { plistDocumentKeys.contains($0.key) && isNonEmptyValue($0.value) }) {
            categories.append("문서")
        }
        return categories.isEmpty ? nil : PersonalContentEvidence(categories: categories)
    }

    nonisolated private static func isNonEmptyValue(_ value: Any) -> Bool {
        if let arr = value as? [Any] { return !arr.isEmpty }
        if let dict = value as? [String: Any] { return !dict.isEmpty }
        if let str = value as? String { return !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let data = value as? Data { return !data.isEmpty }
        return false
    }

    private struct ScanDirContext {
        let url: URL
        let depth: Int
        let inConversation: Bool
        let inDraft: Bool
        let inDocument: Bool
    }

    nonisolated private static func isConversationDirName(_ name: String) -> Bool {
        name == "conversations" || name == "conversation" || name == "chats" || name == "chat"
            || name == "messages" || name == "threads"
            || name.hasPrefix("conversations-") || name.hasPrefix("chat-")
            || name.hasPrefix("messages-") || name.hasPrefix("threads-")
    }

    nonisolated private static func isDraftDirName(_ name: String) -> Bool {
        name == "drafts" || name == "draft" || name.hasPrefix("drafts-") || name.hasPrefix("draft-")
    }

    nonisolated private static func isDocumentDirName(_ name: String) -> Bool {
        name == "documents" || name == "document" || name == "notes" || name == "note"
            || name == "journals" || name == "journal"
            || name.hasPrefix("documents-") || name.hasPrefix("notes-")
    }

    nonisolated private static func scanDirectoryEvidence(
        at rootURL: URL,
        hasSymlinkAncestor: (String) -> Bool,
        lstatInfo: (String) -> stat?
    ) -> PersonalContentEvidence? {
        let fm = FileManager.default
        var foundConversations = false
        var foundDrafts = false
        var foundDocuments = false
        var queue: [ScanDirContext] = [
            ScanDirContext(url: rootURL, depth: 0, inConversation: false, inDraft: false, inDocument: false)
        ]
        var visited = 0
        let maxEntries = 400
        let maxDepth = 4

        while !queue.isEmpty && visited < maxEntries {
            let current = queue.removeFirst()
            guard current.depth < maxDepth else { continue }
            guard let entries = try? fm.contentsOfDirectory(
                at: current.url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for entry in entries {
                visited += 1
                if visited > maxEntries { break }
                let stdPath = entry.standardizedFileURL.path
                guard !hasSymlinkAncestor(stdPath), let st = lstatInfo(stdPath) else { continue }
                let kind = st.st_mode & mode_t(S_IFMT)
                let name = entry.lastPathComponent.lowercased()

                if kind == mode_t(S_IFDIR) {
                    if ignoredDirectoryNames.contains(name) {
                        continue
                    }
                    queue.append(ScanDirContext(
                        url: entry,
                        depth: current.depth + 1,
                        inConversation: current.inConversation || isConversationDirName(name),
                        inDraft: current.inDraft || isDraftDirName(name),
                        inDocument: current.inDocument || isDocumentDirName(name)
                    ))
                } else if kind == mode_t(S_IFREG), st.st_size > 0 {
                    if ignoredMetadataFileNames.contains(name) {
                        continue
                    }
                    let ext = entry.pathExtension.lowercased()
                    if ext == "chat" {
                        foundConversations = true
                    } else if ext == "draft" {
                        foundDrafts = true
                    } else if authoredDocumentExtensions.contains(ext) {
                        if current.inConversation {
                            foundConversations = true
                        } else if current.inDraft {
                            foundDrafts = true
                        } else {
                            foundDocuments = true
                        }
                    } else if current.inConversation || current.inDraft || (current.inDocument && genericDataExtensions.contains(ext)) {
                        if current.inConversation {
                            foundConversations = true
                        } else if current.inDraft {
                            foundDrafts = true
                        } else {
                            foundDocuments = true
                        }
                    }
                }
            }
        }

        var categories: [String] = []
        if foundConversations { categories.append("대화") }
        if foundDrafts { categories.append("초안") }
        if foundDocuments { categories.append("문서") }
        return categories.isEmpty ? nil : PersonalContentEvidence(categories: categories)
    }
}
