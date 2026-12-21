import Foundation

// Small static HTML helpers (no JavaScript is run here): tags with attributes, entity decoding, <title>.

struct TXTag {
    var name: String
    var attrs: [String: String]
    var range: Range<String.Index>
}

enum TXHTML {
    static func decodeEntities(_ s: String) -> String {
        var out = s
        let named = ["&amp;": "&", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&lt;": "<", "&gt;": ">", "&#x2F;": "/", "&#47;": "/"]
        for (k, v) in named { out = out.replacingOccurrences(of: k, with: v) }
        return out
    }

    private static let attrRegex = try! NSRegularExpression(pattern: #"([A-Za-z_:][-A-Za-z0-9_:.]*)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?"#)

    static func attributes(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        let ns = raw as NSString
        for m in attrRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1)).lowercased()
            var value = ""
            for g in 2...4 where m.range(at: g).location != NSNotFound { value = ns.substring(with: m.range(at: g)); break }
            if out[key] == nil { out[key] = decodeEntities(value) }
        }
        return out
    }

    static func tags(_ names: [String], in html: String) -> [TXTag] {
        let pattern = "<(" + names.joined(separator: "|") + #")\b([^>]*)>"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        var out: [TXTag] = []
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            guard let r = Range(m.range, in: html) else { continue }
            out.append(TXTag(name: ns.substring(with: m.range(at: 1)).lowercased(),
                             attrs: attributes(ns.substring(with: m.range(at: 2))), range: r))
        }
        return out
    }

    static func title(in html: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: #"<title[^>]*>(.*?)</title>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let m = re.firstMatch(in: html, range: NSRange(location: 0, length: (html as NSString).length)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        let t = decodeEntities(String(html[r])).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Contents of `<script type="application/ld+json">` blocks.
    static func jsonLD(in html: String) -> [Any] {
        guard let re = try? NSRegularExpression(pattern: #"<script[^>]*type\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script>"#,
                                                options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let ns = html as NSString
        var out: [Any] = []
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let body = ns.substring(with: m.range(at: 1))
            if let d = body.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) { out.append(j) }
        }
        return out
    }

    static func heightHint(_ text: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: #"(?<![0-9])(144|240|360|480|540|576|720|1080|1440|2160|4320)\s*[pP](?![a-zA-Z])"#),
              let m = re.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return Int(text[r])
    }
}
