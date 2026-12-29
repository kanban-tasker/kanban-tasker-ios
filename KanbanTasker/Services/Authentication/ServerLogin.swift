import Foundation

// Standalone validation is also exercised on platforms without an Apple SDK.
enum ServerLogin {
    static func validOrigin(_ origin: URL) -> Bool {
        guard let url = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/" else { return false }
        let canonicalHost = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        // Keep self-hosted sessions off the managed service domains.
        let managedDomains = ["kanbantasker.app", "johnsontech.co"]
        guard !canonicalHost.isEmpty, !managedDomains.contains(where: {
            canonicalHost == $0 || canonicalHost.hasSuffix("." + $0)
        }) else { return false }
        if url.scheme == "https" { return true }
        #if DEBUG
        return url.scheme == "http" && ["127.0.0.1", "localhost"].contains(host)
        #else
        return false
        #endif
    }

    static func ticket(from url: URL, state: String) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "boards-apple", parts.host == "auth", parts.port == nil,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/callback", let items = parts.queryItems, items.count == 2,
              items.first(where: { $0.name == "state" })?.value == state, !state.isEmpty,
              let value = items.first(where: { $0.name == "ticket" })?.value,
              (20...1900).contains(value.utf8.count),
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        return value
    }
}

enum ServerBillingPolicy {
    static func unmetered(enabled: Bool?, status: String?) -> Bool {
        enabled != true && status == "disabled"
    }

    static func consistent(enabled: Bool?, status: String?) -> Bool {
        unmetered(enabled: enabled, status: status) || (enabled != false && status != "disabled")
    }
}
