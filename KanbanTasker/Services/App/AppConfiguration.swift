import Foundation

enum AuthMode: String, CaseIterable, Identifiable {
    case localDevelopment
    case microsoft
    case apple
    case google

    var id: String { rawValue }
}

enum BillingMode: String, CaseIterable, Identifiable {
    case disabled
    case storekitLocal
    case appleBackend

    var id: String { rawValue }

    init?(configurationValue value: String) {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines) {
        case Self.disabled.rawValue:
            self = .disabled
        case Self.storekitLocal.rawValue:
            self = .storekitLocal
        case Self.appleBackend.rawValue, "backendVerifiedApple", "backendApple":
            self = .appleBackend
        default:
            return nil
        }
    }
}

struct BillingConfiguration: Equatable {
    static let defaultSubscriptionProductIds = [
        "com.johnsontech.kanbantasker.personal.monthly"
    ]

    static let defaultCreditProductIds = [
        "com.johnsontech.kanbantasker.ai_credits_500",
        "com.johnsontech.kanbantasker.ai_credits_1500"
    ]

    static var defaultProductIds: [String] {
        defaultSubscriptionProductIds
    }

    var isEnabled: Bool
    var mode: BillingMode
    var entitlementId: String
    var subscriptionProductIds: [String]
    var creditProductIds: [String]

    var productIds: [String] {
        subscriptionProductIds + creditProductIds
    }

    static var disabled: BillingConfiguration {
        BillingConfiguration(
            isEnabled: false,
            mode: .disabled,
            entitlementId: "cloud_pro",
            subscriptionProductIds: defaultSubscriptionProductIds,
            creditProductIds: defaultCreditProductIds
        )
    }
}

struct AppConfiguration: Equatable {
    nonisolated static var independent: Bool {
        // Provider choice never changes the build's installation or purchase authority.
        #if BOARDS_COMMUNITY
        return true
        #else
        return Bundle.main.object(forInfoDictionaryKey: "SERVER_SIGN_IN") as? String == "YES"
        #endif
    }

    var apiBaseURL: URL
    var authMode: AuthMode
    var localDevUser: String
    var microsoftClientId: String
    var microsoftAuthorityURL: String
    var microsoftRedirectURI: String
    var microsoftScopes: [String]
    var googleSignInEnabled: Bool = false
    var googleClientId: String = ""
    var googleServerClientId: String = ""
    var localDevAuthEnabled: Bool
    var billing: BillingConfiguration
    var appStoreAppId: String? = nil

    static var bundledLocalDevAuthEnabled: Bool {
        !independent && boolValue(Bundle.main.infoDictionary?["LOCAL_DEV_AUTH_ENABLED"]) == true
    }

    static var current: AppConfiguration {
        let info = Bundle.main.infoDictionary ?? [:]
        let user = UserDefaults.standard.string(forKey: Keys.localDevUser)
            ?? (info["LOCAL_DEV_USER"] as? String)
            ?? "local-dev@kanbantasker.dev"
        let localDevAuthEnabled = bundledLocalDevAuthEnabled
        let baseURL = Self.resolvedAPIBaseURL(
            savedBaseURL: UserDefaults.standard.string(forKey: Keys.apiBaseURL),
            bundledBaseURL: info["API_BASE_URL"] as? String,
            localDevAuthEnabled: localDevAuthEnabled
        )
        #if DEBUG
        let defaultMode: AuthMode = localDevAuthEnabled ? .localDevelopment : .microsoft
        #else
        let defaultMode: AuthMode = .microsoft
        #endif
        let savedMode = UserDefaults.standard.string(forKey: Keys.authMode).flatMap(AuthMode.init(rawValue:))
        let authMode = Self.resolvedAuthMode(
            savedMode: savedMode,
            defaultMode: defaultMode,
            localDevAuthEnabled: localDevAuthEnabled
        )
        let scopes = ((info["MS_SCOPES"] as? String) ?? "api://00000000-0000-0000-0000-000000000000/access_as_user")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let billingEnabled = independent || Self.boolValue(info["BILLING_ENABLED"]) == true
        let billingMode = BillingMode(configurationValue: (info["BILLING_MODE"] as? String) ?? "")
            ?? (billingEnabled ? .storekitLocal : .disabled)
        let legacyBillingProductIds = Self.listValue(info["BILLING_PRODUCT_IDS"])
        let billingSubscriptionProductIds = Self.listValue(info["BILLING_SUBSCRIPTION_PRODUCT_IDS"])
        let billingCreditProductIds = Self.listValue(info["BILLING_CREDIT_PRODUCT_IDS"])
        let billing = independent ? BillingConfiguration(
            isEnabled: true, mode: .appleBackend, entitlementId: "",
            subscriptionProductIds: [], creditProductIds: []
        ) : BillingConfiguration(
            isEnabled: billingEnabled,
            mode: billingEnabled ? billingMode : .disabled,
            entitlementId: ((info["BILLING_ENTITLEMENT_ID"] as? String) ?? "cloud_pro").trimmingCharacters(in: .whitespacesAndNewlines),
            subscriptionProductIds: billingSubscriptionProductIds.isEmpty
                ? (legacyBillingProductIds.isEmpty ? BillingConfiguration.defaultSubscriptionProductIds : legacyBillingProductIds)
                : billingSubscriptionProductIds,
            creditProductIds: billingCreditProductIds.isEmpty ? BillingConfiguration.defaultCreditProductIds : billingCreditProductIds
        )

        let configuration = AppConfiguration(
            apiBaseURL: independent ? independentAPIURL(info["API_BASE_URL"]) :
                URL(string: baseURL) ?? URL(string: "http://localhost:5002")!,
            authMode: authMode,
            localDevUser: user,
            microsoftClientId: (info["MS_CLIENT_ID"] as? String) ?? "00000000-0000-0000-0000-000000000000",
            microsoftAuthorityURL: (info["MS_AUTHORITY_URL"] as? String) ?? "https://login.microsoftonline.com/common",
            microsoftRedirectURI: (info["MS_REDIRECT_URI"] as? String) ?? (independent ? "" : "msauth.johnsontech.KanbanTasker://auth"),
            microsoftScopes: scopes,
            googleSignInEnabled: Self.boolValue(info["GOOGLE_SIGN_IN_ENABLED"]) ?? false,
            googleClientId: (info["GIDClientID"] as? String) ?? "",
            googleServerClientId: (info["GIDServerClientID"] as? String) ?? "",
            localDevAuthEnabled: localDevAuthEnabled,
            billing: billing,
            appStoreAppId: independent ? nil : Self.optionalString(info["APP_STORE_APP_ID"])
        )
        #if DEBUG
        return AppStoreScreenshotConfigurationOverride.applyingIfRequested(to: configuration)
        #else
        return configuration
        #endif
    }

    static func independentAPIURL(_ value: Any?) -> URL {
        guard let raw = optionalString(value), let url = URL(string: raw),
              ServerLogin.validOrigin(url) else { return URL(string: "https://boards.example.invalid")! }
        return url
    }

    enum SignInOptions: Equatable {
        case oidc
        case providers(Set<AuthMode>)
        case unavailable

        func allows(_ mode: AuthMode) -> Bool {
            if case .providers(let available) = self { return available.contains(mode) }
            return false
        }
    }

    var signInOptions: SignInOptions {
        signInOptions(info: Bundle.main.infoDictionary ?? [:], independent: Self.independent)
    }

    func signInOptions(info: [String: Any], independent: Bool) -> SignInOptions {
        if !independent {
            return .providers(googleSignInEnabled ? [.microsoft, .apple, .google] : [.microsoft, .apple])
        }
        guard ServerLogin.validOrigin(apiBaseURL) else { return .unavailable }
        switch (Self.optionalString(info["AUTHENTICATION_MODE"]) ?? "oidc").lowercased() {
        case "oidc": return .oidc
        case "providers": break
        default: return .unavailable
        }

        // Validate every enabled registration before launching any SDK. A partial or
        // stale configuration must not silently redirect to a different login method.
        guard let identifier = Self.optionalString(info["CFBundleIdentifier"]),
              identifier.lowercased() != "org.example.boards.community",
              !identifier.lowercased().hasPrefix("com.johnsontech."),
              !identifier.lowercased().hasPrefix("johnsontech."),
              apiBaseURL.host?.lowercased() != "boards.example.invalid" else { return .unavailable }
        let types = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
        var providers: Set<AuthMode> = []
        if Self.boolValue(info["MICROSOFT_SIGN_IN_ENABLED"]) == true {
            let placeholder = "00000000-0000-0000-0000-000000000000"
            guard UUID(uuidString: microsoftClientId) != nil, microsoftClientId != placeholder,
                  let authority = URLComponents(string: microsoftAuthorityURL),
                  authority.scheme == "https", authority.host == "login.microsoftonline.com",
                  authority.port == nil, authority.user == nil, authority.password == nil,
                  authority.query == nil, authority.fragment == nil, authority.path.count > 1,
                  microsoftRedirectURI == "msauth.\(identifier)://auth",
                  schemes.contains("msauth.\(identifier)"), !microsoftScopes.isEmpty,
                  microsoftScopes.allSatisfy({ !$0.contains(placeholder) && !$0.contains("$(") })
            else { return .unavailable }
            providers.insert(.microsoft)
        }
        if googleSignInEnabled {
            let suffix = ".apps.googleusercontent.com"
            func validID(_ value: String) -> Bool {
                let label = value.dropLast(suffix.count)
                return value.hasSuffix(suffix) && !label.isEmpty &&
                    label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
            guard validID(googleClientId), validID(googleServerClientId),
                  googleClientId != googleServerClientId,
                  schemes.contains(googleClientId.split(separator: ".").reversed().joined(separator: "."))
            else { return .unavailable }
            providers.insert(.google)
        }
        if Self.boolValue(info["APPLE_SIGN_IN_ENABLED"]) == true {
            providers.insert(.apple)
        }
        return providers.isEmpty ? .unavailable : .providers(providers)
    }

    func save() {
        UserDefaults.standard.set(apiBaseURL.absoluteString, forKey: Keys.apiBaseURL)
        let modeToSave = Self.resolvedAuthMode(
            savedMode: authMode,
            defaultMode: .microsoft,
            localDevAuthEnabled: localDevAuthEnabled
        )
        UserDefaults.standard.set(modeToSave.rawValue, forKey: Keys.authMode)
        UserDefaults.standard.set(localDevUser, forKey: Keys.localDevUser)
    }

    private enum Keys {
        static let apiBaseURL = "apiBaseURL"
        static let authMode = "authMode"
        static let localDevUser = "localDevUser"
    }

    static func boolValue(_ value: Any?) -> Bool? {
        if let value = value as? Bool {
            return value
        }
        if let value = value as? String {
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "enabled":
                return true
            case "0", "false", "no", "disabled":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    static func listValue(_ value: Any?) -> [String] {
        if let values = value as? [String] {
            return values
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return ((value as? String) ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func optionalString(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }

    static func resolvedAuthMode(savedMode: AuthMode?, defaultMode: AuthMode, localDevAuthEnabled: Bool) -> AuthMode {
        let candidate = savedMode ?? defaultMode
        if candidate == .localDevelopment, !localDevAuthEnabled {
            return .microsoft
        }
        return candidate
    }

    static func resolvedAPIBaseURL(
        savedBaseURL: String?,
        bundledBaseURL: String?,
        localDevAuthEnabled: Bool
    ) -> String {
        let fallback = bundledBaseURL ?? "http://localhost:5002"
        // Hosted configurations (including Staging and Release) must remain
        // bound to the environment selected by their xcconfig. The app uses
        // one bundle identifier across configurations, so honoring a URL saved
        // by an earlier local build can otherwise redirect a hosted build to a
        // stale development, staging, localhost, or tunnel endpoint.
        guard localDevAuthEnabled else {
            return fallback
        }
        guard let savedBaseURL, !savedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fallback
        }
        return savedBaseURL
    }

    static func isLoopbackURL(_ value: String) -> Bool {
        guard let host = URL(string: value)?.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

}
