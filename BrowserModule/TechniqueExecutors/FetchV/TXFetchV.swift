import Foundation

// htd-tech-fetchv
// Technique: "playlist -> variant choice -> fragment list -> parallel fragment transfer -> ordered join -> MP4".
// The address is an HLS playlist (master or media) or a finished, unprotected DASH manifest (.mpd: the same fragment
// transfer, join and MP4 step; the manifest only supplies the fragment lists, see Common/TXDash.swift). The master is read for its variants and separate audio rendition,
// one variant is chosen by the requested height, and every fragment is fetched by a small pool of workers (the pool
// shrinks when the server struggles), joined in playback order, and copied into an MP4. No page, no browser, no yt-dlp.
// Encrypted or DRM playlists are refused before any fragment is requested.

@main
struct FetchVTech: TXTechnique {
    static let id = "fetchv"
    static let summary = "HLS playlist, variant choice, parallel adaptive fragment transfer, ordered join"
    static let accepts = ["HLS playlist address (.m3u8, master or media, not live, not encrypted)", "DASH manifest address (.mpd, finished, one period, not protected)"]
    static func main() { TXMain.start(FetchVTech.self) }

    static func run(_ o: TXOptions) throws {
        let url = try TXSafety.validateInput(o.url)
        let tools = try TXMedia.requireTools(o.toolsDir)
        try TXFiles.ensureDirectory(o.outDir)
        guard !o.audioOnly else { throw TXFailure.unsupported("음원만 받는 일은 이 방식이 맡지 않습니다.") }
        var headers: [String: String] = [:]
        if let r = o.referer { headers["Referer"] = r }
        // Parallel, adaptive fragment pool (the pool shrinks when the server struggles).
        if TXSafety.isDASHPath(url) {
            try TXDashJob.run(url: url, o: o, tools: tools, headers: headers, workers: o.workers ?? 6, adaptive: true,
                              technique: id, label: "조각")
            return
        }
        try TXHLSJob.run(url: url, o: o, tools: tools, headers: headers, workers: o.workers ?? 6, adaptive: true,
                         technique: id, label: "조각")
    }
}
