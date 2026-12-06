import SwiftUI
import WebKit
import Security
import Darwin
import AppKit

/// Site-specific credential storage reusing GoogleAutofill patterns.
///
/// Security constraints:
/// - Exact committed HTTP or HTTPS origin including port (e.g. "https://example.com:443", "https://example.com", "http://example.com:8080", or "http://example.com").
/// - User credentials are saved ONLY through explicit native UI actions (never scraped or auto-saved from DOM).
/// - Secrets stored in macOS Keychain with kSecAttrAccessibleWhenUnlockedThisDeviceOnly.
/// - Keychain service: "com.hanstree.HttpsDown.site-autofill".
/// - Account key: canonical exact HTTP or HTTPS origin + "\0" + username.
/// - One narrow exception, fill-only: accounts saved for "https://example.com" are also offered on exactly
///   "https://www.example.com" (same https scheme, default port, host == "www." + saved host) and ONLY when the saved
///   host is a registrable domain in the Public Suffix List (PublicSuffixList: ICANN and PRIVATE sections), so
///   co.kr, github.io, surge.sh and every other public or shared suffix, an unknown TLD, a missing or altered list all
///   fail closed. No other subdomain, port or scheme, and not the reverse direction. Nothing is copied, merged or
///   re-keyed: the Keychain item stays under its own origin, and anything saved on the www page is stored under the
///   www origin.
/// - Non-secret account list mirrored in UserDefaults for UI and pre-fill probe, avoiding premature Keychain prompts.
/// - Deliberate user action ("지금 채우기") fills visible empty username and password fields in the main frame.
/// - Passwords stored solely in Keychain (never in UserDefaults or logs).
/// - Never logs secrets or passwords.
public enum SiteCredentialStore {
    public static let service = "com.hanstree.HttpsDown.site-autofill"
    private static let accountsIndexKey = "siteAutofillAccountsIndex" // [Origin: [Username]]

    public struct Record: Codable {
        public var origin: String
        public var username: String
        public var password: String

        public init(origin: String, username: String, password: String) {
            self.origin = origin
            self.username = username
            self.password = password
        }
    }

    /// Exact HTTP or HTTPS origin including port normalization: scheme://host[:port]. Rejects userinfo, paths, non-HTTP(S).
    public static func canonicalOrigin(for url: URL?) -> String? {
        guard let url = url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        guard let rawScheme = comps.scheme?.lowercased(),
              (rawScheme == "https" || rawScheme == "http"),
              let host = comps.host?.lowercased(), !host.isEmpty,
              comps.user == nil, comps.password == nil else { return nil }
        let port = comps.port
        if rawScheme == "https" {
            if let p = port, p != 443 {
                return "https://\(host):\(p)"
            } else {
                return "https://\(host)"
            }
        } else {
            if let p = port, p != 80 {
                return "http://\(host):\(p)"
            } else {
                return "http://\(host)"
            }
        }
    }

    /// The same origin as page JavaScript reports it (`location.origin`, `URL.origin`): internationalized hosts in ASCII
    /// punycode (https://www.xn--bcher-kva.xn--3e0b707e), IPv6 in brackets, default port omitted. Only for comparing with
    /// values that come from the page. `canonicalOrigin` (Unicode host, as `URLComponents.host` shows it) stays the
    /// Keychain account key and index key, so items saved before this existed are still found, and none is renamed or moved.
    public static func asciiOrigin(for url: URL?) -> String? {
        guard let url, canonicalOrigin(for: url) != nil,
              let scheme = URLComponents(url: url, resolvingAgainstBaseURL: false)?.scheme?.lowercased(),
              var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if host.contains(":") && !host.hasPrefix("[") { host = "[\(host)]" }
        guard host.unicodeScalars.allSatisfy({ $0.value < 0x80 }) else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = URLComponents(url: url, resolvingAgainstBaseURL: false)?.port
        if let port, port != defaultPort { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    /// `asciiOrigin(for:)` of a stored/canonical origin string such as "https://www.bücher.한국".
    public static func asciiOrigin(forCanonicalOrigin origin: String?) -> String? {
        guard let origin, let url = URL(string: origin), canonicalOrigin(for: url) == origin else { return nil }
        return asciiOrigin(for: url)
    }

    private static var index: [String: [String]] {
        get { HTDBrowserDefaults.standard.dictionary(forKey: accountsIndexKey) as? [String: [String]] ?? [:] }
        set { HTDBrowserDefaults.standard.set(newValue, forKey: accountsIndexKey) }
    }

    public static func accounts(forOrigin origin: String) -> [String] {
        let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        return index[trimmed] ?? []
    }

    public static func savedOrigins() -> [String] {
        Array(index.keys).sorted()
    }

    public static func hasSavedCredential(forOrigin origin: String) -> Bool {
        !accounts(forOrigin: origin).isEmpty
    }

    /// A saved account that may be offered on a page, with the origin its Keychain item is stored under.
    public struct OfferedAccount: Equatable {
        public let storageOrigin: String
        public let username: String
    }

    /// True only when `host` (already-lowercased host, Unicode or punycode, no trailing dot, no port) is exactly a registrable domain of
    /// the Public Suffix List: one operator's name directly under a public or shared suffix. False for suffixes themselves
    /// (co.kr, github.io, surge.sh), unknown TLDs, IP literals, and whenever the list is unavailable or fails its check.
    public static func isRegistrableApex(_ host: String, using list: PublicSuffixList? = PublicSuffixList.bundled) -> Bool {
        // `URLComponents.host` (hence canonicalOrigin) shows internationalized hosts decoded (www.bücher.한국); the list
        // is matched on the ASCII (punycode) form the browser actually connects to.
        guard let list, let ascii = PublicSuffixList.asciiHost(host),
              let registrable = list.registrableDomain(ofHost: ascii) else { return false }
        return registrable == ascii
    }

    /// Storage origin whose accounts are also offered on `pageOrigin`: only "https://www.<host>" -> "https://<host>"
    /// (https, default port on both, `<host>` a registrable domain per `isRegistrableApex`). Nil for everything else.
    public static func trustedStorageOrigin(forPageOrigin pageOrigin: String,
                                            using list: PublicSuffixList? = PublicSuffixList.bundled) -> String? {
        guard let url = URL(string: pageOrigin), canonicalOrigin(for: url) == pageOrigin,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme == "https", comps.port == nil,
              let host = comps.host, host.hasPrefix("www.") else { return nil }
        let apex = String(host.dropFirst(4))
        guard isRegistrableApex(apex, using: list) else { return nil }
        return "https://\(apex)"
    }

    /// Page origin on which accounts stored under `storageOrigin` are additionally offered (inverse of the above).
    public static func trustedPageOrigin(forStorageOrigin storageOrigin: String,
                                         using list: PublicSuffixList? = PublicSuffixList.bundled) -> String? {
        guard let url = URL(string: storageOrigin), canonicalOrigin(for: url) == storageOrigin,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme == "https", comps.port == nil, let host = comps.host,
              isRegistrableApex(host, using: list) else { return nil }
        return "https://www.\(host)"
    }

    /// Accounts to offer on a page: its own first, then the trusted sibling's (an own account wins on equal username).
    public static func offeredAccounts(forPageOrigin pageOrigin: String) -> [OfferedAccount] {
        var result = accounts(forOrigin: pageOrigin).map { OfferedAccount(storageOrigin: pageOrigin, username: $0) }
        if let sibling = trustedStorageOrigin(forPageOrigin: pageOrigin) {
            for username in accounts(forOrigin: sibling) where !result.contains(where: { $0.username == username }) {
                result.append(OfferedAccount(storageOrigin: sibling, username: username))
            }
        }
        return result
    }

    public static func hasOfferedCredential(forPageOrigin pageOrigin: String) -> Bool {
        !offeredAccounts(forPageOrigin: pageOrigin).isEmpty
    }

    private static func keychainAccountKey(origin: String, username: String) -> String {
        "\(Data(origin.utf8).base64EncodedString()):\(Data(username.utf8).base64EncodedString())"
    }

    private static func query(origin: String, username: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccountKey(origin: origin, username: username)
        ]
    }

    public static func read(origin: String, username: String) -> Record? {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !trimmedUser.isEmpty else { return nil }

        var q = query(origin: trimmedOrigin, username: trimmedUser)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let password = String(data: data, encoding: .utf8) else {
            return nil
        }
        return Record(origin: trimmedOrigin, username: trimmedUser, password: password)
    }

    @discardableResult
    public static func save(origin: String, username: String, password: String, replacing: Bool) -> Bool {
        guard let url = URL(string: origin), let canonical = canonicalOrigin(for: url) else { return false }
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUsername.isEmpty, !password.isEmpty else { return false }
        guard let passwordData = password.data(using: .utf8) else { return false }

        var q = query(origin: canonical, username: cleanUsername)
        let status: OSStatus
        if replacing {
            status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: passwordData] as CFDictionary)
        } else {
            q[kSecValueData as String] = passwordData
            q[kSecAttrLabel as String] = "한툴 사이트 계정"
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { return false }

        var idx = index
        var userList = idx[canonical] ?? []
        if !userList.contains(cleanUsername) {
            userList.append(cleanUsername)
            idx[canonical] = userList
            index = idx
        }
        return true
    }

    @discardableResult
    public static func replace(origin: String, oldUsername: String, username: String, password: String) -> Bool {
        guard let url = URL(string: origin), let canonical = canonicalOrigin(for: url) else { return false }
        let cleanOld = oldUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOld.isEmpty, !cleanNew.isEmpty, !password.isEmpty else { return false }
        guard cleanOld != cleanNew else { return false }
        guard let passwordData = password.data(using: .utf8) else { return false }

        let currentAccounts = accounts(forOrigin: canonical)
        guard currentAccounts.contains(cleanOld), !currentAccounts.contains(cleanNew) else { return false }

        let q = query(origin: canonical, username: cleanOld)
        let newKey = keychainAccountKey(origin: canonical, username: cleanNew)
        let attributesToUpdate: [String: Any] = [
            kSecAttrAccount as String: newKey,
            kSecValueData as String: passwordData
        ]

        let status = SecItemUpdate(q as CFDictionary, attributesToUpdate as CFDictionary)
        guard status == errSecSuccess else { return false }

        var idx = index
        if var userList = idx[canonical] {
            if let i = userList.firstIndex(of: cleanOld) {
                userList[i] = cleanNew
            } else {
                userList.append(cleanNew)
            }
            idx[canonical] = userList
            index = idx
        }
        return true
    }

    /// Returns errSecSuccess once the item is gone (or was already absent); otherwise the SecItemDelete status, index untouched.
    @discardableResult
    public static func delete(origin: String, username: String) -> OSStatus {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !trimmedUser.isEmpty else { return errSecParam }

        let q = query(origin: trimmedOrigin, username: trimmedUser)
        var status = SecItemDelete(q as CFDictionary)

        // Items created under a different code identity are not owned by this app, so SecItemDelete
        // refuses them with errSecInvalidOwnerEdit. The legacy keychain still lets the item ref for the exact
        // service/account be deleted (no password data requested, ACL untouched).
        if status == errSecInvalidOwnerEdit {
            let account = keychainAccountKey(origin: trimmedOrigin, username: trimmedUser)
            var itemRef: SecKeychainItem?
            let findStatus = SecKeychainFindGenericPassword(
                nil,
                UInt32(service.utf8.count), service,
                UInt32(account.utf8.count), account,
                nil, nil, &itemRef
            )
            if findStatus == errSecSuccess, let itemRef {
                status = SecKeychainItemDelete(itemRef)
            }
        }

        guard status == errSecSuccess || status == errSecItemNotFound else { return status }

        var idx = index
        if var userList = idx[trimmedOrigin] {
            userList.removeAll { $0 == trimmedUser }
            if userList.isEmpty {
                idx.removeValue(forKey: trimmedOrigin)
            } else {
                idx[trimmedOrigin] = userList
            }
            index = idx
        }
        return errSecSuccess
    }
}

/// Helper that handles filling site credentials safely into visible main-frame inputs.
@MainActor
public final class SiteAutofill {
    private static let world = WKContentWorld.world(name: "HttpsDownSiteFill")

    public static func fill(
        in webView: WKWebView,
        origin: String,
        username: String,
        isCurrent: @escaping () -> Bool,
        onNotice: @escaping (String) -> Void
    ) {
        guard isCurrent() else {
            onNotice("페이지 또는 탭 상태가 바뀌어 입력을 취소했습니다.")
            return
        }

        // `origin` is where the account is stored; the page may be that origin or its one trusted www counterpart.
        guard let currentURL = webView.url,
              let canonical = SiteCredentialStore.canonicalOrigin(for: currentURL),
              canonical == origin || canonical == SiteCredentialStore.trustedPageOrigin(forStorageOrigin: origin) else {
            onNotice("현재 페이지 주소와 저장된 사이트 주소가 달라 채우지 못했습니다.")
            return
        }

        // Revalidate isCurrent before Keychain access
        guard isCurrent() else {
            onNotice("페이지 또는 탭 상태가 바뀌어 입력을 취소했습니다.")
            return
        }

        guard let rec = SiteCredentialStore.read(origin: origin, username: username) else {
            onNotice("저장된 로그인 정보를 키체인에서 읽지 못했습니다.")
            return
        }

        // Revalidate isCurrent after Keychain access
        guard isCurrent() else {
            onNotice("키체인 확인 중 페이지 또는 탭이 바뀌어 입력을 취소했습니다.")
            return
        }

        // Check again after Keychain access to guard against tab/navigation switch during prompt
        guard let recheckedURL = webView.url,
              let recheckedOrigin = SiteCredentialStore.canonicalOrigin(for: recheckedURL),
              recheckedOrigin == canonical else {
            onNotice("키체인 확인 중 페이지가 바뀌어 입력을 취소했습니다.")
            return
        }

        // The page reports origins in ASCII (location.origin, URL.origin); storage keys stay in canonicalOrigin form.
        guard let asciiExpected = SiteCredentialStore.asciiOrigin(for: currentURL) else {
            onNotice("현재 페이지 주소를 확인하지 못해 채우지 못했습니다.")
            return
        }
        let asciiTrusted = SiteCredentialStore.trustedStorageOrigin(forPageOrigin: canonical)
            .flatMap { SiteCredentialStore.asciiOrigin(forCanonicalOrigin: $0) }

        var secretPassword: String? = rec.password
        let fillUsername = rec.username

        // Pages like Flutter web drop their text-editing connection while the window is unfocused (e.g. while a sheet
        // is attached) and rebuild the inputs from their own state on refocus, discarding values written meanwhile.
        // So wait (bounded) for the document to regain focus before filling, and report success only if the values
        // are still in the same inputs one frame later.
        let script = """
        function nextFrame() {
            return new Promise(function(resolve) {
                setTimeout(resolve, 200);
                requestAnimationFrame(function() { setTimeout(resolve, 0); });
            });
        }
        if (!document.hasFocus()) {
            await new Promise(function(resolve) {
                var done = false;
                function finish() {
                    if (done) return;
                    done = true;
                    window.removeEventListener('focus', finish, true);
                    resolve();
                }
                window.addEventListener('focus', finish, true);
                setTimeout(finish, 1200);
            });
            await nextFrame();
            await nextFrame();
        }
        function setNativeValue(el, v) {
            var desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
            if (desc && desc.set) {
                desc.set.call(el, v);
            } else {
                el.value = v;
            }
        }

        var filledInputs = null;
        var code = await (async function() {
            try {
                if (window !== window.top) return 0;
                if (location.origin !== expectedOrigin) return 0;
                var startDoc = document;
                var startHref = window.location.href;

                function isCandidateInput(el) {
                    if (!el || el.disabled || el.readOnly) return false;
                    var st = getComputedStyle(el);
                    if (st.visibility === 'hidden' || st.display === 'none') return false;
                    var r = el.getBoundingClientRect();
                    if (r.width < 2 || r.height < 2) return false;
                    return true;
                }

                function checkEligibleForm(form) {
                    if (!form || !(form instanceof HTMLFormElement)) return null;

                    var rawMethodAttr = form.getAttribute('method');
                    var rawActionAttr = form.getAttribute('action');

                    // Generalized fallback for single eligible HTTPS same-origin same-document login form that omitted method and action
                    var isHttps = (location.protocol === 'https:');
                    var isImplicitFallback = false;
                    if (isHttps && rawMethodAttr === null && (rawActionAttr === null || rawActionAttr.trim() === '')) {
                        isImplicitFallback = true;
                    }

                    // Validate form method: must be POST (effective method defaults to GET if empty, reject non-POST unless approved fallback)
                    var formMethod = (rawMethodAttr || form.method || 'get').trim().toLowerCase();
                    if (formMethod !== 'post' && !isImplicitFallback) return null;

                    function isAllowedTopTarget(actionOrigin) {
                        return window === window.top &&
                            location.origin === 'https://nid.naver.com' &&
                            actionOrigin === location.origin;
                    }

                    // Validate form target: must not target non-self (e.g. _blank, _parent, external frame),
                    // except _top on the top-level https://nid.naver.com document submitting to the same origin.
                    // Also check document <base target="..."> if form does not specify target
                    var formTargetAttr = form.getAttribute('target');
                    var effectiveTarget = '';
                    if (formTargetAttr !== null && formTargetAttr.trim() !== '') {
                        effectiveTarget = formTargetAttr.trim().toLowerCase();
                    } else {
                        var baseEl = document.querySelector('base[target]');
                        if (baseEl) {
                            var baseTarget = baseEl.getAttribute('target');
                            if (baseTarget !== null && baseTarget.trim() !== '') {
                                effectiveTarget = baseTarget.trim().toLowerCase();
                            }
                        }
                    }
                    if (effectiveTarget !== '' && effectiveTarget !== '_self' && effectiveTarget !== '_top') return null;

                    // Validate form action: must resolve to valid HTTP or HTTPS on an allowed origin (the page's own, or its
                    // one trusted apex counterpart: see allowedActionOrigins)
                    // Account for document.baseURI and form.action
                    var rawAction = form.getAttribute('action');
                    var baseForAction = document.baseURI || window.location.href;
                    var resolvedActionUrl;
                    try {
                        resolvedActionUrl = new URL(rawAction !== null ? rawAction : (form.action || ''), baseForAction);
                    } catch(e) {
                        return null;
                    }
                    if ((resolvedActionUrl.protocol !== 'https:' && resolvedActionUrl.protocol !== 'http:') || allowedActionOrigins.indexOf(resolvedActionUrl.origin) === -1) {
                        return null;
                    }
                    if (isImplicitFallback) {
                        if (resolvedActionUrl.origin !== location.origin || resolvedActionUrl.protocol !== 'https:') {
                            return null;
                        }
                    }
                    if (effectiveTarget === '_top' && !isAllowedTopTarget(resolvedActionUrl.origin)) {
                        return null;
                    }

                    // Refuse forms with unsafe submit button formAction/formTarget/formMethod overrides
                    var submitButtons = document.querySelectorAll('button, input[type=submit], input[type=image]');
                    for (var sb = 0; sb < submitButtons.length; sb++) {
                        var btn = submitButtons[sb];
                        if (btn.form !== form || (btn.type !== 'submit' && btn.type !== 'image')) continue;
                        if (btn.hasAttribute('formmethod')) {
                            var bMethod = (btn.getAttribute('formmethod') || '').trim().toLowerCase();
                            if (bMethod !== 'post') return null;
                        }
                        var btnActionOrigin = resolvedActionUrl.origin;
                        if (btn.hasAttribute('formaction')) {
                            var bAction = btn.getAttribute('formaction');
                            try {
                                var resolvedBtnAction = new URL(bAction !== null ? bAction : '', baseForAction);
                                if ((resolvedBtnAction.protocol !== 'https:' && resolvedBtnAction.protocol !== 'http:') || allowedActionOrigins.indexOf(resolvedBtnAction.origin) === -1) {
                                    return null;
                                }
                                if (isImplicitFallback && (resolvedBtnAction.origin !== location.origin || resolvedBtnAction.protocol !== 'https:')) {
                                    return null;
                                }
                                btnActionOrigin = resolvedBtnAction.origin;
                            } catch(e) {
                                return null;
                            }
                        }
                        if (btn.hasAttribute('formtarget')) {
                            var bTarget = (btn.getAttribute('formtarget') || '').trim().toLowerCase();
                            if (bTarget === '_top') {
                                if (!isAllowedTopTarget(btnActionOrigin)) return null;
                            } else if (bTarget !== '' && bTarget !== '_self') {
                                return null;
                            }
                        }
                    }

                    // Must have exactly one visible eligible password field
                    var formPwInputs = form.querySelectorAll('input[type=password]');
                    var visibleFormPws = [];
                    for (var p = 0; p < formPwInputs.length; p++) {
                        if (formPwInputs[p].form === form && isCandidateInput(formPwInputs[p])) {
                            visibleFormPws.push(formPwInputs[p]);
                        }
                    }
                    if (visibleFormPws.length !== 1) return null;
                    var pwInput = visibleFormPws[0];

                    // Reject new-password explicitly
                    var pwAC = (pwInput.getAttribute('autocomplete') || '').toLowerCase().trim();
                    if (pwAC.split(/\\s+/).includes('new-password')) return null;

                    // Must have recognizable username candidate
                    var formInputs = form.querySelectorAll('input');
                    var strongCandidates = [];
                    var fallbackCandidates = [];
                    var strongNames = ['username', 'user', 'login', 'userid', 'login_id', 'loginid', 'member_id', 'memberid', 'mb_id', 'id', 'email'];

                    for (var u = 0; u < formInputs.length; u++) {
                        var inp = formInputs[u];
                        if (inp === pwInput || inp.form !== form) continue;
                        var t = (inp.getAttribute('type') || inp.type || 'text').toLowerCase();
                        if (t === 'hidden' || t === 'password' || t === 'submit' || t === 'button' || t === 'reset' || t === 'checkbox' || t === 'radio' || t === 'file' || t === 'image' || t === 'search') {
                            continue;
                        }
                        if (inp.disabled || inp.readOnly) continue;
                        if (!isCandidateInput(inp)) continue;

                        var ac = (inp.getAttribute('autocomplete') || '').toLowerCase().trim();
                        var name = (inp.name || '').toLowerCase();
                        var id = (inp.id || '').toLowerCase();

                        var isStrong = false;
                        if (ac === 'username' || ac.split(/\\s+/).indexOf('username') !== -1) {
                            isStrong = true;
                        } else if (ac === 'email' || ac.split(/\\s+/).indexOf('email') !== -1) {
                            isStrong = true;
                        } else if (strongNames.indexOf(name) !== -1 || strongNames.indexOf(id) !== -1) {
                            isStrong = true;
                        }

                        if (isStrong) {
                            strongCandidates.push(inp);
                        } else if (t === 'text' || t === 'email' || t === 'tel') {
                            fallbackCandidates.push(inp);
                        }
                    }

                    var candidateUsername = null;
                    if (strongCandidates.length === 1) {
                        candidateUsername = strongCandidates[0];
                    } else if (strongCandidates.length === 0 && fallbackCandidates.length === 1) {
                        candidateUsername = fallbackCandidates[0];
                    } else {
                        return null;
                    }

                    return {
                        form: form,
                        pwInput: pwInput,
                        candidateUsername: candidateUsername,
                        isImplicitFallback: isImplicitFallback
                    };
                }

                // Helper to collect elements across document and open shadow roots
                function queryAllDeep(selector) {
                    var results = [];
                    function search(root) {
                        if (!root) return;
                        var found = root.querySelectorAll(selector);
                        for (var i = 0; i < found.length; i++) {
                            if (results.indexOf(found[i]) === -1) {
                                results.push(found[i]);
                            }
                        }
                        var allEls = root.querySelectorAll('*');
                        for (var j = 0; j < allEls.length; j++) {
                            var el = allEls[j];
                            if (el.shadowRoot) {
                                search(el.shadowRoot);
                            }
                        }
                    }
                    search(document);
                    return results;
                }

                // Check focused element's form first
                var targetFormInfo = null;
                var activeEl = document.activeElement;
                if (activeEl && activeEl.form) {
                    var focusedInfo = checkEligibleForm(activeEl.form);
                    if (focusedInfo) {
                        targetFormInfo = focusedInfo;
                    }
                }

                // If no focused eligible form, find unique eligible form across all forms in document and open shadow roots
                if (!targetFormInfo) {
                    var docForms = queryAllDeep('form');
                    var eligibleForms = [];
                    for (var f = 0; f < docForms.length; f++) {
                        var info = checkEligibleForm(docForms[f]);
                        if (info) {
                            eligibleForms.push(info);
                        }
                    }

                    if (eligibleForms.length > 1) {
                        function isExposed(input) {
                            var rect = input.getBoundingClientRect();
                            var x = rect.left + rect.width / 2;
                            var y = rect.top + rect.height / 2;
                            return document.elementFromPoint(x, y) === input;
                        }
                        eligibleForms = eligibleForms.filter(function(info) {
                            return isExposed(info.candidateUsername) && isExposed(info.pwInput);
                        });
                        if (eligibleForms.length !== 1) return 4;
                    }

                    if (eligibleForms.length === 1) {
                        targetFormInfo = eligibleForms[0];
                    } else {
                        // Check if there are visible passwords anywhere (including open shadow roots) to return appropriate code
                        var allPwInputs = queryAllDeep('input[type=password]');
                        var anyVisiblePw = false;
                        for (var i = 0; i < allPwInputs.length; i++) {
                            if (isCandidateInput(allPwInputs[i])) {
                                anyVisiblePw = true;
                                break;
                            }
                        }
                        return anyVisiblePw ? 4 : 1;
                    }
                }

                var pwInput = targetFormInfo.pwInput;
                var candidateUsername = targetFormInfo.candidateUsername;

                // Unambiguous matching username field must be blank or match selected user
                var currentVal = (candidateUsername.value || '').trim();
                if (currentVal !== '' && currentVal !== userVal) {
                    return 4;
                }

                // If fallback active for implicit method/action login form, turn native fallback into same-origin POST and verify method immediately before assigning credentials
                if (targetFormInfo.isImplicitFallback) {
                    var targetForm = targetFormInfo.form;
                    targetForm.setAttribute('method', 'post');
                    targetForm.method = 'post';
                    var effectiveMethod = (targetForm.getAttribute('method') || targetForm.method || '').trim().toLowerCase();
                    if (effectiveMethod !== 'post') return 4;
                    // Native default-submit guard: reject unsafe effective method, action, and target including actual submitter overrides at event time while not stopping site handlers
                    if (!targetForm.__hantoolSubmitGuardAttached) {
                        targetForm.__hantoolSubmitGuardAttached = true;
                        targetForm.addEventListener('submit', function(ev) {
                            var submitter = ev.submitter || null;
                            var sOverride = function(attr, fb) {
                                return (submitter && submitter.hasAttribute(attr)) ? submitter.getAttribute(attr) : fb;
                            };
                            var curMethod = (sOverride('formmethod', targetForm.getAttribute('method')) || targetForm.method || 'get').trim().toLowerCase();
                            if (curMethod !== 'post') {
                                ev.preventDefault();
                                return;
                            }
                            var curTarget = (sOverride('formtarget', targetForm.getAttribute('target')) || '').trim().toLowerCase();
                            if (curTarget !== '' && curTarget !== '_self') {
                                ev.preventDefault();
                                return;
                            }
                            var curAction = sOverride('formaction', targetForm.getAttribute('action'));
                            try {
                                var resUrl = new URL(curAction !== null ? curAction : (targetForm.action || ''), document.baseURI || window.location.href);
                                if (resUrl.origin !== location.origin || resUrl.protocol !== 'https:') {
                                    ev.preventDefault();
                                    return;
                                }
                            } catch (_) {
                                ev.preventDefault();
                                return;
                            }
                        }, false);
                    }
                }

                // Sequential fill for controlled forms: set username, dispatch input/change, await a frame
                // then revalidate target context and form connection before setting password and dispatching its events.
                setNativeValue(candidateUsername, userVal);
                candidateUsername.dispatchEvent(new Event('input', { bubbles: true }));
                candidateUsername.dispatchEvent(new Event('change', { bubbles: true }));

                await nextFrame();

                // Revalidate unchanged document/location/account target, connectivity to the same form, origin/URL, and no user overwrite
                if (document !== startDoc || window.location.href !== startHref || location.origin !== expectedOrigin) {
                    return 4;
                }
                var targetForm = targetFormInfo.form;
                if (!candidateUsername.isConnected || !pwInput.isConnected ||
                    candidateUsername.form !== targetForm || pwInput.form !== targetForm) {
                    return 4;
                }

                // Rerun checkEligibleForm(targetForm); require its pwInput and candidateUsername to be identical
                // and that the effective method is still POST (for new implicit original forms require their preassigned POST didn't disappear)
                var recheckedFormInfo = checkEligibleForm(targetForm);
                if (!recheckedFormInfo ||
                    recheckedFormInfo.pwInput !== pwInput ||
                    recheckedFormInfo.candidateUsername !== candidateUsername) {
                    return 4;
                }
                var effectiveMethodAfterYield = (targetForm.getAttribute('method') || targetForm.method || '').trim().toLowerCase();
                if (effectiveMethodAfterYield !== 'post') {
                    return 4;
                }

                if (candidateUsername.value !== userVal) {
                    return 4;
                }
                var currentPwVal = pwInput.value || '';
                if (currentPwVal !== '' && currentPwVal !== passVal) {
                    return 4;
                }

                setNativeValue(pwInput, passVal);
                pwInput.dispatchEvent(new Event('input', { bubbles: true }));
                pwInput.dispatchEvent(new Event('change', { bubbles: true }));

                // Verify actual populated values after events
                if (candidateUsername.value !== userVal || pwInput.value !== passVal) {
                    return 4;
                }

                filledInputs = [candidateUsername, pwInput];
                return 2;
            } catch(e) {
                return -1;
            }
        })();
        if (code === 2) {
            await nextFrame();
            if (!filledInputs[0].isConnected || !filledInputs[1].isConnected ||
                filledInputs[0].value !== userVal || filledInputs[1].value !== passVal) {
                return 5;
            }
        }
        return code;
        """

        webView.callAsyncJavaScript(
            script,
            arguments: [
                "expectedOrigin": asciiExpected,
                "allowedActionOrigins": [asciiExpected] + (asciiTrusted.map { [$0] } ?? []),
                "userVal": fillUsername,
                "passVal": secretPassword ?? ""
            ],
            in: nil,
            in: world
        ) { result in
            MainActor.assumeIsolated {
                secretPassword = nil
                // Revalidate isCurrent after probe
                guard isCurrent() else {
                    onNotice("입력 실행 중 탭 또는 페이지가 바뀌었습니다.")
                    return
                }

                switch result {
                case .success(let code):
                    if let c = code as? Int {
                        if c == 2 {
                            onNotice("저장된 아이디와 비밀번호를 입력했습니다.")
                        } else if c == 1 {
                            onNotice("페이지에서 비밀번호 입력 칸을 찾지 못했습니다.")
                        } else if c == 3 {
                            onNotice("전송 주소(Action)가 사이트 주소와 달라 안전을 위해 입력을 취소했습니다.")
                        } else if c == 5 {
                            onNotice("페이지가 입력한 값을 유지하지 않아 채우지 못했습니다.")
                        } else {
                            onNotice("안전을 위해 입력을 건너뛰었습니다.")
                        }
                    }
                case .failure:
                    onNotice("페이지에 자동 입력하지 못했습니다.")
                }
            }
        }
    }
}

/// Settings and management sheet for site-specific credentials.
struct SiteCredentialManagementSheet: View {
    @ObservedObject var model: LoginBrowserModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.bkPalette) private var palette

    @State private var currentOrigin: String = ""
    @State private var selectedUsername: String = ""
    @State private var usernameInput: String = ""
    @State private var passwordInput: String = ""
    @State private var noticeMessage: String = ""
    @State private var savedOrigins: [String] = []

    @State private var showOverwriteAlert: Bool = false
    @State private var showDeleteAlert: Bool = false
    @State private var showRenameAlert: Bool = false
    @State private var targetOriginToDelete: String = ""
    @State private var targetUserToDelete: String = ""

    // Dedicated account edit state
    @State private var editingOrigin: String? = nil
    @State private var editingOriginalUser: String = ""

    // Password reveal state (per-item transient reveal with auto-hide and cancellation guards)
    @State private var revealedAccountKey: String? = nil
    @State private var revealedPasswordText: String? = nil
    @State private var autoHideWorkItem: DispatchWorkItem? = nil

    init(model: LoginBrowserModel) {
        self.model = model
    }

    private func refreshData() {
        savedOrigins = SiteCredentialStore.savedOrigins()
        if !currentOrigin.isEmpty {
            let accts = SiteCredentialStore.accounts(forOrigin: currentOrigin)
            if !accts.contains(selectedUsername) {
                selectedUsername = accts.first ?? ""
            }
        }
    }

    private func loadSelectedCredential() {
        clearRevealedPassword()
        guard !currentOrigin.isEmpty, !selectedUsername.isEmpty else {
            usernameInput = ""
            passwordInput = ""
            return
        }
        usernameInput = selectedUsername
        // Do not read Keychain on picker selection. Blank replacement field; retain prior password on explicit save if blank.
        passwordInput = ""
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("사이트별 로그인 계정 관리 (키체인 보관)")
                .font(.headline)
                .foregroundColor(palette.textColor)

            VStack(alignment: .leading, spacing: 4) {
                Text("• HTTP·HTTPS 사이트 주소(포트 포함)별로 계정을 macOS 키체인에 안전하게 저장합니다.")
                Text("• 지원되는 양식에서 사용자가 로그인/제출한 후 저장을 제안할 수 있으며, 사용자 동의 없이 임의로 저장하지 않습니다.")
                Text("• 현재 Mac 관리자는 선택한 계정의 비밀번호를 바로 확인하고 복사할 수 있으며, 10초 후 또는 화면 전환 시 자동 숨김 처리됩니다. 복사된 비밀번호는 60초 후 클립보드에서 자동으로 지워집니다.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Divider()

            if let targetOrigin = editingOrigin {
                VStack(alignment: .leading, spacing: 10) {
                    Text("계정 수정").font(.subheadline.bold())

                    HStack {
                        Text("사이트 주소:").font(.caption.bold())
                        Text(targetOrigin).font(.caption).foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("기존 아이디:").font(.caption.bold())
                        Text(editingOriginalUser).font(.caption).foregroundStyle(.secondary)
                    }

                    HStack(spacing: 8) {
                        TextField("아이디 또는 이메일", text: $usernameInput)
                            .textFieldStyle(.roundedBorder)
                        SecureField("비밀번호 (비워두면 기존 유지)", text: $passwordInput)
                            .textFieldStyle(.roundedBorder)

                        Button("저장") {
                            performEditSave()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("취소") {
                            cancelEditing()
                        }
                    }
                }
                .padding(10)
                .background(palette.surfaceColor)
                .cornerRadius(8)
            } else if !currentOrigin.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("현재 사이트: \(currentOrigin)").font(.subheadline.bold())

                    let currentAccounts = SiteCredentialStore.accounts(forOrigin: currentOrigin)
                    if !currentAccounts.isEmpty {
                        HStack {
                            Text("계정 선택:").font(.caption.bold())
                            Picker("계정 선택", selection: $selectedUsername) {
                                ForEach(currentAccounts, id: \.self) { acct in
                                    Text(acct).tag(acct)
                                }
                            }
                            .pickerStyle(.menu)
                            .onChange(of: selectedUsername) { _ in
                                loadSelectedCredential()
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("아이디 또는 이메일", text: $usernameInput)
                            .textFieldStyle(.roundedBorder)
                        SecureField("비밀번호 (변경 시 입력)", text: $passwordInput)
                            .textFieldStyle(.roundedBorder)

                        Button("저장/변경") {
                            let cleanUser = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            let existing = SiteCredentialStore.accounts(forOrigin: currentOrigin)
                            if existing.contains(cleanUser) && cleanUser == selectedUsername {
                                showOverwriteAlert = true
                            } else if existing.contains(cleanUser) {
                                showOverwriteAlert = true
                            } else {
                                performSave(replacing: false)
                            }
                        }
                        .disabled(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (passwordInput.isEmpty && !SiteCredentialStore.accounts(forOrigin: currentOrigin).contains(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines))))

                        let cleanNewName = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        let accountsForOrigin = SiteCredentialStore.accounts(forOrigin: currentOrigin)
                        Button("아이디 변경") {
                            showRenameAlert = true
                        }
                        .disabled(cleanNewName.isEmpty || selectedUsername.isEmpty || cleanNewName == selectedUsername || !accountsForOrigin.contains(selectedUsername) || accountsForOrigin.contains(cleanNewName))
                    }

                    if !currentAccounts.isEmpty {
                        HStack {
                            Button("현재 페이지에 지금 채우기") {
                                performAutofill(origin: currentOrigin, username: selectedUsername.isEmpty ? usernameInput : selectedUsername)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(selectedUsername.isEmpty && usernameInput.isEmpty)

                            Button("계정 삭제", role: .destructive) {
                                let userDel = selectedUsername.isEmpty ? usernameInput : selectedUsername
                                guard !userDel.isEmpty else { return }
                                targetOriginToDelete = currentOrigin
                                targetUserToDelete = userDel
                                showDeleteAlert = true
                            }
                        }
                    }
                }
                .padding(10)
                .background(palette.surfaceColor)
                .cornerRadius(8)
            } else {
                Text("HTTP·HTTPS 페이지가 열려 있을 때 현재 사이트 계정을 저장할 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !noticeMessage.isEmpty {
                Text(noticeMessage)
                    .font(.caption)
                    .foregroundColor(palette.accentColor)
            }

            Divider()

            Text("저장된 사이트 계정 목록 (\(savedOrigins.count)개 사이트)")
                .font(.subheadline.bold())

            if savedOrigins.isEmpty {
                Text("저장된 계정이 없습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(12)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(savedOrigins, id: \.self) { origin in
                            let accts = SiteCredentialStore.accounts(forOrigin: origin)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(origin).font(.caption.bold())
                                ForEach(accts, id: \.self) { acct in
                                    let rowKey = "\(origin)\0\(acct)"
                                    let isRevealed = (revealedAccountKey == rowKey && revealedPasswordText != nil)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack {
                                            Text("• \(acct)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                            Spacer()

                                            Button {
                                                if isRevealed {
                                                    clearRevealedPassword()
                                                } else {
                                                    requestRevealPassword(origin: origin, account: acct)
                                                }
                                            } label: {
                                                HStack(spacing: 3) {
                                                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                                                        .font(.caption2)
                                                    Text(isRevealed ? "숨기기" : "보기")
                                                        .font(.caption2)
                                                }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .accessibilityLabel(isRevealed ? "\(origin)의 \(acct) 비밀번호 숨기기" : "\(origin)의 \(acct) 비밀번호 보기")

                                            Button("수정") {
                                                clearRevealedPassword()
                                                startEditing(origin: origin, account: acct)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)

                                            Button(role: .destructive) {
                                                clearRevealedPassword()
                                                targetOriginToDelete = origin
                                                targetUserToDelete = acct
                                                showDeleteAlert = true
                                            } label: {
                                                Image(systemName: "trash").font(.caption2)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .accessibilityLabel("\(origin)의 \(acct) 삭제")
                                        }

                                        if isRevealed, let revealed = revealedPasswordText {
                                            HStack(spacing: 6) {
                                                Image(systemName: "key.fill")
                                                    .font(.caption2)
                                                    .foregroundColor(palette.accentColor)
                                                Text(revealed)
                                                    .font(.system(.caption2, design: .monospaced))
                                                    .foregroundColor(palette.textColor)
                                                    .textSelection(.disabled)
                                                Spacer()
                                                Button {
                                                    copyPasswordToPasteboard(revealed)
                                                } label: {
                                                    HStack(spacing: 3) {
                                                        Image(systemName: "doc.on.doc")
                                                            .font(.caption2)
                                                        Text("복사")
                                                            .font(.caption2)
                                                    }
                                                }
                                                .buttonStyle(.bordered)
                                                .controlSize(.mini)
                                                .accessibilityLabel("\(origin)의 \(acct) 비밀번호 복사")

                                                Text("10초 후 자동 숨김")
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                            }
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                            .background(palette.surfaceColor)
                                            .cornerRadius(4)
                                        }
                                    }
                                }
                            }
                            .padding(6)
                            .background(palette.surface2Color)
                            .cornerRadius(6)
                        }
                    }
                }
                .frame(minHeight: 150, maxHeight: .infinity)
            }

            HStack {
                Spacer()
                Button("닫기") {
                    clearRevealedPassword()
                    passwordInput = ""
                    cancelEditing()
                    dismiss()
                }
            }
        }
        .padding(18)
        .frame(minWidth: 520, idealWidth: 680, maxWidth: .infinity, minHeight: 520, idealHeight: 620, maxHeight: .infinity)
        .onAppear {
            let initialURL = model.popupCommittedURL ?? model.currentURL
            if let canon = SiteCredentialStore.canonicalOrigin(for: initialURL) {
                currentOrigin = canon
                let accts = SiteCredentialStore.accounts(forOrigin: canon)
                selectedUsername = accts.first ?? ""
                loadSelectedCredential()
            }
            refreshData()
        }
        .onDisappear {
            clearRevealedPassword()
            passwordInput = ""
            cancelEditing()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            dismissRevealedSecret()
        }
        .onChange(of: usernameInput) { _ in
            clearRevealedPassword()
        }
        .onChange(of: passwordInput) { _ in
            clearRevealedPassword()
        }
        .alert("계정 덮어쓰기 확인", isPresented: $showOverwriteAlert) {
            Button("덮어쓰기", role: .destructive) {
                performSave(replacing: true)
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("이미 존재하는 계정(\(usernameInput))입니다. 비밀번호를 새로 덮어쓰시겠습니까?")
        }
        .alert("계정 삭제 확인", isPresented: $showDeleteAlert) {
            Button("삭제", role: .destructive) {
                performDelete(origin: targetOriginToDelete, username: targetUserToDelete)
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("\(targetOriginToDelete) 사이트의 계정 '\(targetUserToDelete)'을(를) 삭제하시겠습니까?")
        }
        .alert("계정 아이디 변경 확인", isPresented: $showRenameAlert) {
            Button("변경", role: .destructive) {
                performRename()
            }
            Button("취소", role: .cancel) {}
        } message: {
            let cleanNew = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
            Text("기존 아이디 '\(selectedUsername)'을(를) 새 아이디 '\(cleanNew)'(으)로 변경하시겠습니까?")
        }
    }

    private func startEditing(origin: String, account: String) {
        editingOrigin = origin
        editingOriginalUser = account
        usernameInput = account
        passwordInput = ""
    }

    private func cancelEditing() {
        editingOrigin = nil
        editingOriginalUser = ""
        passwordInput = ""
        loadSelectedCredential()
    }

    private func performEditSave() {
        clearRevealedPassword()
        guard let origin = editingOrigin else { return }
        let cleanOld = editingOriginalUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanNew.isEmpty else {
            noticeMessage = "아이디를 입력해 주세요."
            return
        }

        let existingAccounts = SiteCredentialStore.accounts(forOrigin: origin)

        var passToSave = passwordInput
        if passToSave.isEmpty {
            guard let prior = SiteCredentialStore.read(origin: origin, username: cleanOld) else {
                noticeMessage = "기존 계정 정보를 읽지 못했습니다."
                return
            }
            passToSave = prior.password
        }
        guard !passToSave.isEmpty else {
            noticeMessage = "비밀번호를 확인할 수 없습니다."
            return
        }

        if cleanOld == cleanNew {
            if SiteCredentialStore.save(origin: origin, username: cleanNew, password: passToSave, replacing: true) {
                if origin == currentOrigin && selectedUsername == cleanOld {
                    selectedUsername = cleanNew
                }
                noticeMessage = "계정 정보를 수정했습니다."
                cancelEditing()
                refreshData()
            } else {
                noticeMessage = "계정 정보 수정에 실패했습니다."
            }
        } else {
            if existingAccounts.contains(cleanNew) {
                noticeMessage = "이미 존재하는 아이디입니다."
                return
            }
            if SiteCredentialStore.replace(origin: origin, oldUsername: cleanOld, username: cleanNew, password: passToSave) {
                if origin == currentOrigin && selectedUsername == cleanOld {
                    selectedUsername = cleanNew
                    usernameInput = cleanNew
                }
                noticeMessage = "계정 정보를 수정했습니다."
                cancelEditing()
                refreshData()
            } else {
                noticeMessage = "계정 정보 수정에 실패했습니다."
            }
        }
    }

    private func performRename() {
        clearRevealedPassword()
        let cleanOld = selectedUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOld.isEmpty, !cleanNew.isEmpty, cleanOld != cleanNew else {
            noticeMessage = "변경할 새 아이디를 올바르게 입력해 주세요."
            return
        }

        var passToSave = passwordInput
        if passToSave.isEmpty {
            guard let prior = SiteCredentialStore.read(origin: currentOrigin, username: cleanOld) else {
                noticeMessage = "기존 계정 정보를 읽을 수 없습니다."
                return
            }
            passToSave = prior.password
        }
        guard !passToSave.isEmpty else {
            noticeMessage = "비밀번호를 확인할 수 없습니다."
            return
        }

        if SiteCredentialStore.replace(origin: currentOrigin, oldUsername: cleanOld, username: cleanNew, password: passToSave) {
            selectedUsername = cleanNew
            usernameInput = cleanNew
            passwordInput = ""
            noticeMessage = "아이디를 성공적으로 변경했습니다."
            refreshData()
        } else {
            noticeMessage = "아이디 변경에 실패했습니다."
        }
    }

    private func performSave(replacing: Bool) {
        clearRevealedPassword()
        let cleanUser = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        var passToSave = passwordInput
        if passToSave.isEmpty {
            // Retain prior password only after explicit save
            if let prior = SiteCredentialStore.read(origin: currentOrigin, username: cleanUser) {
                passToSave = prior.password
            }
        }
        guard !passToSave.isEmpty else {
            noticeMessage = "비밀번호를 입력해 주세요."
            return
        }

        if SiteCredentialStore.save(origin: currentOrigin, username: cleanUser, password: passToSave, replacing: replacing) {
            selectedUsername = cleanUser
            passwordInput = ""
            noticeMessage = "키체인에 안전하게 저장했습니다."
            refreshData()
        } else {
            noticeMessage = "저장에 실패했습니다."
        }
    }

    private func performDelete(origin: String, username: String) {
        clearRevealedPassword()
        let status = SiteCredentialStore.delete(origin: origin, username: username)
        if status == errSecSuccess {
            if origin == currentOrigin && username == selectedUsername {
                usernameInput = ""
                passwordInput = ""
                selectedUsername = ""
            }
            refreshData()
            noticeMessage = "삭제했습니다."
        } else {
            noticeMessage = "삭제에 실패했습니다. (OSStatus \(status))"
        }
    }

    private func performAutofill(origin: String, username: String) {
        guard let wv = model.webView else {
            model.notice = "웹뷰를 찾을 수 없습니다."
            dismiss()
            return
        }

        let capturePopupCommittedURL = model.popupCommittedURL
        let captureGen = model.generation

        let isCurrent: () -> Bool = { [weak model, weak wv] in
            guard let m = model, let wv = wv, let app = m.appModel else { return false }
            guard m.popupCommittedURL == capturePopupCommittedURL else { return false }
            guard app.selectedTab == .browser, app.browser === m, m.webView === wv else { return false }
            guard m.generation == captureGen else { return false }
            return true
        }

        SiteAutofill.fill(
            in: wv,
            origin: origin,
            username: username,
            isCurrent: isCurrent
        ) { msg in
            model.notice = msg
        }
        dismiss()
    }

    private func dismissRevealedSecret() {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        revealedAccountKey = nil
        revealedPasswordText = nil
    }

    private func clearRevealedPassword() {
        dismissRevealedSecret()
    }

    private func checkCurrentConsoleUserIsAdmin() -> Bool {
        guard let adminGr = getgrnam("admin") else { return false }
        let adminGid = adminGr.pointee.gr_gid

        if getgid() == adminGid {
            return true
        }

        let groupCount = getgroups(0, nil)
        if groupCount > 0 {
            var groups = [gid_t](repeating: 0, count: Int(groupCount))
            let actualCount = getgroups(groupCount, &groups)
            if actualCount > 0 {
                for i in 0..<Int(actualCount) {
                    if groups[i] == adminGid {
                        return true
                    }
                }
            }
        }

        return false
    }

    private func requestRevealPassword(origin: String, account: String) {
        clearRevealedPassword()

        guard checkCurrentConsoleUserIsAdmin() else {
            noticeMessage = "관리자 권한이 있는 사용자만 비밀번호를 확인할 수 있습니다."
            return
        }

        guard let record = SiteCredentialStore.read(origin: origin, username: account) else {
            noticeMessage = "키체인에서 비밀번호를 읽지 못했습니다."
            return
        }

        let expectedKey = "\(origin)\0\(account)"
        revealedAccountKey = expectedKey
        revealedPasswordText = record.password
        noticeMessage = ""

        let workItem = DispatchWorkItem { [weak model] in
            _ = model
            if self.revealedAccountKey == expectedKey {
                self.clearRevealedPassword()
            }
        }
        autoHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: workItem)
    }

    private func copyPasswordToPasteboard(_ secret: String) {
        let item = NSPasteboardItem()
        let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

        guard item.setString(secret, forType: .string),
              item.setString("", forType: concealedType) else {
            noticeMessage = "클립보드 복사에 실패했습니다."
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)

        guard pasteboard.writeObjects([item]) else {
            noticeMessage = "클립보드 복사에 실패했습니다."
            return
        }

        let capturedCount = pasteboard.changeCount
        noticeMessage = "비밀번호를 클립보드에 복사했습니다. (60초 후 자동 비움)"

        DispatchQueue.main.asyncAfter(deadline: .now() + 60.0) {
            let currentPb = NSPasteboard.general
            if currentPb.changeCount == capturedCount {
                currentPb.clearContents()
            }
        }
    }
}
