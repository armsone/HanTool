import Foundation
import Combine
import Darwin

@MainActor
public final class TorrentWatchFolderManager: ObservableObject {
    public static let shared = TorrentWatchFolderManager()

    private static let enabledKey = "hantool.torrentWatchFolder.enabled"
    private static let fingerprintsPrefix = "hantool.torrentWatchFolder.fingerprints."
    private static let maxTorrentMetadataBytes: Int64 = 10 * 1024 * 1024
    private static let ignoredTempExtensions: Set<String> = ["part", "tmp", "crdownload", "download"]

    @Published public private(set) var isEnabled: Bool

    // Always the browser's default download folder; the old "hantool.torrentWatchFolder.path" value is left unread.
    private var watchedFolderPath: String?
    private weak var appModel: AppModel?
    private var destinationSubscription: AnyCancellable?
    private var directorySource: DispatchSourceFileSystemObject?
    private var directoryFD: Int32 = -1
    private var reconciliationTimer: Timer?
    private var watcherGeneration: Int = 0
    private var isScanning: Bool = false
    private var pendingRetryWorkItem: DispatchWorkItem?
    private var failedAttempts: [String: (fingerprint: String, count: Int)] = [:]

    private init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    public static func isSavedWatchFolderEnabled() -> Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    public func restoreIfEnabled(appModel: AppModel) {
        follow(appModel)
    }

    public func setEnabled(_ enabled: Bool, appModel: AppModel) {
        self.isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)

        if self.appModel === appModel {
            restartWatcher()
        } else {
            follow(appModel)
        }
    }

    private func follow(_ appModel: AppModel) {
        guard self.appModel !== appModel else { return }
        self.appModel = appModel
        // Delivers the current folder immediately, then every later change, whichever view is shown.
        destinationSubscription = appModel.$destinationFolder
            .removeDuplicates()
            .sink { [weak self] path in
                self?.watchedFolderPath = path
                self?.restartWatcher()
            }
    }

    private func restartWatcher() {
        if isEnabled, let path = watchedFolderPath, !path.isEmpty {
            startWatcher(at: path)
        } else {
            stop()
        }
    }

    public func stop() {
        watcherGeneration += 1
        pendingRetryWorkItem?.cancel()
        pendingRetryWorkItem = nil
        failedAttempts.removeAll()

        reconciliationTimer?.invalidate()
        reconciliationTimer = nil

        if let source = directorySource {
            source.cancel()
            directorySource = nil
        }
        if directoryFD >= 0 {
            close(directoryFD)
            directoryFD = -1
        }
    }

    private func startWatcher(at path: String) {
        stop()
        guard isEnabled else { return }

        let gen = watcherGeneration
        let fd = open(path, O_EVTONLY)
        if fd >= 0 {
            self.directoryFD = fd
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                self?.scanIfActive(expectedGeneration: gen)
            }
            source.setCancelHandler {
                close(fd)
            }
            self.directorySource = source
            self.directoryFD = -1 // Owned by cancel handler now
            source.resume()
        }

        reconciliationTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scanIfActive(expectedGeneration: gen)
            }
        }

        scanIfActive(expectedGeneration: gen)
    }

    private func scanIfActive(expectedGeneration: Int) {
        guard isEnabled,
              expectedGeneration == watcherGeneration,
              let folderPath = watchedFolderPath,
              !folderPath.isEmpty,
              !isScanning else {
            return
        }

        isScanning = true
        defer { isScanning = false }

        let fm = FileManager.default
        let folderURL = URL(fileURLWithPath: folderPath, isDirectory: true)
        guard let contents = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            return
        }

        let fingerprints = loadFingerprints(for: folderPath)
        var nextFingerprints = Set<String>()
        var acceptedURLs: [URL] = []
        var needsRetry = false

        for fileURL in contents {
            guard expectedGeneration == watcherGeneration, isEnabled else { return }
            let name = fileURL.lastPathComponent
            if name.hasPrefix(".") { continue }

            let ext = fileURL.pathExtension.lowercased()
            if Self.ignoredTempExtensions.contains(ext) || ext != "torrent" {
                continue
            }

            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true,
                  let fileSize = values.fileSize,
                  fileSize > 0,
                  Int64(fileSize) <= Self.maxTorrentMetadataBytes else {
                continue
            }

            let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            let fp = "\(name)|\(fileSize)|\(Int64(mtime))"
            if fingerprints.contains(fp) {
                nextFingerprints.insert(fp)
                continue
            }

            // Offline bounded bencode parse to verify complete, valid .torrent file
            if Self.isValidTorrentMetadata(at: fileURL) {
                failedAttempts.removeValue(forKey: fileURL.path)
                nextFingerprints.insert(fp)
                acceptedURLs.append(fileURL)
            } else {
                // File may still be copying; retry up to 3 times per unchanged fingerprint
                let prev = failedAttempts[fileURL.path]
                let count = (prev?.fingerprint == fp) ? (prev!.count + 1) : 1
                failedAttempts[fileURL.path] = (fp, count)
                if count < 3 {
                    needsRetry = true
                } else {
                    nextFingerprints.insert(fp)
                }
            }
        }

        if nextFingerprints != fingerprints {
            saveFingerprints(nextFingerprints, for: folderPath)
        }
        if !acceptedURLs.isEmpty {
            if let appModel = self.appModel {
                TorrentPeerDownloadSession.shared.bind(appModel: appModel)
                TorrentPeerDownloadSession.shared.enqueue(
                    torrentURLs: acceptedURLs,
                    destinationFolder: folderPath
                )
            }
        }

        if needsRetry && expectedGeneration == watcherGeneration && isEnabled {
            pendingRetryWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.scanIfActive(expectedGeneration: expectedGeneration)
            }
            pendingRetryWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
        }
    }

    private static func isValidTorrentMetadata(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty,
              Int64(data.count) <= maxTorrentMetadataBytes else {
            return false
        }
        var parser = BencodeParser(data: data)
        guard let root = try? parser.parse(),
              let dict = root.asDict,
              dict["info"]?.asDict != nil else {
            return false
        }
        return true
    }

    private func fingerprintKey(for folderPath: String) -> String {
        let hash = folderPath.utf8.reduce(UInt64(5381)) { ($0 << 5) &+ $0 &+ UInt64($1) }
        return Self.fingerprintsPrefix + String(hash, radix: 16)
    }

    private func loadFingerprints(for folderPath: String) -> Set<String> {
        let key = fingerprintKey(for: folderPath)
        let array = UserDefaults.standard.stringArray(forKey: key) ?? []
        return Set(array)
    }

    private func saveFingerprints(_ fingerprints: Set<String>, for folderPath: String) {
        let key = fingerprintKey(for: folderPath)
        UserDefaults.standard.set(Array(fingerprints), forKey: key)
    }
}
