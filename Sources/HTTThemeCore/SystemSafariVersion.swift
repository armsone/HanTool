import Foundation

/// Desktop Safari version taken from the installed system Safari bundle (CFBundleShortVersionString).
/// Falls back to the previous OS-derived estimate when Safari cannot be read.
public enum SystemSafariVersion {
    public static let current: String = {
        for path in ["/Applications/Safari.app", "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app", "/System/Cryptexes/App/System/Applications/Safari.app"] {
            if let v = Bundle(path: path)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
               let first = v.first, first.isNumber, v.allSatisfy({ $0.isNumber || $0 == "." }) { return v }
        }
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return "\(major >= 26 ? major : major + 3).0"
    }()
    public static var applicationName: String { "Version/\(current) Safari/605.1.15" }
}
