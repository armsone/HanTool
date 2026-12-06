import AppKit
import CryptoKit
import Foundation

// MARK: - Models

enum FileCareVolumeStatus: String, Codable, Sendable {
    case normal
    case warning
    case critical
    case unknown

    var koreanLabel: String {
        switch self {
        case .normal: return "여유"
        case .warning: return "부족 주의"
        case .critical: return "공간 부족"
        case .unknown: return "확인 불가"
        }
    }
}

struct FileCareVolumeInfo: Codable, Sendable, Equatable {
    let availableBytes: Int64
    let totalBytes: Int64
    let status: FileCareVolumeStatus
}

struct FileCareItem: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let path: String
    let name: String
    let sizeBytes: Int64
    let modifiedAt: Date?
    let note: String?
}

struct FileCareDuplicateGroup: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let sha256: String
    let sizeBytes: Int64
    let wastedBytes: Int64
    let files: [FileCareItem]
}

struct FileCareReport: Codable, Sendable, Equatable {
    let timestamp: Date
    let scope: String
    let units: String
    let partial: Bool
    let skippedCount: Int
    let volume: FileCareVolumeInfo
    let largeFiles: [FileCareItem]
    let oldInstallers: [FileCareItem]
    let duplicateGroups: [FileCareDuplicateGroup]
    let appCaches: [FileCareItem]
    let leftoverCandidates: [FileCareItem]
    let folderBreakdown: [FileCareItem]

    static func encodeJSON(_ report: FileCareReport) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Scanner

enum FileCareScanner {
    static let largeFileThresholdBytes: Int64 = 100 * 1024 * 1024 // 100 MB
    static let oldInstallerAgeSeconds: TimeInterval = 30 * 24 * 60 * 60 // 30 days
    static let installerExtensions: Set<String> = ["dmg", "pkg", "iso", "xip"]

    private static let sharedOrSystemPrefixes: [String] = [
        "com.apple.",
        "group.",
        "system.",
        "org.apple."
    ]

    static func scan(rootURL: URL, folderOnly: Bool = false) -> FileCareReport {
        let now = Date()
        var skippedCount = 0
        var partial = false

        let volume = readVolumeInfo(at: rootURL)
        var folderSizes: [String: Int64] = [:]
        var largeFiles: [FileCareItem] = []
        var oldInstallers: [FileCareItem] = []
        var sizeBuckets: [Int64: [(url: URL, name: String, modified: Date?, fileID: AnyHashable?)]] = [:]

        let rootStandardizedPath = rootURL.standardizedFileURL.path
        let rootPrefix = rootStandardizedPath.hasSuffix("/") ? rootStandardizedPath : rootStandardizedPath + "/"

        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .isPackageKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .fileResourceIdentifierKey,
            .linkCountKey
        ]

        let options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: options,
            errorHandler: { _, _ in
                skippedCount += 1
                partial = true
                return !Task.isCancelled
            }
        ) {
            for case let fileURL as URL in enumerator {
                if Task.isCancelled {
                    partial = true
                    break
                }
                guard let values = try? fileURL.resourceValues(forKeys: resourceKeys) else {
                    skippedCount += 1
                    partial = true
                    continue
                }
                if values.isSymbolicLink == true {
                    if values.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                if values.isPackage == true {
                    enumerator.skipDescendants()
                    continue
                }
                if values.isUbiquitousItem == true,
                   values.ubiquitousItemDownloadingStatus == .notDownloaded {
                    skippedCount += 1
                    continue
                }
                guard values.isRegularFile == true else { continue }

                let size = Int64(values.fileSize ?? 0)
                let name = fileURL.lastPathComponent
                let modified = values.contentModificationDate

                let fileStdPath = fileURL.standardizedFileURL.path
                if fileStdPath.hasPrefix(rootPrefix) {
                    let relPath = String(fileStdPath.dropFirst(rootPrefix.count))
                    if let slashIdx = relPath.firstIndex(of: "/") {
                        let topFolder = String(relPath[..<slashIdx])
                        if !topFolder.hasPrefix(".") {
                            folderSizes[topFolder, default: 0] += size
                        }
                    }
                }

                if size >= largeFileThresholdBytes {
                    largeFiles.append(FileCareItem(
                        id: fileURL.path,
                        path: fileURL.path,
                        name: name,
                        sizeBytes: size,
                        modifiedAt: modified,
                        note: nil
                    ))
                }

                let ext = fileURL.pathExtension.lowercased()
                let isOld = modified.map { now.timeIntervalSince($0) >= oldInstallerAgeSeconds } ?? false
                if installerExtensions.contains(ext) && isOld {
                    oldInstallers.append(FileCareItem(
                        id: fileURL.path,
                        path: fileURL.path,
                        name: name,
                        sizeBytes: size,
                        modifiedAt: modified,
                        note: "설치 파일"
                    ))
                }

                if size > 0 {
                    let fileID = values.fileResourceIdentifier as? AnyHashable
                    sizeBuckets[size, default: []].append((fileURL, name, modified, fileID))
                }
            }
        } else {
            partial = true
            skippedCount += 1
        }

        let folderBreakdown = folderSizes.map { folderName, size in
            let folderPath = rootURL.appendingPathComponent(folderName, isDirectory: true).path
            return FileCareItem(
                id: folderPath,
                path: folderPath,
                name: folderName,
                sizeBytes: size,
                modifiedAt: nil,
                note: nil
            )
        }.sorted { $0.sizeBytes > $1.sizeBytes }

        let duplicateGroups = findDuplicates(in: sizeBuckets, partial: &partial, skippedCount: &skippedCount)
        let appCaches = folderOnly ? [] : scanAppCaches(skippedCount: &skippedCount, partial: &partial)
        let leftovers = folderOnly ? [] : scanLeftovers(skippedCount: &skippedCount, partial: &partial)

        largeFiles.sort { $0.sizeBytes > $1.sizeBytes }
        oldInstallers.sort { $0.sizeBytes > $1.sizeBytes }

        return FileCareReport(
            timestamp: now,
            scope: rootURL.path,
            units: "bytes",
            partial: partial,
            skippedCount: skippedCount,
            volume: volume,
            largeFiles: largeFiles,
            oldInstallers: oldInstallers,
            duplicateGroups: duplicateGroups,
            appCaches: appCaches,
            leftoverCandidates: leftovers,
            folderBreakdown: folderBreakdown
        )
    }

    // MARK: - Helpers

    private static func readVolumeInfo(at url: URL) -> FileCareVolumeInfo {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity.map({ Int64($0) }),
              let available = values.volumeAvailableCapacityForImportantUsage else {
            return FileCareVolumeInfo(availableBytes: 0, totalBytes: 0, status: .unknown)
        }
        let fiveGB: Int64 = 5 * 1024 * 1024 * 1024
        let twentyGB: Int64 = 20 * 1024 * 1024 * 1024
        let status: FileCareVolumeStatus
        if available < fiveGB {
            status = .critical
        } else if available < twentyGB || (total > 0 && Double(available) / Double(total) < 0.10) {
            status = .warning
        } else {
            status = .normal
        }
        return FileCareVolumeInfo(availableBytes: available, totalBytes: total, status: status)
    }

    private static func directorySize(
        at url: URL,
        skippedCount: inout Int,
        partial: inout Bool
    ) -> Int64 {
        var localSkipped = 0
        var localPartial = false
        defer {
            skippedCount += localSkipped
            if localPartial { partial = true }
        }

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, _ in
                localSkipped += 1
                localPartial = true
                return !Task.isCancelled
            }
        ) else {
            localPartial = true
            localSkipped += 1
            return 0
        }

        var total: Int64 = 0
        for case let itemURL as URL in enumerator {
            if Task.isCancelled {
                localPartial = true
                break
            }
            guard let values = try? itemURL.resourceValues(forKeys: keys) else {
                localSkipped += 1
                localPartial = true
                continue
            }
            if values.isSymbolicLink == true { continue }
            if values.isUbiquitousItem == true,
               values.ubiquitousItemDownloadingStatus == .notDownloaded {
                continue
            }
            if values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    private static func findDuplicates(
        in sizeBuckets: [Int64: [(url: URL, name: String, modified: Date?, fileID: AnyHashable?)]],
        partial: inout Bool,
        skippedCount: inout Int
    ) -> [FileCareDuplicateGroup] {
        var groups: [FileCareDuplicateGroup] = []

        for (size, candidates) in sizeBuckets where candidates.count >= 2 {
            if Task.isCancelled {
                partial = true
                break
            }
            // Deduplicate hardlinks sharing the same fileResourceIdentifier
            var seenIDs = Set<AnyHashable>()
            var uniqueCandidates: [(url: URL, name: String, modified: Date?, fileID: AnyHashable?)] = []
            for item in candidates {
                if let fid = item.fileID {
                    if seenIDs.contains(fid) { continue }
                    seenIDs.insert(fid)
                }
                uniqueCandidates.append(item)
            }
            guard uniqueCandidates.count >= 2 else { continue }

            var hashBuckets: [String: [FileCareItem]] = [:]
            for item in uniqueCandidates {
                if Task.isCancelled {
                    partial = true
                    break
                }
                guard let digest = chunkedSHA256(at: item.url) else {
                    skippedCount += 1
                    partial = true
                    continue
                }
                hashBuckets[digest, default: []].append(FileCareItem(
                    id: item.url.path,
                    path: item.url.path,
                    name: item.name,
                    sizeBytes: size,
                    modifiedAt: item.modified,
                    note: nil
                ))
            }

            for (digest, items) in hashBuckets where items.count >= 2 {
                let sortedItems = items.sorted { $0.path < $1.path }
                let wasted = size * Int64(sortedItems.count - 1)
                groups.append(FileCareDuplicateGroup(
                    id: "\(size)-\(digest)",
                    sha256: digest,
                    sizeBytes: size,
                    wastedBytes: wasted,
                    files: sortedItems
                ))
            }
        }

        groups.sort { $0.wastedBytes > $1.wastedBytes }
        return groups
    }

    static func chunkedSHA256(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var hasher = SHA256()
        let chunkSize = 1024 * 1024 // 1 MB
        do {
            while true {
                if Task.isCancelled { return nil }
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { break }
                hasher.update(data: data)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func scanAppCaches(skippedCount: inout Int, partial: inout Bool) -> [FileCareItem] {
        guard let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return []
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: cachesURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            partial = true
            skippedCount += 1
            return []
        }

        var items: [FileCareItem] = []
        for entry in entries {
            if Task.isCancelled {
                partial = true
                break
            }
            guard let values = try? entry.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true else {
                continue
            }
            let size: Int64
            if values.isDirectory == true {
                size = directorySize(at: entry, skippedCount: &skippedCount, partial: &partial)
            } else {
                let fileSize = (try? entry.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                size = Int64(fileSize)
            }
            if size > 0 {
                let rawName = entry.lastPathComponent
                let displayName: String
                let note: String?
                if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawName) {
                    let appName = FileManager.default.displayName(atPath: appURL.path)
                        .replacingOccurrences(of: ".app", with: "")
                    displayName = "\(appName) (\(rawName))"
                    note = nil
                } else {
                    displayName = rawName
                    note = "미확인 캐시"
                }
                items.append(FileCareItem(
                    id: entry.path,
                    path: entry.path,
                    name: displayName,
                    sizeBytes: size,
                    modifiedAt: nil,
                    note: note
                ))
            }
        }
        items.sort { $0.sizeBytes > $1.sizeBytes }
        return items
    }

    private static func scanLeftovers(skippedCount: inout Int, partial: inout Bool) -> [FileCareItem] {
        guard let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return []
        }
        let subdirs = ["Application Support", "Caches", "Preferences", "Containers"]
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        var candidates: [FileCareItem] = []

        for subdir in subdirs {
            let dirURL = libraryURL.appendingPathComponent(subdir, isDirectory: true)
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for entry in entries {
                if Task.isCancelled {
                    partial = true
                    break
                }
                guard let values = try? entry.resourceValues(forKeys: keys),
                      values.isSymbolicLink != true else {
                    continue
                }
                let rawName = entry.lastPathComponent
                let bundleID = rawName.hasSuffix(".plist")
                    ? String(rawName.dropLast(6))
                    : rawName

                guard isBundleIdentifierCandidate(bundleID) else { continue }
                guard !isInstalledAppOrHelper(bundleID) else {
                    continue
                }

                let size: Int64
                if values.isDirectory == true {
                    size = directorySize(at: entry, skippedCount: &skippedCount, partial: &partial)
                } else {
                    size = Int64(values.fileSize ?? 0)
                }

                candidates.append(FileCareItem(
                    id: entry.path,
                    path: entry.path,
                    name: "\(subdir)/\(rawName)",
                    sizeBytes: size,
                    modifiedAt: nil,
                    note: "미확인 잔여물 추정(\(bundleID))"
                ))
            }
        }

        candidates.sort { $0.sizeBytes > $1.sizeBytes }
        return candidates
    }

    private static func isInstalledAppOrHelper(_ bundleID: String) -> Bool {
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil {
            return true
        }
        let parts = bundleID.split(separator: ".")
        if parts.count > 3 {
            let parentID = parts.prefix(3).joined(separator: ".")
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: parentID) != nil {
                return true
            }
        }
        return false
    }

    private static func isBundleIdentifierCandidate(_ value: String) -> Bool {
        let lower = value.lowercased()
        if sharedOrSystemPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return false
        }
        let parts = lower.split(separator: ".")
        return parts.count >= 3 && parts.allSatisfy { !$0.isEmpty }
    }
}
