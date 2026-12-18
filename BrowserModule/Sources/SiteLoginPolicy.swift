import Foundation

/// Per-origin policy for retaining site logins.
///
/// Eligible sites default to enabled. Only origins explicitly disabled are
/// persisted, so adding a new exclusion later does not silently disable sites.
internal enum SiteLoginPolicy {
    private static let disabledOriginsKey = "SiteLoginPolicy.disabledOrigins"

    static func isEligible(_ url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty,
              url.user == nil,
              url.password == nil
        else { return false }

        return !host.lowercased().trimmingTrailingDot().isEmpty
    }

    static func isEnabled(_ url: URL?) -> Bool {
        guard let url = url, isEligible(url), let origin = origin(for: url) else { return false }
        return !disabledOrigins().contains(origin)
    }

    static func setEnabled(_ enabled: Bool, for url: URL?) {
        guard let url = url, isEligible(url), let origin = origin(for: url) else { return }

        var disabled = disabledOrigins()
        if enabled {
            disabled.remove(origin)
        } else {
            disabled.insert(origin)
        }
        UserDefaults.standard.set(disabled.sorted(), forKey: disabledOriginsKey)
    }

    private static func disabledOrigins() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: disabledOriginsKey) ?? [])
    }

    private static func origin(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host else { return nil }
        let normalizedHost = host.lowercased().trimmingTrailingDot()
        guard !normalizedHost.isEmpty else { return nil }
        let port = url.port ?? (scheme == "http" ? 80 : 443)
        let formattedHost = normalizedHost.contains(":")
            ? "[\(normalizedHost)]"
            : normalizedHost
        return "\(scheme)://\(formattedHost):\(port)"
    }
}

private extension String {
    func trimmingTrailingDot() -> String {
        hasSuffix(".") ? String(dropLast()) : self
    }
}
