import AppKit
import Foundation
import SQLite3
import SwiftUI
import HTTThemeCore

enum DeepCareCategory: String, CaseIterable, Identifiable, Sendable {
    case unconfirmedCache = "미확인 캐시"
    case suspectedLeftover = "삭제된 앱 잔여물 추정"

    var id: String { rawValue }
}

enum DeepCareProof: Equatable, Sendable {
    case confirmedUninstalledInTrash(appName: String, bundleID: String)
    case verifiedRetiredPlainPreference(appName: String, bundleID: String)
    case personalContentPrompt(appName: String, bundleID: String, evidence: PersonalContentEvidence)
    case verifiedRegenerableCache(appName: String, detail: String)
    case verifiedRetiredBrowserGraphicsCache(appName: String, leafName: String)
    case verifiedStaleEmptyTestPreference(family: String)
    case verifiedTestPreference(detail: String)
    case verifiedUnusedHelperContainer(helperBundleID: String, parentAppName: String, parentBundleID: String)
    case manualReviewNeeded(reason: String)

    var isConfirmedSafe: Bool {
        switch self {
        case .verifiedRetiredPlainPreference, .verifiedRegenerableCache, .verifiedRetiredBrowserGraphicsCache, .verifiedStaleEmptyTestPreference, .verifiedTestPreference, .verifiedUnusedHelperContainer:
            return true
        case .confirmedUninstalledInTrash, .personalContentPrompt, .manualReviewNeeded:
            return false
        }
    }

    var badgeText: String {
        switch self {
        case .verifiedRetiredPlainPreference, .verifiedRegenerableCache, .verifiedRetiredBrowserGraphicsCache, .verifiedStaleEmptyTestPreference, .verifiedTestPreference, .verifiedUnusedHelperContainer:
            return "자동 정리"
        case .confirmedUninstalledInTrash, .personalContentPrompt, .manualReviewNeeded:
            return "직접 확인"
        }
    }

    var reasonText: String {
        switch self {
        case .confirmedUninstalledInTrash(let appName, let bundleID):
            return "휴지통의 삭제된 앱(\(appName), \(bundleID))과 일치"
        case .verifiedRetiredPlainPreference(let appName, _):
            return "\(appName)의 삭제 확인된 일반 설정"
        case .personalContentPrompt(let appName, _, let evidence):
            return evidence.promptQuestion(appName: appName)
        case .verifiedRegenerableCache(let appName, let detail):
            return "\(appName)의 재생성 가능한 캐시(\(detail))"
        case .verifiedRetiredBrowserGraphicsCache(let appName, let leafName):
            return "\(appName)의 재생성 가능한 Chromium 그래픽 캐시(\(leafName))"
        case .verifiedStaleEmptyTestPreference(let family):
            return "\(family)의 24시간 지난 빈 임시 테스트 설정"
        case .verifiedTestPreference(let detail):
            return "검증된 임시 테스트 설정(\(detail))"
        case .verifiedUnusedHelperContainer(let helperBundleID, let parentAppName, _):
            return "\(parentAppName)의 미사용 헬퍼·위젯 컨테이너(\(helperBundleID))"
        case .manualReviewNeeded(let reason):
            return reason
        }
    }
}

struct DeepCareCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let category: DeepCareCategory
    let name: String
    let path: String
    let rootPath: String
    let bundleID: String?
    let sizeBytes: Int64
    let proof: DeepCareProof
    let dev: dev_t
    let ino: ino_t
    let isDirectory: Bool
    let isSelectable: Bool
    let mtimeSec: Int
    let mtimeNsec: Int
    let uid: uid_t
}

struct DeepCareHoldSummary: Equatable, Sendable {
    var settingsNeededCount: Int = 0
    var appDataProfileCount: Int = 0
    var unrecognizedOrWalCacheCount: Int = 0
    var protectedOrBlockedCount: Int = 0

    var hasAny: Bool {
        settingsNeededCount > 0 || appDataProfileCount > 0 || unrecognizedOrWalCacheCount > 0 || protectedOrBlockedCount > 0
    }
}

struct DeepCareScanResult: Equatable, Sendable {
    let candidates: [DeepCareCandidate]
    let skippedCount: Int
    let holdSummary: DeepCareHoldSummary
    let errorMessage: String?
}

struct DeepCareTrashSummary: Equatable, Sendable {
    let movedCount: Int
    let movedBytes: Int64
    let skippedCount: Int
    let skippedReasons: [String]
}

enum DeepCareScanner {
    private static let allowedLibrarySubdirs: [String] = [
        "Application Support",
        "Preferences",
        "Containers"
    ]

    private static let sharedOrSystemPrefixes: [String] = [
        "com.apple.",
        "group.",
        "system.",
        "systemgroup.",
        "org.apple.",
        "apple."
    ]

    private static let disposableTestPreferenceFamilies: [String] = [
        "TrackpadGuard.AppStateTests",
        "hanbra.tmp",
        "hantool.fixture",
        "hantool.scratch"
    ]

    private static let retainedExactDomains: Set<String> = [
        "com.hanstree.htt.ccmb",
        "com.codex.creditmenubar",
        "com.github.Electron",
        "com.revenuecat.user_defaults",
        "org.sparkle-project.Sparkle.Autoupdate",
        "com.segment.storage.oai",
        "com.google.gmp.measurement.monitor",
        "jetbrains.ai.csat",
        "com.local.hantool-queue-check",
        "com.hanstree.local.HanBraProbe",
        "com.local.hantool-recovtest"
    ]

    private static let ownerTiedPreferenceDomains: [(prefDomain: String, ownerBundleIDs: [String])] = [
        ("com.microsoft.office", ["com.microsoft.Word", "com.microsoft.Excel", "com.microsoft.Powerpoint"]),
        ("com.microsoft.shared", ["com.microsoft.Word", "com.microsoft.Excel", "com.microsoft.Powerpoint"]),
        ("com.microsoft.autoupdate2", ["com.microsoft.Word", "com.microsoft.Excel", "com.microsoft.Powerpoint"]),
        ("com.microsoft.autoupdate", ["com.microsoft.Word", "com.microsoft.Excel", "com.microsoft.Powerpoint"]),
        ("com.dropbox.DropboxMacUpdate", ["com.getdropbox.dropbox"]),
        ("DropboxMacUpdate", ["com.getdropbox.dropbox"]),
        ("com.docker.dockerdesktop", ["com.docker.docker"]),
        ("dockerdesktop", ["com.docker.docker"]),
        ("com.electron.dockerdesktop", ["com.docker.docker"]),
        ("com.google.android.emulator", ["com.google.android.studio"]),
        ("com.android.Emulator", ["com.google.android.studio"]),
        ("com.roblox.RobloxPlayerChannel", ["com.roblox.RobloxPlayer", "com.roblox.Roblox"]),
        ("com.hegenberg.BetterTouchTool-setapp", ["com.hegenberg.BetterTouchTool"]),
        ("com.google.Keystone.Agent", ["com.google.Chrome"])
    ]

    private static let protectedSharedCacheNames: Set<String> = [
        "homebrew", "pip", "npm", "yarn", "pnpm", "go", "go-build",
        "clang", "llvm", "swiftpm", "org.swift.swiftpm", "cloudkit",
        "familycircled", "node_modules", "carthage", "cocoapods",
        "gradle", "maven", "cargo", "rustup", "pyenv", "rbenv",
        "nvm", "conda", "anaconda", "miniconda", "docker", "podman",
        "lima", "orbstack", "geo", "siri", "spotlight", "webkit",
        "safari", "xcode", "coresimulator", "devtools"
    ]

    nonisolated static func scan() -> DeepCareScanResult {
        let fm = FileManager.default
        let currentUID = getuid()
        guard let libraryURL = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return DeepCareScanResult(candidates: [], skippedCount: 0, holdSummary: DeepCareHoldSummary(), errorMessage: "Library 폴더를 찾을 수 없습니다.")
        }

        let trashedApps = trashedAppBundleIDs()
        RetiredAppLocator.recordObservedTrashDeletions(trashedApps)
        let runningBundleIDs = runningAppBundleIDs()
        let now = Date().timeIntervalSince1970
        var seenPaths = Set<String>()
        var candidates: [DeepCareCandidate] = []
        var skippedCount = 0
        var holdSummary = DeepCareHoldSummary()

        for subdir in allowedLibrarySubdirs {
            if Task.isCancelled { break }
            let dirURL = libraryURL.appendingPathComponent(subdir, isDirectory: true).standardizedFileURL
            guard !hasSymlinkAncestor(path: dirURL.path) else {
                skippedCount += 1
                continue
            }
            guard let entries = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for entry in entries {
                if Task.isCancelled { break }
                let stdURL = entry.standardizedFileURL
                let path = stdURL.path
                guard !seenPaths.contains(path) else { continue }
                guard !hasSymlinkAncestor(path: path) else {
                    skippedCount += 1
                    continue
                }
                guard let st = lstatInfo(at: path), st.st_uid == currentUID else {
                    skippedCount += 1
                    continue
                }
                let kind = st.st_mode & mode_t(S_IFMT)
                guard kind == mode_t(S_IFDIR) || kind == mode_t(S_IFREG) else { continue }
                let isDir = kind == mode_t(S_IFDIR)

                let rawName = stdURL.lastPathComponent
                let bundleID = rawName.hasSuffix(".plist") ? String(rawName.dropLast(6)) : rawName
                guard isBundleIdentifierCandidate(bundleID) else { continue }
                guard !isProtectedSharedOrSystemName(bundleID) else {
                    holdSummary.protectedOrBlockedCount += 1
                    continue
                }
                guard !isProtectedRetainedDomain(bundleID, runningBundleIDs: runningBundleIDs) else {
                    holdSummary.protectedOrBlockedCount += 1
                    continue
                }
                var preverifiedHelperProof: DeepCareProof?
                if isInstalledOrRunningAppOrHelper(bundleID, runningBundleIDs: runningBundleIDs) {
                    guard subdir == "Containers",
                          isDir,
                          !runningBundleIDs.contains(bundleID),
                          NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) == nil,
                          let verifiedHelper = HelperContainerCare.verifyCandidate(
                              at: stdURL,
                              bundleID: bundleID,
                              currentUID: currentUID,
                              runningBundleIDs: runningBundleIDs,
                              trashedApps: trashedApps,
                              hasSymlinkAncestor: hasSymlinkAncestor(path:),
                              lstatInfo: lstatInfo(at:)
                          ) else {
                        continue
                    }
                    preverifiedHelperProof = .verifiedUnusedHelperContainer(
                        helperBundleID: verifiedHelper.helperBundleID,
                        parentAppName: verifiedHelper.parentAppName,
                        parentBundleID: verifiedHelper.parentBundleID
                    )
                }

                if subdir == "Application Support", isDir, hasNativeMessagingHosts(at: stdURL) {
                    holdSummary.protectedOrBlockedCount += 1
                    continue
                }

                if subdir == "Application Support", isDir, !isBrowserDataDomain(bundleID) {
                    let graphicsLeaves = verifiedRetiredBrowserGraphicsLeaves(
                        in: stdURL,
                        currentUID: currentUID,
                        now: now
                    )
                    if !graphicsLeaves.isEmpty {
                        var safeTotal: Int64 = 0
                        for leaf in graphicsLeaves {
                            let leafPath = leaf.url.standardizedFileURL.path
                            guard !seenPaths.contains(leafPath) else { continue }
                            seenPaths.insert(leafPath)
                            safeTotal += leaf.size
                            candidates.append(DeepCareCandidate(
                                id: leafPath,
                                category: .unconfirmedCache,
                                name: "\(bundleID)/\(leaf.leafName)",
                                path: leafPath,
                                rootPath: dirURL.path,
                                bundleID: bundleID,
                                sizeBytes: leaf.size,
                                proof: .verifiedRetiredBrowserGraphicsCache(appName: bundleID, leafName: leaf.leafName),
                                dev: leaf.stat.st_dev,
                                ino: leaf.stat.st_ino,
                                isDirectory: true,
                                isSelectable: true,
                                mtimeSec: leaf.stat.st_mtimespec.tv_sec,
                                mtimeNsec: leaf.stat.st_mtimespec.tv_nsec,
                                uid: leaf.stat.st_uid
                            ))
                        }
                        if let totalSize = directorySize(at: stdURL), totalSize > safeTotal {
                            holdSummary.appDataProfileCount += 1
                            holdSummary.unrecognizedOrWalCacheCount += 1
                            seenPaths.insert(path)
                            candidates.append(DeepCareCandidate(
                                id: path,
                                category: .suspectedLeftover,
                                name: "\(subdir)/\(rawName)",
                                path: path,
                                rootPath: dirURL.path,
                                bundleID: bundleID,
                                sizeBytes: totalSize - safeTotal,
                                proof: .manualReviewNeeded(reason: "안전한 그래픽 캐시만 분리됨 (프로필·앱 데이터 보호)"),
                                dev: st.st_dev,
                                ino: st.st_ino,
                                isDirectory: true,
                                isSelectable: false,
                                mtimeSec: st.st_mtimespec.tv_sec,
                                mtimeNsec: st.st_mtimespec.tv_nsec,
                                uid: st.st_uid
                            ))
                        }
                        continue
                    }
                }

                let proof: DeepCareProof
                var itemSelectable = true
                if subdir == "Preferences",
                   let family = isVerifiedStaleEmptyTestPreference(
                       at: stdURL,
                       rawName: rawName,
                       stat: st,
                       currentUID: currentUID,
                       now: now
                   ) {
                    proof = .verifiedStaleEmptyTestPreference(family: family)
                } else if subdir == "Preferences",
                          let detail = verifiedExactTestPreferenceDetail(
                              at: stdURL,
                              rawName: rawName,
                              stat: st,
                              currentUID: currentUID,
                              runningBundleIDs: runningBundleIDs
                          ) {
                    proof = .verifiedTestPreference(detail: detail)
                } else if subdir == "Preferences", isRecentEmptyRecognizedUUIDFixture(at: stdURL, rawName: rawName, stat: st, currentUID: currentUID) {
                    holdSummary.protectedOrBlockedCount += 1
                    continue
                } else if subdir == "Preferences",
                          let deleted = RetiredAppLocator.confirmedDeletedApp(
                              bundleID: bundleID,
                              trashedApps: trashedApps,
                              runningBundleIDs: runningBundleIDs
                          ),
                          PlainPreferencePolicy.isPlainSafePreference(at: stdURL, stat: st, currentUID: currentUID) {
                    proof = .verifiedRetiredPlainPreference(appName: deleted.appName, bundleID: bundleID)
                } else if let preverifiedHelperProof {
                    proof = preverifiedHelperProof
                } else if subdir == "Containers",
                          isDir,
                          let verifiedHelper = HelperContainerCare.verifyCandidate(
                              at: stdURL,
                              bundleID: bundleID,
                              currentUID: currentUID,
                              runningBundleIDs: runningBundleIDs,
                              trashedApps: trashedApps,
                              hasSymlinkAncestor: hasSymlinkAncestor(path:),
                              lstatInfo: lstatInfo(at:)
                          ) {
                    proof = .verifiedUnusedHelperContainer(
                        helperBundleID: verifiedHelper.helperBundleID,
                        parentAppName: verifiedHelper.parentAppName,
                        parentBundleID: verifiedHelper.parentBundleID
                    )
                } else if let evidence = RetiredAppContentScanner.scanEvidence(
                    at: stdURL,
                    isDirectory: isDir,
                    hasSymlinkAncestor: hasSymlinkAncestor(path:),
                    lstatInfo: lstatInfo(at:)
                ) {
                    let deleted = RetiredAppLocator.confirmedDeletedApp(
                        bundleID: bundleID,
                        trashedApps: trashedApps,
                        runningBundleIDs: runningBundleIDs
                    )
                    let appName = deleted?.appName ?? fallbackDisplayName(for: bundleID)
                    proof = .personalContentPrompt(appName: appName, bundleID: bundleID, evidence: evidence)
                    holdSummary.appDataProfileCount += 1
                } else {
                    if subdir == "Containers" {
                        continue
                    }
                    // Undecidable/opaque/service/support/settings kept silently rather than prompting.
                    proof = .manualReviewNeeded(reason: "일반 설정 외 항목(자동 보류)")
                    itemSelectable = false
                    if subdir == "Application Support" {
                        holdSummary.appDataProfileCount += 1
                    } else {
                        holdSummary.settingsNeededCount += 1
                    }
                }

                guard let size = isDir ? directorySize(at: stdURL) : Int64(st.st_size), size > 0 else {
                    skippedCount += 1
                    continue
                }

                holdSummary.unrecognizedOrWalCacheCount += 1
                seenPaths.insert(path)
                candidates.append(DeepCareCandidate(
                    id: path,
                    category: .suspectedLeftover,
                    name: "\(subdir)/\(rawName)",
                    path: path,
                    rootPath: dirURL.path,
                    bundleID: bundleID,
                    sizeBytes: size,
                    proof: proof,
                    dev: st.st_dev,
                    ino: st.st_ino,
                    isDirectory: isDir,
                    isSelectable: itemSelectable,
                    mtimeSec: st.st_mtimespec.tv_sec,
                    mtimeNsec: st.st_mtimespec.tv_nsec,
                    uid: st.st_uid
                ))
            }
        }

        if let cachesURL = fm.urls(for: .cachesDirectory, in: .userDomainMask).first?.standardizedFileURL,
           !hasSymlinkAncestor(path: cachesURL.path),
           let cacheEntries = try? fm.contentsOfDirectory(
               at: cachesURL,
               includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
               options: [.skipsHiddenFiles]
           ) {
            for entry in cacheEntries {
                if Task.isCancelled { break }
                let stdURL = entry.standardizedFileURL
                let path = stdURL.path
                guard !seenPaths.contains(path) else { continue }
                guard !hasSymlinkAncestor(path: path) else {
                    skippedCount += 1
                    continue
                }
                guard let st = lstatInfo(at: path), st.st_uid == currentUID else {
                    skippedCount += 1
                    continue
                }
                let kind = st.st_mode & mode_t(S_IFMT)
                guard kind == mode_t(S_IFDIR) || kind == mode_t(S_IFREG) else { continue }
                let isDir = kind == mode_t(S_IFDIR)

                let rawName = stdURL.lastPathComponent
                if isProtectedSharedOrSystemName(rawName) {
                    holdSummary.protectedOrBlockedCount += 1
                    continue
                }

                let isAppID = isBundleIdentifierCandidate(rawName)
                if isDir && isAppID && !isRunningAppOrHelper(rawName, runningBundleIDs: runningBundleIDs) &&
                    hasVerifiedNSURLCacheStore(at: stdURL, currentUID: currentUID) {
                    guard let size = directorySize(at: stdURL), size > 0 else {
                        skippedCount += 1
                        continue
                    }
                    seenPaths.insert(path)
                    candidates.append(DeepCareCandidate(
                        id: path,
                        category: .unconfirmedCache,
                        name: rawName,
                        path: path,
                        rootPath: cachesURL.path,
                        bundleID: rawName,
                        sizeBytes: size,
                        proof: .verifiedRegenerableCache(appName: rawName, detail: "NSURLCache (Cache.db)"),
                        dev: st.st_dev,
                        ino: st.st_ino,
                        isDirectory: true,
                        isSelectable: true,
                        mtimeSec: st.st_mtimespec.tv_sec,
                        mtimeNsec: st.st_mtimespec.tv_nsec,
                        uid: st.st_uid
                    ))
                    continue
                }

                if isDir && isAppID && !isRunningAppOrHelper(rawName, runningBundleIDs: runningBundleIDs) {
                    let verifiedSubdirs = verifiedRegenerableCacheSubdirs(in: stdURL, currentUID: currentUID)
                    if !verifiedSubdirs.isEmpty {
                        for sub in verifiedSubdirs {
                            let subPath = sub.url.standardizedFileURL.path
                            guard !seenPaths.contains(subPath) else { continue }
                            seenPaths.insert(subPath)
                            candidates.append(DeepCareCandidate(
                                id: subPath,
                                category: .unconfirmedCache,
                                name: "\(rawName)/\(sub.relativePath)",
                                path: subPath,
                                rootPath: cachesURL.path,
                                bundleID: rawName,
                                sizeBytes: sub.size,
                                proof: .verifiedRegenerableCache(appName: rawName, detail: sub.detail),
                                dev: sub.stat.st_dev,
                                ino: sub.stat.st_ino,
                                isDirectory: true,
                                isSelectable: true,
                                mtimeSec: sub.stat.st_mtimespec.tv_sec,
                                mtimeNsec: sub.stat.st_mtimespec.tv_nsec,
                                uid: sub.stat.st_uid
                            ))
                        }
                        continue
                    }
                }

                if isAppID, let appName = trashedApps[rawName] {
                    guard let size = isDir ? directorySize(at: stdURL) : Int64(st.st_size), size > 0 else {
                        skippedCount += 1
                        continue
                    }
                    holdSummary.unrecognizedOrWalCacheCount += 1
                    seenPaths.insert(path)
                    candidates.append(DeepCareCandidate(
                        id: path,
                        category: .unconfirmedCache,
                        name: rawName,
                        path: path,
                        rootPath: cachesURL.path,
                        bundleID: rawName,
                        sizeBytes: size,
                        proof: .confirmedUninstalledInTrash(appName: appName, bundleID: rawName),
                        dev: st.st_dev,
                        ino: st.st_ino,
                        isDirectory: isDir,
                        isSelectable: true,
                        mtimeSec: st.st_mtimespec.tv_sec,
                        mtimeNsec: st.st_mtimespec.tv_nsec,
                        uid: st.st_uid
                    ))
                    continue
                }

                if isInstalledOrRunningAppOrHelper(rawName, runningBundleIDs: runningBundleIDs) { continue }
                guard isAppID else { continue }

                guard let size = isDir ? directorySize(at: stdURL) : Int64(st.st_size), size > 0 else {
                    skippedCount += 1
                    continue
                }

                holdSummary.unrecognizedOrWalCacheCount += 1
                seenPaths.insert(path)
                candidates.append(DeepCareCandidate(
                    id: path,
                    category: .unconfirmedCache,
                    name: rawName,
                    path: path,
                    rootPath: cachesURL.path,
                    bundleID: rawName,
                    sizeBytes: size,
                    proof: .manualReviewNeeded(reason: "앱 연결 미확인 캐시(직접 확인 필요)"),
                    dev: st.st_dev,
                    ino: st.st_ino,
                    isDirectory: isDir,
                    isSelectable: true,
                    mtimeSec: st.st_mtimespec.tv_sec,
                    mtimeNsec: st.st_mtimespec.tv_nsec,
                    uid: st.st_uid
                ))
            }
        }

        candidates.sort { $0.sizeBytes > $1.sizeBytes }
        holdSummary.protectedOrBlockedCount += skippedCount
        return DeepCareScanResult(candidates: candidates, skippedCount: skippedCount, holdSummary: holdSummary, errorMessage: nil)
    }

    nonisolated static func trashSelected(
        _ candidates: [DeepCareCandidate],
        isMasterGateOn: @Sendable () async -> Bool
    ) async -> DeepCareTrashSummary {
        var movedCount = 0
        var movedBytes: Int64 = 0
        var skippedCount = 0
        var skippedReasons: [String] = []
        let currentUID = getuid()
        let runningBundleIDs = runningAppBundleIDs()
        let allowedRoots: Set<String>
        let cachesRootPath: String?
        let preferencesRootPath: String?
        let supportRootPath: String?
        if let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
            allowedRoots = Set((allowedLibrarySubdirs + ["Caches"]).map {
                libraryURL.appendingPathComponent($0, isDirectory: true).standardizedFileURL.path
            })
            cachesRootPath = libraryURL.appendingPathComponent("Caches", isDirectory: true).standardizedFileURL.path
            preferencesRootPath = libraryURL.appendingPathComponent("Preferences", isDirectory: true).standardizedFileURL.path
            supportRootPath = libraryURL.appendingPathComponent("Application Support", isDirectory: true).standardizedFileURL.path
        } else {
            allowedRoots = []
            cachesRootPath = nil
            preferencesRootPath = nil
            supportRootPath = nil
        }

        for candidate in candidates {
            if Task.isCancelled {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 작업이 취소됨")
                continue
            }
            guard candidate.isSelectable else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 정보 표시 전용 항목")
                continue
            }
            guard await isMasterGateOn() else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 정리 권한이 꺼짐")
                continue
            }

            let targetURL = URL(fileURLWithPath: candidate.path).standardizedFileURL
            let parentPath = targetURL.deletingLastPathComponent().path
            let isVerifiedNestedCache: Bool
            if case .verifiedRegenerableCache = candidate.proof,
               let cachesRootPath,
               candidate.rootPath == cachesRootPath,
               parentPath.hasPrefix(cachesRootPath + "/") {
                isVerifiedNestedCache = true
            } else if case .verifiedRetiredBrowserGraphicsCache = candidate.proof,
                      let supportRootPath,
                      candidate.rootPath == supportRootPath,
                      parentPath.hasPrefix(supportRootPath + "/") {
                isVerifiedNestedCache = true
            } else {
                isVerifiedNestedCache = false
            }
            guard isVerifiedNestedCache || (allowedRoots.contains(parentPath) && parentPath == candidate.rootPath) else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 허용된 원본 폴더 밖의 경로")
                continue
            }
            guard !hasSymlinkAncestor(path: targetURL.path) else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 경로에 심볼릭 링크 포함")
                continue
            }
            if case .verifiedRegenerableCache(let appName, _) = candidate.proof {
                if isRunningAppOrHelper(candidate.bundleID ?? appName, runningBundleIDs: runningBundleIDs) {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 현재 실행 중인 앱과 연결됨")
                    continue
                }
                guard isVerifiedRegenerableCache(
                    at: targetURL,
                    candidate: candidate,
                    cachesRootPath: cachesRootPath,
                    currentUID: currentUID
                ) else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 재생성 가능한 캐시 구조가 변경됨")
                    continue
                }
            } else if case .verifiedRetiredBrowserGraphicsCache(let appName, _) = candidate.proof {
                let ownerID = candidate.bundleID ?? appName
                if isInstalledOrRunningAppOrHelper(ownerID, runningBundleIDs: runningBundleIDs) {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 현재 설치·실행 중인 앱과 연결됨")
                    continue
                }
                guard isVerifiedRetiredBrowserGraphicsCache(
                    at: targetURL,
                    candidate: candidate,
                    supportRootPath: supportRootPath,
                    currentUID: currentUID,
                    now: Date().timeIntervalSince1970
                ) else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): Chromium 그래픽 캐시 구조가 변경됨")
                    continue
                }
            } else if case .verifiedStaleEmptyTestPreference = candidate.proof {
                guard parentPath == preferencesRootPath else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): Preferences 폴더 밖의 경로")
                    continue
                }
            } else if case .verifiedTestPreference = candidate.proof {
                guard parentPath == preferencesRootPath else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): Preferences 폴더 밖의 경로")
                    continue
                }
                if let bundleID = candidate.bundleID,
                   isRunningAppOrHelper(bundleID, runningBundleIDs: runningBundleIDs) {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 현재 실행 중인 앱과 연결됨")
                    continue
                }
            } else {
                if let bundleID = candidate.bundleID {
                    if isProtectedRetainedDomain(bundleID, runningBundleIDs: runningBundleIDs) {
                        skippedCount += 1
                        skippedReasons.append("\(candidate.name): 보호 대상 설정으로 변경됨")
                        continue
                    }
                    if case .verifiedUnusedHelperContainer = candidate.proof {
                        // Bypass hierarchical match for positively verified retired helper; fresh revalidation runs below.
                    } else if isInstalledOrRunningAppOrHelper(bundleID, runningBundleIDs: runningBundleIDs) {
                        skippedCount += 1
                        skippedReasons.append("\(candidate.name): 현재 설치·실행 중인 앱과 연결됨")
                        continue
                    }
                }
                if candidate.isDirectory,
                   let supportRootPath,
                   parentPath == supportRootPath,
                   hasNativeMessagingHosts(at: targetURL) {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): NativeMessagingHosts 보호 폴더가 포함됨")
                    continue
                }
            }
            guard let st = lstatInfo(at: targetURL.path) else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 항목을 찾을 수 없음")
                continue
            }
            let expectedKind: mode_t = candidate.isDirectory ? mode_t(S_IFDIR) : mode_t(S_IFREG)
            guard (st.st_mode & mode_t(S_IFMT)) == expectedKind,
                  st.st_dev == candidate.dev,
                  st.st_ino == candidate.ino,
                  st.st_mtimespec.tv_sec == candidate.mtimeSec,
                  st.st_mtimespec.tv_nsec == candidate.mtimeNsec,
                  st.st_uid == currentUID else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 스캔 이후 항목이 변경됨")
                continue
            }

            let verifiedSize: Int64
            if candidate.isDirectory {
                guard let recomputed = directorySize(at: targetURL) else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 폴더 크기를 다시 확인할 수 없음")
                    continue
                }
                verifiedSize = recomputed
            } else {
                verifiedSize = Int64(st.st_size)
            }

            guard verifiedSize == candidate.sizeBytes else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 스캔 이후 크기가 변경됨")
                continue
            }

            guard await isMasterGateOn() else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 정리 권한이 꺼짐")
                continue
            }

            guard !Task.isCancelled else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 작업이 취소됨")
                continue
            }
            guard isVerifiedNestedCache || (allowedRoots.contains(parentPath) && parentPath == candidate.rootPath),
                  !hasSymlinkAncestor(path: targetURL.path) else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 경로에 심볼릭 링크 포함")
                continue
            }
            guard let recheckedStat = lstatInfo(at: targetURL.path),
                  (recheckedStat.st_mode & mode_t(S_IFMT)) == expectedKind,
                  recheckedStat.st_dev == candidate.dev,
                  recheckedStat.st_ino == candidate.ino,
                  recheckedStat.st_mtimespec.tv_sec == candidate.mtimeSec,
                  recheckedStat.st_mtimespec.tv_nsec == candidate.mtimeNsec,
                  recheckedStat.st_uid == currentUID else {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): 스캔 이후 항목이 변경됨")
                continue
            }
            if case .confirmedUninstalledInTrash(let appName, let bundleID) = candidate.proof {
                let currentRunning = runningAppBundleIDs()
                guard trashedAppBundleIDs()[bundleID] == appName,
                      !RetiredAppLocator.isInstalledOrRunningAppOrHelper(bundleID, runningBundleIDs: currentRunning),
                      !RetiredAppLocator.isInstalledOnMissingVolume(bundleID) else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 휴지통의 삭제 확인 앱 상태가 변경됨")
                    continue
                }
            } else if case .verifiedRetiredPlainPreference(_, let bundleID) = candidate.proof {
                let currentRunning = runningAppBundleIDs()
                let currentTrashed = trashedAppBundleIDs()
                guard parentPath == preferencesRootPath,
                      recheckedStat.st_nlink == 1,
                      !RetiredAppLocator.isInstalledOrRunningAppOrHelper(bundleID, runningBundleIDs: currentRunning),
                      !RetiredAppLocator.isInstalledOnMissingVolume(bundleID),
                      RetiredAppLocator.confirmedDeletedApp(
                        bundleID: bundleID,
                        trashedApps: currentTrashed,
                        runningBundleIDs: currentRunning
                      ) != nil,
                      PlainPreferencePolicy.isPlainSafePreference(at: targetURL, stat: recheckedStat, currentUID: currentUID) else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 삭제된 앱 일반 설정 조건이 변경됨")
                    continue
                }
            } else if case .personalContentPrompt(_, let bundleID, _) = candidate.proof {
                let currentRunning = runningAppBundleIDs()
                guard !RetiredAppLocator.isInstalledOrRunningAppOrHelper(bundleID, runningBundleIDs: currentRunning),
                      !RetiredAppLocator.isInstalledOnMissingVolume(bundleID) else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 현재 설치·실행 중인 앱과 연결됨")
                    continue
                }
            } else if case .verifiedRegenerableCache(let appName, _) = candidate.proof {
                guard !isRunningAppOrHelper(candidate.bundleID ?? appName, runningBundleIDs: runningAppBundleIDs()),
                      isVerifiedRegenerableCache(
                        at: targetURL,
                        candidate: candidate,
                        cachesRootPath: cachesRootPath,
                        currentUID: currentUID
                      ) else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 재생성 가능한 캐시 상태가 변경됨")
                    continue
                }
            } else if case .verifiedRetiredBrowserGraphicsCache(let appName, _) = candidate.proof {
                let ownerID = candidate.bundleID ?? appName
                guard !isInstalledOrRunningAppOrHelper(ownerID, runningBundleIDs: runningAppBundleIDs()),
                      isVerifiedRetiredBrowserGraphicsCache(
                        at: targetURL,
                        candidate: candidate,
                        supportRootPath: supportRootPath,
                        currentUID: currentUID,
                        now: Date().timeIntervalSince1970
                      ) else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): Chromium 그래픽 캐시 상태가 변경됨")
                    continue
                }
            } else if case .verifiedStaleEmptyTestPreference(let family) = candidate.proof {
                guard parentPath == preferencesRootPath,
                      recheckedStat.st_nlink == 1,
                      isVerifiedStaleEmptyTestPreference(
                        at: targetURL,
                        rawName: targetURL.lastPathComponent,
                        stat: recheckedStat,
                        currentUID: currentUID,
                        now: Date().timeIntervalSince1970
                      ) == family else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 빈 테스트 설정 상태가 변경됨")
                    continue
                }
            } else if case .verifiedTestPreference(let detail) = candidate.proof {
                guard parentPath == preferencesRootPath,
                      recheckedStat.st_nlink == 1,
                      verifiedExactTestPreferenceDetail(
                        at: targetURL,
                        rawName: targetURL.lastPathComponent,
                        stat: recheckedStat,
                        currentUID: currentUID,
                        runningBundleIDs: runningAppBundleIDs()
                      ) == detail else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 테스트 설정 상태가 변경됨")
                    continue
                }
            } else if case .verifiedUnusedHelperContainer(let helperBundleID, let parentAppName, let parentBundleID) = candidate.proof {
                let expected = VerifiedHelperContainer(
                    helperBundleID: helperBundleID,
                    parentAppName: parentAppName,
                    parentBundleID: parentBundleID
                )
                guard HelperContainerCare.revalidateBeforeTrash(
                    at: targetURL,
                    expected: expected,
                    currentUID: currentUID,
                    runningBundleIDs: runningAppBundleIDs(),
                    trashedApps: trashedAppBundleIDs(),
                    hasSymlinkAncestor: hasSymlinkAncestor(path:),
                    lstatInfo: lstatInfo(at:)
                ), await isMasterGateOn(), !Task.isCancelled,
                      let finalStat = lstatInfo(at: targetURL.path),
                      finalStat.st_dev == candidate.dev, finalStat.st_ino == candidate.ino,
                      finalStat.st_mtimespec.tv_sec == candidate.mtimeSec,
                      finalStat.st_mtimespec.tv_nsec == candidate.mtimeNsec else {
                    skippedCount += 1
                    skippedReasons.append("\(candidate.name): 미사용 헬퍼·위젯 컨테이너 상태가 변경됨")
                    continue
                }
            } else if candidate.isDirectory,
                      let supportRootPath,
                      parentPath == supportRootPath,
                      hasNativeMessagingHosts(at: targetURL) {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): NativeMessagingHosts 보호 폴더가 포함됨")
                continue
            }

            do {
                try FileManager.default.trashItem(at: targetURL, resultingItemURL: nil)
                movedCount += 1
                movedBytes += verifiedSize
            } catch {
                skippedCount += 1
                skippedReasons.append("\(candidate.name): \(error.localizedDescription)")
            }
        }

        return DeepCareTrashSummary(
            movedCount: movedCount,
            movedBytes: movedBytes,
            skippedCount: skippedCount,
            skippedReasons: skippedReasons
        )
    }

    nonisolated private static func trashedAppBundleIDs() -> [String: String] {
        RetiredAppLocator.trashedApps(
            hasSymlinkAncestor: hasSymlinkAncestor(path:),
            lstatInfo: lstatInfo(at:)
        )
    }

    nonisolated private static func runningAppBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    nonisolated private static func isInstalledOrRunningAppOrHelper(_ bundleID: String, runningBundleIDs: Set<String>) -> Bool {
        RetiredAppLocator.isInstalledOrRunningAppOrHelper(bundleID, runningBundleIDs: runningBundleIDs)
    }

    nonisolated private static func fallbackDisplayName(for bundleID: String) -> String {
        if bundleID == "com.openai.atlas" || bundleID.hasPrefix("com.openai.atlas.") {
            return "Atlas"
        }
        let last = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        let raw = (last.isEmpty ? bundleID : last)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = raw.isEmpty ? "앱" : raw
        if base.count <= 48 { return base }
        return String(base.prefix(47)) + "…"
    }

    nonisolated private static func isRunningAppOrHelper(_ bundleID: String, runningBundleIDs: Set<String>) -> Bool {
        if runningBundleIDs.contains(bundleID) { return true }
        let childPrefix = bundleID + "."
        if runningBundleIDs.contains(where: { $0.hasPrefix(childPrefix) }) { return true }
        let parts = bundleID.split(separator: ".")
        if parts.count >= 2 {
            for end in 2...parts.count {
                let prefixID = parts.prefix(end).joined(separator: ".")
                if runningBundleIDs.contains(prefixID) { return true }
            }
        }
        return false
    }

    private static let supportedChromiumShapes: [(relativePath: String, detail: String)] = [
        ("Cache/Cache_Data", "Chromium 디스크 캐시"),
        ("Default/Cache/Cache_Data", "Chromium 디스크 캐시"),
        ("Cache", "디스크 캐시"),
        ("Default/Cache", "디스크 캐시"),
        ("GPUCache", "GPU 셰이더 캐시"),
        ("Default/GPUCache", "GPU 셰이더 캐시")
    ]

    nonisolated private static func verifiedRegenerableCacheSubdirs(
        in appCacheURL: URL,
        currentUID: uid_t
    ) -> [(relativePath: String, url: URL, detail: String, stat: stat, size: Int64)] {
        var results: [(relativePath: String, url: URL, detail: String, stat: stat, size: Int64)] = []
        var matchedPaths: [String] = []
        for shape in supportedChromiumShapes {
            if Task.isCancelled { break }
            let subURL = appCacheURL.appendingPathComponent(shape.relativePath, isDirectory: true).standardizedFileURL
            let subPath = subURL.path
            // Prevent overlapping parent/child moves (e.g. Cache/Cache_Data vs Cache).
            if matchedPaths.contains(where: { $0.hasPrefix(subPath + "/") || subPath.hasPrefix($0 + "/") }) {
                continue
            }
            guard !hasSymlinkAncestor(path: subPath),
                  let st = lstatInfo(at: subPath),
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                  st.st_uid == currentUID,
                  hasChromiumCacheSignature(at: subURL, currentUID: currentUID),
                  let size = directorySize(at: subURL),
                  size > 0 else {
                continue
            }
            matchedPaths.append(subPath)
            results.append((shape.relativePath, subURL, shape.detail, st, size))
        }
        return results
    }

    nonisolated private static func isVerifiedRegenerableCache(
        at targetURL: URL,
        candidate: DeepCareCandidate,
        cachesRootPath: String?,
        currentUID: uid_t
    ) -> Bool {
        guard let cachesRootPath,
              candidate.rootPath == cachesRootPath,
              let ownerID = candidate.bundleID,
              isBundleIdentifierCandidate(ownerID),
              targetURL.path.hasPrefix(cachesRootPath + "/") else { return false }
        let parentPath = targetURL.deletingLastPathComponent().path
        let relativeFromCaches = String(targetURL.path.dropFirst(cachesRootPath.count + 1))
        if parentPath == cachesRootPath {
            return relativeFromCaches == ownerID && hasVerifiedNSURLCacheStore(at: targetURL, currentUID: currentUID)
        }
        let isSupportedRelative = supportedChromiumShapes.contains { shape in
            relativeFromCaches == "\(ownerID)/\(shape.relativePath)"
        }
        return isSupportedRelative && hasChromiumCacheSignature(at: targetURL, currentUID: currentUID)
    }

    private static let retiredBrowserHostGraphicsLeaves: Set<String> = [
        "GrShaderCache",
        "ShaderCache",
        "GraphiteDawnCache"
    ]

    private static let retiredBrowserProfileGraphicsLeaves: Set<String> = [
        "GPUCache",
        "DawnWebGPUCache",
        "DawnGraphiteCache"
    ]

    private static let retiredBrowserGraphicsMinAge: TimeInterval = 30 * 24 * 3600

    nonisolated private static func isRetiredBrowserProfileDirName(_ name: String) -> Bool {
        guard !name.contains("/") else { return false }
        if name == "Default" { return true }
        if name.hasPrefix("Profile ") {
            let suffix = name.dropFirst("Profile ".count)
            return !suffix.isEmpty && suffix.allSatisfy { $0 >= "0" && $0 <= "9" }
        }
        if name.hasPrefix("user-") {
            return name.count > "user-".count
        }
        return false
    }

    nonisolated private static func verifiedRetiredBrowserGraphicsLeaves(
        in appSupportURL: URL,
        currentUID: uid_t,
        now: TimeInterval
    ) -> [(leafName: String, url: URL, stat: stat, size: Int64)] {
        let hostURL = appSupportURL
            .appendingPathComponent("browser-data", isDirectory: true)
            .appendingPathComponent("host", isDirectory: true)
            .standardizedFileURL
        guard !hasSymlinkAncestor(path: hostURL.path),
              let hostStat = lstatInfo(at: hostURL.path),
              (hostStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              hostStat.st_uid == currentUID else {
            return []
        }

        var candidateLeafURLs: [URL] = retiredBrowserHostGraphicsLeaves.sorted().map {
            hostURL.appendingPathComponent($0, isDirectory: true).standardizedFileURL
        }

        if let hostEntries = try? FileManager.default.contentsOfDirectory(
            at: hostURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for entry in hostEntries {
                if Task.isCancelled { break }
                let profileName = entry.lastPathComponent
                guard isRetiredBrowserProfileDirName(profileName) else { continue }
                let profileURL = entry.standardizedFileURL
                guard !hasSymlinkAncestor(path: profileURL.path),
                      let pStat = lstatInfo(at: profileURL.path),
                      (pStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                      pStat.st_uid == currentUID else {
                    continue
                }
                for leafName in retiredBrowserProfileGraphicsLeaves.sorted() {
                    candidateLeafURLs.append(profileURL.appendingPathComponent(leafName, isDirectory: true).standardizedFileURL)
                }
            }
        }

        var results: [(leafName: String, url: URL, stat: stat, size: Int64)] = []
        for leafURL in candidateLeafURLs {
            if Task.isCancelled { break }
            guard let verified = verifyRetiredBrowserGraphicsLeaf(
                at: leafURL,
                currentUID: currentUID,
                now: now
            ) else {
                continue
            }
            results.append((leafURL.lastPathComponent, leafURL, verified.stat, verified.size))
        }
        return results
    }

    nonisolated private static func isVerifiedRetiredBrowserGraphicsCache(
        at targetURL: URL,
        candidate: DeepCareCandidate,
        supportRootPath: String?,
        currentUID: uid_t,
        now: TimeInterval
    ) -> Bool {
        guard let supportRootPath,
              candidate.rootPath == supportRootPath,
              let ownerID = candidate.bundleID,
              isBundleIdentifierCandidate(ownerID),
              !isProtectedSharedOrSystemName(ownerID),
              targetURL.path.hasPrefix(supportRootPath + "/") else {
            return false
        }
        let relative = String(targetURL.path.dropFirst(supportRootPath.count + 1))
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let isAllowedShape: Bool
        if parts.count == 4,
           parts[0] == ownerID,
           parts[1] == "browser-data",
           parts[2] == "host",
           retiredBrowserHostGraphicsLeaves.contains(parts[3]) {
            isAllowedShape = true
        } else if parts.count == 5,
                  parts[0] == ownerID,
                  parts[1] == "browser-data",
                  parts[2] == "host",
                  isRetiredBrowserProfileDirName(parts[3]),
                  retiredBrowserProfileGraphicsLeaves.contains(parts[4]) {
            isAllowedShape = true
        } else {
            isAllowedShape = false
        }
        guard isAllowedShape else { return false }
        return verifyRetiredBrowserGraphicsLeaf(at: targetURL, currentUID: currentUID, now: now) != nil
    }

    nonisolated private static func verifyRetiredBrowserGraphicsLeaf(
        at leafURL: URL,
        currentUID: uid_t,
        now: TimeInterval
    ) -> (stat: stat, size: Int64)? {
        let leafPath = leafURL.path
        guard !hasSymlinkAncestor(path: leafPath),
              let leafStat = lstatInfo(at: leafPath),
              (leafStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              leafStat.st_uid == currentUID,
              now - TimeInterval(leafStat.st_mtimespec.tv_sec) >= retiredBrowserGraphicsMinAge,
              hasChromiumCacheSignature(at: leafURL, currentUID: currentUID),
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: leafURL,
                  includingPropertiesForKeys: nil,
                  options: []
              ),
              !entries.isEmpty else {
            return nil
        }

        var totalBytes: Int64 = 0
        var lsofPaths: [String] = [leafPath]
        for entry in entries {
            let entryPath = entry.path
            guard let st = lstatInfo(at: entryPath),
                  st.st_uid == currentUID,
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  st.st_nlink == 1,
                  now - TimeInterval(st.st_mtimespec.tv_sec) >= retiredBrowserGraphicsMinAge else {
                return nil
            }
            totalBytes += Int64(st.st_size)
            lsofPaths.append(entryPath)
        }
        guard totalBytes > 0, arePathsClosedByLsof(lsofPaths) else {
            return nil
        }
        return (leafStat, totalBytes)
    }

    nonisolated private static func hasVerifiedNSURLCacheStore(at url: URL, currentUID: uid_t) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return false
        }

        var cacheDB: (url: URL, stat: stat)?
        var cacheWAL: (url: URL, stat: stat)?
        var cacheSHM: (url: URL, stat: stat)?
        for entry in entries {
            let name = entry.lastPathComponent
            guard let st = lstatInfo(at: entry.path), st.st_uid == currentUID else { return false }
            let kind = st.st_mode & mode_t(S_IFMT)
            switch name {
            case "Cache.db":
                guard kind == mode_t(S_IFREG) else { return false }
                cacheDB = (entry, st)
            case "Cache.db-shm":
                guard kind == mode_t(S_IFREG) else { return false }
                cacheSHM = (entry, st)
            case "Cache.db-wal":
                guard kind == mode_t(S_IFREG) else { return false }
                cacheWAL = (entry, st)
            case "fsCachedData":
                guard kind == mode_t(S_IFDIR),
                      hasVerifiedFSCachedData(at: entry, currentUID: currentUID) else {
                    return false
                }
            default:
                return false
            }
        }

        guard let db = cacheDB else { return false }
        guard let wal = cacheWAL, wal.stat.st_size > 0 else {
            return hasVerifiedNSURLCacheSchema(at: db.url, immutable: true)
        }

        return hasVerifiedInactiveWalNSURLCache(db: db, wal: wal, shm: cacheSHM, currentUID: currentUID)
    }

    nonisolated private static func hasVerifiedInactiveWalNSURLCache(
        db: (url: URL, stat: stat),
        wal: (url: URL, stat: stat),
        shm: (url: URL, stat: stat)?,
        currentUID: uid_t
    ) -> Bool {
        let now = Date().timeIntervalSince1970
        let minAge: TimeInterval = 14 * 24 * 3600
        let maxTotalBytes: Int64 = 8 * 1024 * 1024
        let sourceFiles = [db, wal] + (shm.map { [$0] } ?? [])

        var totalBytes: Int64 = 0
        for file in sourceFiles {
            guard file.stat.st_uid == currentUID,
                  (file.stat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  file.stat.st_nlink == 1,
                  now - TimeInterval(file.stat.st_mtimespec.tv_sec) >= minAge else {
                return false
            }
            totalBytes += Int64(file.stat.st_size)
        }
        guard totalBytes <= maxTotalBytes,
              hasValidSQLiteWALHeader(at: wal.url),
              arePathsClosedByLsof(sourceFiles.map(\.url.path)) else {
            return false
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("hantool-wal-check-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
        defer { try? fm.removeItem(at: tempDir) }

        let tempDB = tempDir.appendingPathComponent("Cache.db", isDirectory: false)
        let tempWAL = tempDir.appendingPathComponent("Cache.db-wal", isDirectory: false)
        do {
            try fm.copyItem(at: db.url, to: tempDB)
            try fm.copyItem(at: wal.url, to: tempWAL)
        } catch {
            return false
        }

        guard hasVerifiedNSURLCacheSchema(at: tempDB, immutable: false) else {
            return false
        }

        for file in sourceFiles {
            guard let after = lstatInfo(at: file.url.path),
                  after.st_uid == currentUID,
                  (after.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  after.st_nlink == 1,
                  after.st_dev == file.stat.st_dev,
                  after.st_ino == file.stat.st_ino,
                  after.st_mtimespec.tv_sec == file.stat.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == file.stat.st_mtimespec.tv_nsec,
                  after.st_size == file.stat.st_size else {
                return false
            }
        }
        return true
    }

    nonisolated private static func hasValidSQLiteWALHeader(at walURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: walURL) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 32), header.count == 32 else { return false }
        let magic = readBigEndianUInt32(header, offset: 0)
        let formatVersion = readBigEndianUInt32(header, offset: 4)
        let pageSize = readBigEndianUInt32(header, offset: 8)
        let validMagic = (magic == 0x377F_0682 || magic == 0x377F_0683)
        let validPageSize = pageSize >= 512 && pageSize <= 65536 && (pageSize & (pageSize - 1)) == 0
        return validMagic && formatVersion == 3_007_000 && validPageSize
    }

    nonisolated private static func readBigEndianUInt32(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    nonisolated private static func arePathsClosedByLsof(_ paths: [String]) -> Bool {
        guard !paths.isEmpty else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-n", "-P", "--"] + paths
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            return false
        }
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 1 && stdoutData.isEmpty && stderrData.isEmpty
    }

    nonisolated private static func hasVerifiedFSCachedData(at url: URL, currentUID: uid_t) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return false
        }
        for entry in entries {
            guard let st = lstatInfo(at: entry.path),
                  st.st_uid == currentUID,
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  UUID(uuidString: entry.lastPathComponent) != nil else {
                return false
            }
        }
        return true
    }

    nonisolated private static func hasVerifiedNSURLCacheSchema(at dbURL: URL, immutable: Bool) -> Bool {
        var db: OpaquePointer?
        let rc: Int32
        if immutable {
            var allowedChars = CharacterSet.urlPathAllowed
            allowedChars.remove(charactersIn: "?#")
            guard let encodedPath = dbURL.path.addingPercentEncoding(withAllowedCharacters: allowedChars) else {
                return false
            }
            let uri = "file:\(encodedPath)?immutable=1"
            rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        } else {
            rc = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil)
        }
        defer {
            if let db { sqlite3_close_v2(db) }
        }
        guard rc == SQLITE_OK, let db else { return false }

        var stmt: OpaquePointer?
        let sql = "SELECT name FROM sqlite_master WHERE type='table'"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }

        var tables = Set<String>()
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                guard let cStr = sqlite3_column_text(stmt, 0) else { return false }
                tables.insert(String(cString: cStr))
            } else if step == SQLITE_DONE {
                break
            } else {
                return false
            }
        }

        let required: Set<String> = [
            "cfurl_cache_response",
            "cfurl_cache_blob_data",
            "cfurl_cache_receiver_data"
        ]
        let allowed: Set<String> = required.union(["sqlite_sequence"])
        return tables.isSuperset(of: required) && tables.isSubset(of: allowed)
    }

    nonisolated private static func hasChromiumCacheSignature(at url: URL, currentUID: uid_t) -> Bool {
        let indexURL = url.appendingPathComponent("index", isDirectory: false)
        guard let indexStat = lstatInfo(at: indexURL.path),
              indexStat.st_uid == currentUID,
              (indexStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              hasChromiumBlockfileMagic(at: indexURL) else {
            return false
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return false
        }
        var hasDataFile = false
        for entry in entries {
            guard let st = lstatInfo(at: entry.path),
                  st.st_uid == currentUID,
                  (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
                return false
            }
            let name = entry.lastPathComponent
            if name == "index" {
                continue
            } else if name.hasPrefix("data_"), name.count == 6,
                      let digit = name.last, digit >= "0" && digit <= "3" {
                hasDataFile = true
            } else if isChromiumExternalEntryName(name) {
                continue
            } else {
                return false
            }
        }
        return hasDataFile
    }

    nonisolated private static func hasChromiumBlockfileMagic(at indexURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: indexURL) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
        return data[0] == 0xC3 && data[1] == 0xCA && data[2] == 0x03 && data[3] == 0xC1
    }

    nonisolated private static func isChromiumExternalEntryName(_ name: String) -> Bool {
        guard name.hasPrefix("f_"), name.count == 8 else { return false }
        return name.dropFirst(2).allSatisfy { ch in
            (ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f") || (ch >= "A" && ch <= "F")
        }
    }

    nonisolated private static func isVerifiedStaleEmptyTestPreference(
        at url: URL,
        rawName: String,
        stat st: stat,
        currentUID: uid_t,
        now: TimeInterval
    ) -> String? {
        guard rawName.hasSuffix(".plist") else { return nil }
        let domain = String(rawName.dropLast(6))
        if let mainID = Bundle.main.bundleIdentifier, domain == mainID {
            return nil
        }
        guard let family = disposableTestPreferenceFamilies.first(where: { domain.hasPrefix("\($0).") }) else {
            return nil
        }
        let uuidPart = String(domain.dropFirst(family.count + 1))
        guard uuidPart.count == 36, UUID(uuidString: uuidPart) != nil else { return nil }
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              st.st_uid == currentUID,
              st.st_nlink == 1,
              st.st_size > 0,
              st.st_size <= 4096 else {
            return nil
        }
        guard now - TimeInterval(st.st_mtimespec.tv_sec) >= 24 * 3600 else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4097),
              !data.isEmpty,
              data.count <= 4096 else {
            return nil
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any],
              dict.isEmpty else {
            return nil
        }
        return family
    }

    nonisolated private static func isProtectedRetainedDomain(_ domain: String, runningBundleIDs: Set<String>) -> Bool {
        if retainedExactDomains.contains(domain) { return true }
        for mapping in ownerTiedPreferenceDomains where mapping.prefDomain.caseInsensitiveCompare(domain) == .orderedSame {
            if mapping.ownerBundleIDs.contains(where: { isInstalledOrRunningAppOrHelper($0, runningBundleIDs: runningBundleIDs) }) {
                return true
            }
        }
        return false
    }

    nonisolated private static func isBrowserDataDomain(_ bundleID: String) -> Bool {
        bundleID == "com.openai.atlas" || bundleID.hasPrefix("com.openai.atlas.")
    }

    nonisolated private static func hasNativeMessagingHosts(at appSupportURL: URL) -> Bool {
        let fm = FileManager.default
        let direct = appSupportURL.appendingPathComponent("NativeMessagingHosts", isDirectory: true).path
        if fm.fileExists(atPath: direct) { return true }
        let nested = appSupportURL
            .appendingPathComponent("browser-data", isDirectory: true)
            .appendingPathComponent("host", isDirectory: true)
            .appendingPathComponent("NativeMessagingHosts", isDirectory: true)
            .path
        return fm.fileExists(atPath: nested)
    }

    nonisolated private static func isRecentEmptyRecognizedUUIDFixture(
        at url: URL,
        rawName: String,
        stat st: stat,
        currentUID: uid_t
    ) -> Bool {
        guard rawName.hasSuffix(".plist") else { return false }
        let domain = String(rawName.dropLast(6))
        guard let family = disposableTestPreferenceFamilies.first(where: { domain.hasPrefix("\($0).") }) else {
            return false
        }
        let uuidPart = String(domain.dropFirst(family.count + 1))
        guard uuidPart.count == 36, UUID(uuidString: uuidPart) != nil else { return false }
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              st.st_uid == currentUID,
              st.st_nlink == 1,
              st.st_size > 0,
              st.st_size <= 4096,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count <= 4096,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any],
              dict.isEmpty else {
            return false
        }
        return true
    }

    nonisolated private static func verifiedExactTestPreferenceDetail(
        at url: URL,
        rawName: String,
        stat st: stat,
        currentUID: uid_t,
        runningBundleIDs: Set<String>
    ) -> String? {
        let expectedKey: String
        let detail: String
        switch rawName {
        case "test.hantool.coverage.harness.plist":
            expectedKey = "HTTThemeSelection"
            detail = "coverage harness"
        case "local.hantoolqa.autocare1628.plist":
            expectedKey = "NSWindow Frame SwiftUI.WindowGroup<AutoCareFixture.DeepCareReviewSheet>-1-AppWindow-1"
            detail = "autocare1628 fixture"
        default:
            return nil
        }

        let domain = String(rawName.dropLast(6))
        guard !isRunningAppOrHelper(domain, runningBundleIDs: runningBundleIDs) else { return nil }
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              st.st_uid == currentUID,
              st.st_nlink == 1,
              st.st_size > 0,
              st.st_size < 1024 else {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1024),
              !data.isEmpty,
              data.count < 1024,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any],
              dict.count == 1,
              dict[expectedKey] is String else {
            return nil
        }
        return detail
    }

    nonisolated private static func isProtectedSharedOrSystemName(_ value: String) -> Bool {
        let lower = value.lowercased()
        if sharedOrSystemPrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        if protectedSharedCacheNames.contains(lower) { return true }
        if lower.contains("cloudkit") || lower.contains("familycircled") { return true }
        return false
    }

    nonisolated private static func isBundleIdentifierCandidate(_ value: String) -> Bool {
        let lower = value.lowercased()
        if isProtectedSharedOrSystemName(lower) { return false }
        let parts = lower.split(separator: ".")
        return parts.count >= 3 && parts.allSatisfy { !$0.isEmpty }
    }

    nonisolated private static func directorySize(at url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey, .fileSizeKey]
        var hadError = false
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, _ in
                hadError = true
                return false
            }
        ) else { return nil }
        var total: Int64 = 0
        for case let itemURL as URL in enumerator {
            if Task.isCancelled || hadError { return nil }
            let values: URLResourceValues
            do {
                values = try itemURL.resourceValues(forKeys: keys)
            } catch {
                return nil
            }
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if values.isUbiquitousItem == true {
                return nil
            }
            if values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return hadError || Task.isCancelled ? nil : total
    }

    nonisolated private static func lstatInfo(at path: String) -> stat? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st
    }

    nonisolated private static func hasSymlinkAncestor(path: String) -> Bool {
        var current = ""
        for component in (path as NSString).pathComponents {
            if component == "/" {
                current = "/"
                continue
            }
            current = current == "/" ? "/\(component)" : "\(current)/\(component)"
            if let st = lstatInfo(at: current), (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) {
                return true
            }
        }
        return false
    }
}

private struct AmbiguousGroup: Identifiable {
    let id: String
    let title: String
    let plainReason: String
    let items: [DeepCareCandidate]
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.sizeBytes } }
}

struct DeepCareReviewSheet: View {
    @ObservedObject var model: MonitorViewModel
    @ObservedObject var controller: OneClickCareController
    @Environment(\.dismiss) private var dismiss

    @State private var isScanning = true
    @State private var isTrashing = false
    @State private var hasExecutedAutoTrash = false
    @State private var scanResult: DeepCareScanResult?
    @State private var selectedGroupIDs: Set<String> = []
    @State private var expandedGroupIDs: Set<String> = []
    @State private var isAppListExpanded = false
    @State private var showMoleConfirm = false
    @State private var autoTrashSummary: DeepCareTrashSummary?
    @State private var manualTrashSummary: DeepCareTrashSummary?
    @State private var scanTask: Task<Void, Never>?
    @State private var trashTask: Task<Void, Never>?

    private var ambiguousGroups: [AmbiguousGroup] {
        let ambiguous = (scanResult?.candidates ?? []).filter { $0.isSelectable && !$0.proof.isConfirmedSafe }
        var perApp: [String: (appName: String, categories: [String], items: [DeepCareCandidate])] = [:]

        for item in ambiguous {
            guard case .personalContentPrompt(let appName, let bundleID, let evidence) = item.proof else {
                continue
            }
            let key = "app:\(bundleID)"
            var entry = perApp[key] ?? (appName: appName, categories: [], items: [])
            for category in evidence.categories where !entry.categories.contains(category) {
                entry.categories.append(category)
            }
            entry.items.append(item)
            perApp[key] = entry
        }

        return perApp.map { key, value in
            let combinedEvidence = PersonalContentEvidence(categories: value.categories)
            return AmbiguousGroup(
                id: key,
                title: combinedEvidence.promptQuestion(appName: value.appName),
                plainReason: "개인 자료(\(combinedEvidence.summaryText)) · 기본값: 보관 (선택 시 선택한 앱 폴더·파일 전체가 휴지통으로 이동)",
                items: value.items.sorted { $0.sizeBytes > $1.sizeBytes }
            )
        }
        .sorted { $0.totalBytes > $1.totalBytes }
    }

    private var selectedAmbiguousItems: [DeepCareCandidate] {
        ambiguousGroups
            .filter { selectedGroupIDs.contains($0.id) }
            .flatMap(\.items)
    }

    private var selectedBytes: Int64 {
        selectedAmbiguousItems.reduce(0) { $0 + $1.sizeBytes }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("깊은 청소")
                        .font(.headline)
                    Text("확인된 안전 항목은 휴지통으로 자동 이동하며, 이후 실행되는 Mole 캐시 정리·최적화는 별도 도구로 자체 대상을 영구 삭제하고 시스템을 최적화할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("다시 확인") {
                    startScan(allowAutoTrash: false)
                }
                .controlSize(.small)
                .disabled(isScanning || isTrashing)
            }

            Divider()

            if isScanning {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("안전한 항목을 분류하고 자동 정리하는 중...")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if let auto = autoTrashSummary {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: auto.movedCount > 0 ? "checkmark.circle.fill" : "info.circle")
                                .foregroundStyle(HTTStyle(auto.movedCount > 0 ? .success : .muted))
                            Text(auto.movedCount > 0
                                 ? "자동 정리 \(auto.movedCount)개 · \(DiagnosticEngine.formatBytes(UInt64(max(0, auto.movedBytes))))"
                                 : "자동 정리할 안전한 항목 없음")
                                .font(.callout.bold())
                            Spacer()
                            if let skipped = scanResult?.skippedCount, skipped > 0 {
                                Label("부분 스캔(건너뜀 \(skipped)개)", systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(HTTStyle(.warn))
                            } else if auto.skippedCount > 0 {
                                Text("건너뜀 \(auto.skippedCount)개")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if (auto.movedCount == 0 || !ambiguousGroups.isEmpty),
                           let hold = scanResult?.holdSummary,
                           hold.hasAny {
                            let parts = holdReasonParts(hold)
                            if !parts.isEmpty {
                                Text("보류·제외 사유: \(parts.joined(separator: " · "))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }

                if let err = scanResult?.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(HTTStyle(.warn))
                }

                if ambiguousGroups.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("완료")
                            .font(.callout.bold())
                        Text("추가로 확인할 항목이 없습니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("직접 확인이 필요한 항목 (\(ambiguousGroups.reduce(0) { $0 + $1.items.count })개)")
                            .font(.callout.bold())

                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(ambiguousGroups) { group in
                                    ambiguousGroupRow(group)
                                }
                            }
                        }
                        .frame(maxHeight: 240)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }

            if let summary = manualTrashSummary {
                VStack(alignment: .leading, spacing: 4) {
                    Text("선택 항목 휴지통 이동: \(summary.movedCount)개(\(DiagnosticEngine.formatBytes(UInt64(max(0, summary.movedBytes))))), \(summary.skippedCount)개 건너뜀")
                        .font(.caption.bold())
                        .foregroundStyle(summary.movedCount > 0 ? HTTStyle(.success) : HTTStyle(.warn))
                    if !summary.skippedReasons.isEmpty {
                        Text(summary.skippedReasons.prefix(3).joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }

            Divider()

            HStack(spacing: 8) {
                if !selectedAmbiguousItems.isEmpty {
                    Text("선택: \(selectedGroupIDs.count)개(\(DiagnosticEngine.formatBytes(UInt64(max(0, selectedBytes)))))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Mole 캐시 정리·최적화...") {
                    showMoleConfirm = true
                }
                .buttonStyle(.bordered)
                .disabled(isScanning || isTrashing || !model.canExecuteCleanup || !model.canRunMonitoring)

                Spacer()

                if !selectedAmbiguousItems.isEmpty {
                    Button(isTrashing ? "이동 중..." : "선택한 앱 자료만 휴지통으로") {
                        runManualTrash(launchMoleAfter: false)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isScanning || isTrashing || !model.canExecuteCleanup || !model.canRunMonitoring)
                }

                Button(ambiguousGroups.isEmpty ? "완료" : "그대로 두고 완료") {
                    if !ambiguousGroups.isEmpty {
                        model.automaticDeepCare.acknowledgePendingReview()
                    }
                    scanTask?.cancel()
                    trashTask?.cancel()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isTrashing)
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 420)
        .interactiveDismissDisabled(isTrashing)
        .confirmationDialog(
            "Mole 캐시 정리·최적화를 실행할까요?",
            isPresented: $showMoleConfirm,
            titleVisibility: .visible
        ) {
            Button("Mole 실행", role: .destructive) {
                startDeepClean()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("Mole 캐시 정리·최적화는 별도 도구로 자체 대상을 영구 삭제하고 시스템을 최적화합니다. 위 앱 자료 보관 여부와 무관하게 독립적으로 실행됩니다.")
        }
        .onAppear {
            startScan(allowAutoTrash: true)
        }
        .onDisappear {
            scanTask?.cancel()
            trashTask?.cancel()
        }
    }

    @ViewBuilder
    private func ambiguousGroupRow(_ group: AmbiguousGroup) -> some View {
        let isSelected = selectedGroupIDs.contains(group.id)
        let isExpanded = expandedGroupIDs.contains(group.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { isSelected },
                    set: { checked in
                        if checked {
                            selectedGroupIDs.insert(group.id)
                        } else {
                            selectedGroupIDs.remove(group.id)
                        }
                    }
                ))
                .labelsHidden()
                .disabled(isTrashing)

                VStack(alignment: .leading, spacing: 2) {
                    Text(group.title)
                        .font(.callout.weight(.medium))
                    Text("\(group.plainReason) · \(group.items.count)개 항목")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Text(DiagnosticEngine.formatBytes(UInt64(max(0, group.totalBytes))))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            DisclosureGroup(
                isExpanded: Binding(
                    get: { isExpanded },
                    set: { expanded in
                        if expanded {
                            expandedGroupIDs.insert(group.id)
                        } else {
                            expandedGroupIDs.remove(group.id)
                        }
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(group.items) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(item.name)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(DiagnosticEngine.formatBytes(UInt64(max(0, item.sizeBytes))))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            Text("\(item.proof.reasonText) · \(item.path)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(.top, 4)
            } label: {
                Text("세부 경로 보기")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private func startScan(allowAutoTrash: Bool) {
        model.automaticDeepCare.cancel()
        scanTask?.cancel()
        isScanning = true
        manualTrashSummary = nil
        selectedGroupIDs.removeAll()
        scanTask = Task.detached(priority: .userInitiated) {
            let result = DeepCareScanner.scan()
            if Task.isCancelled { return }

            let shouldAutoTrash = await MainActor.run { () -> Bool in
                guard allowAutoTrash, !self.hasExecutedAutoTrash, model.canRunMonitoring, model.canExecuteCleanup else {
                    return false
                }
                self.hasExecutedAutoTrash = true
                return true
            }
            if shouldAutoTrash {
                let safeItems = result.candidates.filter { $0.isSelectable && $0.proof.isConfirmedSafe }
                if safeItems.isEmpty {
                    let emptySummary = DeepCareTrashSummary(movedCount: 0, movedBytes: 0, skippedCount: 0, skippedReasons: [])
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.autoTrashSummary = emptySummary
                        self.scanResult = result
                        self.isScanning = false
                    }
                } else {
                    let summary = await DeepCareScanner.trashSelected(safeItems) {
                        await MainActor.run {
                            model.canRunMonitoring && model.canExecuteCleanup
                        }
                    }
                    if Task.isCancelled { return }
                    let refreshed = DeepCareScanner.scan()
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.autoTrashSummary = summary
                        self.scanResult = refreshed
                        self.isScanning = false
                    }
                }
            } else {
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.scanResult = result
                    self.isScanning = false
                }
            }
        }
    }

    private func startDeepClean() {
        guard !isScanning, !isTrashing, model.canRunMonitoring, model.canExecuteCleanup else { return }
        if selectedAmbiguousItems.isEmpty {
            scanTask?.cancel()
            controller.scheduleDeepCleanMoleAfterDismiss(trashSummary: autoTrashSummary)
            dismiss()
            return
        }
        runManualTrash(launchMoleAfter: true)
    }

    private func runManualTrash(launchMoleAfter: Bool) {
        model.automaticDeepCare.cancel()
        let items = selectedAmbiguousItems.filter(\.isSelectable)
        guard !items.isEmpty, !isTrashing else { return }
        isTrashing = true
        trashTask?.cancel()
        trashTask = Task.detached(priority: .userInitiated) {
            let summary = await DeepCareScanner.trashSelected(items) {
                await MainActor.run {
                    model.canRunMonitoring && model.canExecuteCleanup
                }
            }
            if Task.isCancelled {
                await MainActor.run {
                    self.isTrashing = false
                }
                return
            }
            if launchMoleAfter {
                await MainActor.run {
                    self.manualTrashSummary = summary
                    self.isTrashing = false
                    guard !Task.isCancelled, model.canRunMonitoring, model.canExecuteCleanup else { return }
                    let combined = combineSummaries(autoTrashSummary, summary)
                    controller.scheduleDeepCleanMoleAfterDismiss(trashSummary: combined)
                    dismiss()
                }
                return
            }
            let refreshed = DeepCareScanner.scan()
            await MainActor.run {
                guard !Task.isCancelled else {
                    self.isTrashing = false
                    return
                }
                self.manualTrashSummary = summary
                self.scanResult = refreshed
                self.selectedGroupIDs.removeAll()
                self.isTrashing = false
            }
        }
    }

    private func holdReasonParts(_ hold: DeepCareHoldSummary) -> [String] {
        var parts: [String] = []
        if hold.settingsNeededCount > 0 {
            parts.append("재설치 시 설정 필요 가능 \(hold.settingsNeededCount)개")
        }
        if hold.appDataProfileCount > 0 {
            parts.append("사용자 프로필·앱 자료 포함 가능 \(hold.appDataProfileCount)개")
        }
        if hold.unrecognizedOrWalCacheCount > 0 {
            parts.append("공유 SDK·미확인 캐시 또는 활성·미검증 WAL \(hold.unrecognizedOrWalCacheCount)개")
        }
        if hold.protectedOrBlockedCount > 0 {
            parts.append("보호·차단 \(hold.protectedOrBlockedCount)개")
        }
        return parts
    }

    private func combineSummaries(_ first: DeepCareTrashSummary?, _ second: DeepCareTrashSummary) -> DeepCareTrashSummary {
        guard let first else { return second }
        return DeepCareTrashSummary(
            movedCount: first.movedCount + second.movedCount,
            movedBytes: first.movedBytes + second.movedBytes,
            skippedCount: first.skippedCount + second.skippedCount,
            skippedReasons: first.skippedReasons + second.skippedReasons
        )
    }
}
