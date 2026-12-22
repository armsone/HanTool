import Foundation

// MARK: - Delivery kinds: how the video is provided decides the way it is received
//
// The kind is read from what the address IS (a media file, an HLS playlist, a DASH manifest, a player without an address)
// and from what the server reported about it (the size of a file). It never looks at a host name or a site. Each kind has
// its own receiving path; a way is chosen before anything is requested, not only after another way failed.
//
//   kind             how it is received                                                    new or reused
//   ---------------  --------------------------------------------------------------------  --------------------------------
//   directFile       the existing general procedure (extractor + engine transfer), and      reused
//                    on a plain failure the existing executor chain
//   largeFile        HanTool Engine's ledger transfer FIRST (verified ranges, only the      reused executor, new first choice
//                    broken part is received again, same-source pinning), then as above
//   hlsPlaylist      the existing general procedure, then the playlist fragment executors   reused (unchanged)
//   dashManifest     the fragment executor's DASH path FIRST (manifest -> fragment lists    NEW (the bundled FFmpeg cannot
//                    -> parallel fragments -> join -> MP4), then as above                   read DASH, so no path took it)
//   playerOnly       nothing to receive by address (blob player)                            -
//   "열린 페이지에서 직접 받기" (explicit choice) is always the open tab's own WebKit download and is never handed to
//   another transfer; a failed or refused direct download is reported, not retried elsewhere.
// Stops: cancel, protection, login/permission refusal and verification outcomes end every path (no next way).

enum MediaDeliveryKind: String, Equatable {
    case directFile, largeFile, hlsPlaylist, dashManifest, playerOnly

    /// A file at least this big is received with the resumable, verified-range transfer first.
    static let largeFileBytes: Int64 = 256 * 1024 * 1024

    static func classify(kind: MediaCandidate.Kind, url: URL?, size: Int64?) -> MediaDeliveryKind {
        switch kind {
        case .blob: return .playerOnly
        case .hls: return .hlsPlaylist
        case .dash: return .dashManifest
        default: break
        }
        guard let url else { return .playerOnly }
        return classify(url: url, size: size)
    }

    /// Job-level (address only): the same decision for a candidate and for the job made from it.
    static func classify(url: URL, size: Int64?) -> MediaDeliveryKind {
        switch TechniqueExecutorChain.addressKind(url) {
        case .hls: return .hlsPlaylist
        case .dash: return .dashManifest
        case .file:
            if let size, size >= largeFileBytes { return .largeFile }
            return .directFile
        case .page: return .directFile
        }
    }

    /// Executors tried FIRST for this kind (before the general procedure). Empty = the general procedure as before.
    var firstExecutors: [TechniqueExecutorID] {
        switch self {
        case .largeFile: return [.hantool]
        case .dashManifest: return [.fetchv]
        case .directFile, .hlsPlaylist, .playerOnly: return []
        }
    }

    /// Short line telling the user which way this kind takes.
    var routeNote: String {
        switch self {
        case .directFile: return "파일 한 개 방식으로 받습니다."
        case .largeFile: return "대용량 파일이라 끊겨도 받은 부분은 유지하고 이어받는 방식으로 먼저 받습니다."
        case .hlsPlaylist: return "조각형 재생목록(HLS) 방식으로 받습니다."
        case .dashManifest: return "조각형 DASH 방식(영상·음성 조각을 받아 MP4로 합침)으로 먼저 받습니다."
        case .playerOnly: return "받을 수 있는 주소가 아직 없습니다."
        }
    }
}
