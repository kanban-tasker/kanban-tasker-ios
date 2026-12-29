import CryptoKit
import Foundation
import Security
#if os(macOS)
import AppKit
#endif

enum AccountAccessRecovery: Equatable, Sendable {
    case sessionExpired
    case environmentRestricted(EnvironmentAccessIssue)

    var customerMessage: String {
        switch self {
        case .sessionExpired:
            "Your session expired. Sign in again."
        case .environmentRestricted(let issue):
            issue.message
        }
    }

    func hasSameTerminalKind(as other: AccountAccessRecovery) -> Bool {
        switch (self, other) {
        case (.sessionExpired, .sessionExpired),
             (.environmentRestricted, .environmentRestricted):
            true
        default:
            false
        }
    }
}

typealias AuthSessionTerminationHandler = @MainActor @Sendable (AccountAccessRecovery) -> Void

@MainActor
protocol KanbanSessionStoring: AnyObject {
    func read(decoder: JSONDecoder) throws -> KanbanAuthSession?
    func write(_ session: KanbanAuthSession, encoder: JSONEncoder) throws
    func clear() throws
}

protocol AuthService: AnyObject {
    var isAuthenticated: Bool { get }
    var accountName: String { get }
    var currentUser: KanbanAuthUser? { get }
    var sessionGeneration: UInt64 { get }
    var hasVerifiedEmptySession: Bool { get }
    func signIn() async throws
    func signInWithMicrosoft() async throws
    func signInWithApple() async throws
    func signInWithGoogle() async throws
    func restoreStoredSession() async throws -> Bool
    func signOut() async
    func clearConfirmedDeletedSession(accountID: Int) throws
    func authenticationHeaders() async throws -> [String: String]
    func refreshAuthentication() async throws
    func recoverAuthenticationAfterUnauthorized() async throws
    func refreshUser() async throws -> KanbanAuthUser?
    func linkMicrosoftIdentity() async throws -> KanbanAuthUser
    func startAppleIdentityLink(returnURL: URL) async throws -> ProviderAuthorizeURL
    func linkGoogleIdentity() async throws -> KanbanAuthUser
    func reauthorizeIdentityUnlinkWithMicrosoft(_ identityId: Int) async throws -> IdentityReauthorizationGrant
    func startAppleIdentityUnlinkReauthorization(_ identityId: Int, returnURL: URL) async throws -> ProviderAuthorizeURL
    func reauthorizeIdentityUnlinkWithGoogle(_ identityId: Int) async throws -> IdentityReauthorizationGrant
    func unlinkIdentity(_ identityId: Int, reauthorizationGrant: String) async throws -> KanbanAuthUser
    func updateBillingContact(email: String) async throws -> KanbanAuthUser
    func requestAppleAuthorizationCodeForAccountDeletion() async throws -> String
    func setTerminalSessionHandler(_ handler: AuthSessionTerminationHandler?)
    func invalidateSession(for recovery: AccountAccessRecovery) async
}

extension AuthService {
    var hasVerifiedEmptySession: Bool { false }
    func clearConfirmedDeletedSession(accountID: Int) throws {
        throw AccountDeletionClientError.ownershipChanged
    }
    var currentUser: KanbanAuthUser? { nil }
    var sessionGeneration: UInt64 { 0 }
    func signInWithMicrosoft() async throws { try await signIn() }
    func signInWithApple() async throws { throw AuthError.appleUnavailable }
    func signInWithGoogle() async throws { throw AuthError.googleUnavailable }
    func restoreStoredSession() async throws -> Bool { isAuthenticated }
    func refreshAuthentication() async throws {}
    func recoverAuthenticationAfterUnauthorized() async throws { try await refreshAuthentication() }
    func refreshUser() async throws -> KanbanAuthUser? { nil }
    func linkMicrosoftIdentity() async throws -> KanbanAuthUser { throw AuthError.linkedIdentityUnavailable }
    func startAppleIdentityLink(returnURL: URL) async throws -> ProviderAuthorizeURL { throw AuthError.linkedIdentityUnavailable }
    func linkGoogleIdentity() async throws -> KanbanAuthUser { throw AuthError.linkedIdentityUnavailable }
    func reauthorizeIdentityUnlinkWithMicrosoft(_ identityId: Int) async throws -> IdentityReauthorizationGrant { throw AuthError.linkedIdentityUnavailable }
    func startAppleIdentityUnlinkReauthorization(_ identityId: Int, returnURL: URL) async throws -> ProviderAuthorizeURL { throw AuthError.linkedIdentityUnavailable }
    func reauthorizeIdentityUnlinkWithGoogle(_ identityId: Int) async throws -> IdentityReauthorizationGrant { throw AuthError.linkedIdentityUnavailable }
    func unlinkIdentity(_ identityId: Int, reauthorizationGrant: String) async throws -> KanbanAuthUser { throw AuthError.linkedIdentityUnavailable }
    func updateBillingContact(email: String) async throws -> KanbanAuthUser { throw AuthError.linkedIdentityUnavailable }
    func requestAppleAuthorizationCodeForAccountDeletion() async throws -> String { throw AuthError.appleUnavailable }
    func setTerminalSessionHandler(_ handler: AuthSessionTerminationHandler?) {}
    func invalidateSession(for recovery: AccountAccessRecovery) async {}
}

final class LocalDevAuthService: AuthService {
    private let userName: String
    private var terminalSessionHandler: AuthSessionTerminationHandler?

    init(userName: String) {
        self.userName = userName
    }

    var isAuthenticated: Bool { true }
    var accountName: String { userName }

    func signIn() async throws {}
    func signInWithMicrosoft() async throws {}
    func signOut() async {}

    func setTerminalSessionHandler(_ handler: AuthSessionTerminationHandler?) {
        terminalSessionHandler = handler
    }

    func invalidateSession(for recovery: AccountAccessRecovery) async {
        terminalSessionHandler?(recovery)
    }

    func authenticationHeaders() async throws -> [String: String] {
        ["X-Kanban-Dev-User": userName]
    }
}

enum AuthError: LocalizedError, Sendable {
    case msalNotLinked
    case microsoftSetupFailed(String)
    case appleUnavailable
    case googleUnavailable
    case missingAccount
    case missingPresentationContext
    case missingIdentityToken
    case missingAuthorizationCode
    case invalidAppleCredential
    case linkedIdentityUnavailable
    case sessionUnavailable
    case authenticatedRequestUnavailable
    case environmentAccessDenied(EnvironmentAccessIssue)
    case keychainFailure(String)

    var errorDescription: String? {
        switch self {
        case .msalNotLinked:
            "Microsoft sign-in is unavailable because the MSAL package is not linked."
        case .googleUnavailable:
            "Google sign-in is not configured for this build."
        case .microsoftSetupFailed(let detail):
            "Microsoft sign-in setup needs attention: \(detail)"
        case .appleUnavailable:
            "Apple sign-in is unavailable on this device."
        case .missingAccount:
            "No Microsoft account is signed in."
        case .missingPresentationContext:
            "Unable to find a window for sign-in."
        case .missingIdentityToken:
            "Apple did not return an identity token."
        case .missingAuthorizationCode:
            "The sign-in provider did not return an authorization code."
        case .invalidAppleCredential:
            "Apple sign-in returned an invalid credential."
        case .linkedIdentityUnavailable:
            "Linked sign-in methods are unavailable for this authentication mode."
        case .sessionUnavailable:
            "Your Kanban session has expired. Sign in again."
        case .authenticatedRequestUnavailable:
            "Kanban could not load your account right now. Try again."
        case .environmentAccessDenied(let issue):
            issue.message
        case .keychainFailure(let detail):
            "Kanban could not save your sign-in securely: \(detail)"
        }
    }
}

// Session metadata belongs to Kanban's own requests, never the provider SDKs.
nonisolated final class KanbanSessionPlatform: NSObject, URLSessionTaskDelegate {
    static let header = "X-Kanban-Platform"
    #if os(macOS)
    static let value = "macos"
    #else
    static let value = "ios"
    #endif

    // Swift 6.4 crashes generating the Objective-C bridge for the async redirect delegate.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(Self.redirectedRequest(request, originalURL: task.originalRequest?.url))
    }

    // Reject the whole redirect. A 307 or 308 can also replay credentials in the POST body.
    static func redirectedRequest(_ request: URLRequest, originalURL: URL?) -> URLRequest? {
        guard let originalURL, let destination = request.url,
              let scheme = originalURL.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = originalURL.host?.lowercased(),
              destination.scheme?.lowercased() == scheme,
              destination.host?.lowercased() == host,
              destination.user == nil, destination.password == nil else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        guard (destination.port ?? defaultPort) == (originalURL.port ?? defaultPort) else { return nil }
        return request
    }
}

enum KanbanSessionEndpoint: String {
    case server = "api/v1/auth/session/exchange-code"
    case microsoft = "api/v1/auth/microsoft/exchange"
    case apple = "api/v1/auth/apple/native"
    case googleChallenge = "api/v1/auth/google/challenge"
    case google = "api/v1/auth/google/exchange"
    case refresh = "api/v1/auth/session/refresh"
}

@MainActor
final class KanbanSessionAuthService: AuthService {
    // Avoid synthesized isolated teardown on early iOS 26 runtimes (swift#88036).
    // Sign-out and token invalidation remain explicit, never deinit side effects.
    nonisolated deinit {}

    private let configuration: AppConfiguration
    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let keychain: any KanbanSessionStoring
    private var authSession: KanbanAuthSession?
    private var refreshTask: Task<Void, any Error>?
    private var refreshTaskGeneration: UInt64?
    private(set) var sessionGeneration: UInt64 = 0
    private var lastTerminalGeneration: UInt64?
    private var microsoftProvider: MicrosoftProviderTokenSource?
    private var appleProvider: AppleProviderTokenSource?
    private var googleProvider: GoogleProviderTokenSource?
    private var terminalSessionHandler: AuthSessionTerminationHandler?
    private var lastTerminalRecovery: AccountAccessRecovery?
    private var storedSessionReadFailed = false

    init(
        configuration: AppConfiguration,
        session: URLSession = .shared,
        sessionStore: (any KanbanSessionStoring)? = nil
    ) {
        self.configuration = configuration
        self.session = session
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFallback
        keychain = sessionStore ?? KeychainSessionStore(
            service: "KanbanTasker.KanbanSession",
            account: AppConfiguration.independent ? configuration.apiBaseURL.absoluteString : (configuration.apiBaseURL.host ?? "default")
        )
        do {
            authSession = try keychain.read(decoder: decoder)
            if authSession != nil {
                logAuthDiagnostics("Loaded stored Kanban session.")
            }
        } catch {
            authSession = nil
            storedSessionReadFailed = true
            logAuthDiagnostics("Stored Kanban session could not be loaded: \(Self.safeSessionStoreDetail(error)).")
        }
        let options = configuration.signInOptions
        if options.allows(.apple) { appleProvider = AppleProviderTokenSource() }
        if options.allows(.google) {
            googleProvider = GoogleProviderTokenSource(
                clientId: configuration.googleClientId,
                serverClientId: configuration.googleServerClientId
            )
        }
    }

    var isAuthenticated: Bool {
        guard let authSession else { return false }
        return authSession.refreshTokenExpiresAt > Date().addingTimeInterval(60)
    }

    var accountName: String {
        authSession?.user.preferredEmail ?? "Kanban account"
    }

    var currentUser: KanbanAuthUser? {
        authSession?.user
    }

    var hasVerifiedEmptySession: Bool { authSession == nil && !storedSessionReadFailed }

    func signIn() async throws {
        try await signInWithMicrosoft()
    }

    func signInWithServer(_ open: (URL) async throws -> URL) async throws {
        guard configuration.signInOptions == .oidc, ServerLogin.validOrigin(configuration.apiBaseURL)
        else { throw URLError(.badURL) }
        let generation = beginSignIn()
        func encode(_ value: Data) -> String {
            value.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        func random() throws -> String {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess
            else { throw URLError(.cannotCreateFile) }
            return encode(Data(bytes))
        }
        let state = try random()
        let verifier = try random()
        let challenge = encode(Data(SHA256.hash(data: Data(verifier.utf8))))
        let url = configuration.apiBaseURL.appendingPathComponent("signin/native")
            .appending(queryItems: [.init(name: "platform", value: "ios"), .init(name: "state", value: state),
                                    .init(name: "challenge", value: challenge)])
        let callback = try await open(url)
        try ensureCurrentGeneration(generation)
        guard let ticket = ServerLogin.ticket(from: callback, state: state) else { throw URLError(.badServerResponse) }
        let body = ["clientKind": "ios", "deviceName": Self.deviceName, "code": "native.\(ticket).\(verifier)"]
        let result: KanbanAuthSession = try await sendAuth(.server, body: body)
        try ensureCurrentGeneration(generation)
        try store(result)
        advanceSessionGeneration()
    }

    func signInWithMicrosoft() async throws {
        let microsoftProvider = try microsoftTokenSource()
        let generation = beginSignIn()
        logAuthDiagnostics("Starting Microsoft sign-in exchange.")
        let accessToken = try await microsoftProvider.acquireAccessToken(
            scopes: configuration.microsoftScopes,
            prompt: .selectAccount
        )
        try ensureCurrentGeneration(generation)
        let request = AuthSessionRequest(deviceName: Self.deviceName)
        do {
            let session: KanbanAuthSession = try await sendAuth(
                .microsoft,
                body: request,
                headers: ["Authorization": "Bearer \(accessToken)"]
            )
            try ensureCurrentGeneration(generation)
            try store(session)
            advanceSessionGeneration()
        } catch {
            try ensureCurrentGeneration(generation)
            try await rethrowingEnvironmentAccessError(error)
        }
    }

    func signInWithApple() async throws {
        guard let appleProvider else { throw AuthError.appleUnavailable }
        let generation = beginSignIn()
        let nonce = Self.randomNonceString()
        logAuthDiagnostics("Starting Apple sign-in.")
        let credential = try await appleProvider.signIn(nonceHash: Self.sha256Base64URL(nonce))
        try ensureCurrentGeneration(generation)
        logAuthDiagnostics("Apple credential received; exchanging with Kanban.")
        let identityToken = try credential.identityTokenString()
        let request = AppleNativeAuthRequest(
            identityToken: identityToken,
            authorizationCode: credential.authorizationCodeString(),
            nonce: nonce,
            deviceName: Self.deviceName
        )
        do {
            let session: KanbanAuthSession = try await sendAuth(.apple, body: request)
            try ensureCurrentGeneration(generation)
            try store(session)
            advanceSessionGeneration()
        } catch {
            try ensureCurrentGeneration(generation)
            try await rethrowingEnvironmentAccessError(error)
        }
    }

    func requestAppleAuthorizationCodeForAccountDeletion() async throws -> String {
        guard let appleProvider else { throw AuthError.appleUnavailable }
        let generation = sessionGeneration
        let nonce = Self.randomNonceString()
        logAuthDiagnostics("Requesting Apple authorization code for account deletion.")
        let credential = try await appleProvider.signIn(nonceHash: Self.sha256Base64URL(nonce))
        try ensureCurrentGeneration(generation)
        guard let authorizationCode = credential.authorizationCodeString()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !authorizationCode.isEmpty
        else {
            throw AuthError.missingAuthorizationCode
        }
        return authorizationCode
    }

    func restoreStoredSession() async throws -> Bool {
        if authSession == nil {
            do {
                authSession = try keychain.read(decoder: decoder)
            } catch {
                authSession = nil
                logAuthDiagnostics("Stored Kanban session could not be loaded: \(Self.safeSessionStoreDetail(error)).")
                try? keychain.clear()
                return false
            }
        }

        guard let current = authSession else {
            return false
        }
        let generation = sessionGeneration

        if current.refreshTokenExpiresAt <= Date().addingTimeInterval(60) {
            logAuthDiagnostics("Stored Kanban refresh session is expired; clearing it.")
            await invalidateSession(for: .sessionExpired)
            throw AuthError.sessionUnavailable
        }

        if current.accessTokenExpiresAt > Date().addingTimeInterval(60) {
            logAuthDiagnostics("Stored Kanban access session is fresh.")
            return true
        }

        do {
            logAuthDiagnostics("Stored Kanban access session is stale; refreshing.")
            try await refreshSession()
            try ensureCurrentGeneration(generation)
            return true
        } catch {
            guard generation == sessionGeneration ||
                    (authSession == nil && lastTerminalGeneration == generation) else { throw CancellationError() }
            if error is CancellationError { throw error }
            if let issue = Self.environmentAccessIssue(from: error) {
                logAuthDiagnostics("Stored Kanban session was rejected by the environment access policy; clearing it.")
                await invalidateSession(for: .environmentRestricted(issue))
                throw AuthError.environmentAccessDenied(issue)
            }
            if Self.isExpiredSessionError(error) {
                logAuthDiagnostics("Stored Kanban refresh session was rejected; clearing it.")
                await invalidateSession(for: .sessionExpired)
                throw AuthError.sessionUnavailable
            }

            logAuthDiagnostics("Stored Kanban refresh failed but refresh token is still within its lifetime: \(APIError.userFacingMessage(for: error)).")
            return true
        }
    }

    func clearConfirmedDeletedSession(accountID: Int) throws {
        guard authSession?.user.id == accountID else { throw AccountDeletionClientError.ownershipChanged }
        try keychain.clear()
        advanceSessionGeneration()
        authSession = nil
        storedSessionReadFailed = false
    }

    func signOut() async {
        let refreshToken = authSession?.refreshToken
        advanceSessionGeneration()
        let generation = sessionGeneration
        if authSession != nil || lastTerminalRecovery == nil {
            try? keychain.clear()
        }
        authSession = nil
        if let refreshToken {
            try? await sendAuthNoResponse("api/v1/auth/session/logout", method: "POST", body: AuthLogoutRequest(refreshToken: refreshToken))
        }
        guard generation == sessionGeneration else { return }
        await microsoftProvider?.signOut()
        guard generation == sessionGeneration else { return }
        googleProvider?.signOut()
    }

    func setTerminalSessionHandler(_ handler: AuthSessionTerminationHandler?) {
        terminalSessionHandler = handler
    }

    func invalidateSession(for recovery: AccountAccessRecovery) async {
        if authSession == nil,
           let lastTerminalRecovery,
           lastTerminalRecovery.hasSameTerminalKind(as: recovery) {
            return
        }
        lastTerminalGeneration = sessionGeneration
        advanceSessionGeneration()
        authSession = nil
        do {
            try keychain.clear()
        } catch {
            logAuthDiagnostics(
                "Kanban session storage could not be cleared immediately; its persistent invalidation marker will prevent reuse."
            )
        }
        lastTerminalRecovery = recovery
        switch recovery {
        case .sessionExpired:
            logAuthDiagnostics("Kanban session invalidated because it expired.")
        case .environmentRestricted(let issue):
            logRestrictedEnvironmentDiagnostics(
                APIRestrictedEnvironmentDiagnosticMetadata.resolve(
                    host: configuration.apiBaseURL.host,
                    statusCode: issue.statusCode,
                    code: issue.code,
                    traceId: issue.traceId
                )
            )
        }
        terminalSessionHandler?(recovery)
    }

    func authenticationHeaders() async throws -> [String: String] {
        try await refreshAuthentication()
        guard let token = authSession?.accessToken else { throw AuthError.sessionUnavailable }
        return ["Authorization": "Bearer \(token)"]
    }

    func refreshAuthentication() async throws {
        guard let current = authSession else { throw AuthError.sessionUnavailable }
        if current.accessTokenExpiresAt > Date().addingTimeInterval(60) { return }
        try await refreshSession()
    }

    func recoverAuthenticationAfterUnauthorized() async throws {
        let generation = sessionGeneration
        do {
            try await refreshSession(force: true)
        } catch {
            guard Self.isExpiredSessionError(error) else { throw error }
            guard generation == sessionGeneration ||
                    (authSession == nil && lastTerminalGeneration == generation) else { throw CancellationError() }
            await invalidateSession(for: .sessionExpired)
            throw AuthError.sessionUnavailable
        }
    }

    func refreshUser() async throws -> KanbanAuthUser? {
        let user: KanbanAuthUser = try await send("api/v1/auth/me")
        if var current = authSession {
            current.user = user
            try store(current)
        }
        return user
    }

    func linkMicrosoftIdentity() async throws -> KanbanAuthUser {
        let generation = sessionGeneration
        let microsoftProvider = try microsoftTokenSource()
        let accessToken = try await microsoftProvider.acquireAccessToken(scopes: configuration.microsoftScopes, prompt: .selectAccount)
        try ensureCurrentGeneration(generation)
        let user: KanbanAuthUser = try await send(
            "api/v1/auth/identities/microsoft/link",
            method: "POST",
            body: MicrosoftIdentityLinkRequest(accessToken: accessToken)
        )
        try updateStoredUser(user)
        return user
    }

    func startAppleIdentityLink(returnURL: URL) async throws -> ProviderAuthorizeURL {
        try await send(
            "api/v1/auth/identities/apple/link",
            method: "POST",
            body: ProviderConnectRequest(returnUrl: returnURL.absoluteString)
        )
    }

    func linkGoogleIdentity() async throws -> KanbanAuthUser {
        guard let googleProvider else { throw AuthError.googleUnavailable }
        let generation = sessionGeneration
        let challenge: GoogleChallenge = try await send(
            "api/v1/auth/identities/google/link/challenge",
            method: "POST",
            body: GoogleChallengeRequest(purpose: "link", deviceName: Self.deviceName)
        )
        let authorizationCode = try await googleProvider.acquireServerAuthorizationCode()
        try ensureCurrentGeneration(generation)
        let response: IdentityLinkResponse = try await send(
            "api/v1/auth/identities/google/link",
            method: "POST",
            body: GoogleCredentialRequest(
                challengeHandle: challenge.handle,
                authorizationCode: authorizationCode,
                deviceName: Self.deviceName
            )
        )
        try updateStoredUser(response.user)
        return response.user
    }

    func signInWithGoogle() async throws {
        guard let googleProvider else { throw AuthError.googleUnavailable }
        let generation = beginSignIn()
        let challenge: GoogleChallenge = try await sendAuth(
            .googleChallenge,
            body: GoogleChallengeRequest(purpose: "login", deviceName: Self.deviceName)
        )
        try ensureCurrentGeneration(generation)
        let authorizationCode = try await googleProvider.acquireServerAuthorizationCode()
        try ensureCurrentGeneration(generation)
        do {
            let session: KanbanAuthSession = try await sendAuth(
                .google,
                body: GoogleCredentialRequest(
                    challengeHandle: challenge.handle,
                    authorizationCode: authorizationCode,
                    deviceName: Self.deviceName
                )
            )
            try ensureCurrentGeneration(generation)
            try store(session)
            advanceSessionGeneration()
        } catch {
            try ensureCurrentGeneration(generation)
            try await rethrowingEnvironmentAccessError(error)
        }
    }

    func reauthorizeIdentityUnlinkWithMicrosoft(_ identityId: Int) async throws -> IdentityReauthorizationGrant {
        let generation = sessionGeneration
        let microsoftProvider = try microsoftTokenSource()
        let accessToken = try await microsoftProvider.acquireAccessToken(scopes: configuration.microsoftScopes, prompt: .selectAccount)
        try ensureCurrentGeneration(generation)
        return try await send(
            "api/v1/auth/identities/\(identityId)/unlink/reauthorization/microsoft",
            method: "POST",
            body: IdentityReauthorizationRequest(accessToken: accessToken, deviceName: Self.deviceName)
        )
    }

    func startAppleIdentityUnlinkReauthorization(_ identityId: Int, returnURL: URL) async throws -> ProviderAuthorizeURL {
        try await send(
            "api/v1/auth/identities/\(identityId)/unlink/reauthorization/apple",
            method: "POST",
            body: ProviderConnectRequest(returnUrl: returnURL.absoluteString)
        )
    }

    func reauthorizeIdentityUnlinkWithGoogle(_ identityId: Int) async throws -> IdentityReauthorizationGrant {
        let generation = sessionGeneration
        guard let googleProvider else { throw AuthError.googleUnavailable }
        let challenge: GoogleChallenge = try await send(
            "api/v1/auth/identities/\(identityId)/unlink/reauthorization/google/challenge",
            method: "POST",
            body: GoogleChallengeRequest(
                purpose: "identity_reauthorization",
                deviceName: Self.deviceName,
                targetIdentityId: identityId
            )
        )
        let authorizationCode = try await googleProvider.acquireServerAuthorizationCode()
        try ensureCurrentGeneration(generation)
        return try await send(
            "api/v1/auth/identities/\(identityId)/unlink/reauthorization/google",
            method: "POST",
            body: GoogleCredentialRequest(
                challengeHandle: challenge.handle,
                authorizationCode: authorizationCode,
                deviceName: Self.deviceName
            )
        )
    }

    func unlinkIdentity(_ identityId: Int, reauthorizationGrant: String) async throws -> KanbanAuthUser {
        let replacement: KanbanAuthSession = try await send(
            "api/v1/auth/identities/\(identityId)/unlink",
            method: "POST",
            body: IdentityUnlinkRequest(reauthorizationGrant: reauthorizationGrant, deviceName: Self.deviceName)
        )
        try store(replacement)
        advanceSessionGeneration()
        return replacement.user
    }

    func updateBillingContact(email: String) async throws -> KanbanAuthUser {
        let user: KanbanAuthUser = try await send(
            "api/v1/auth/billing-contact",
            method: "PATCH",
            body: BillingContactUpdateRequest(email: email)
        )
        try updateStoredUser(user)
        return user
    }

    private func refreshSession(force: Bool = false) async throws {
        guard let current = authSession else { throw AuthError.sessionUnavailable }
        if !force, current.accessTokenExpiresAt > Date().addingTimeInterval(60) {
            return
        }
        guard current.refreshTokenExpiresAt > Date().addingTimeInterval(60) else {
            await invalidateSession(for: .sessionExpired)
            throw AuthError.sessionUnavailable
        }
        if let refreshTask {
            try await awaitRefreshTask(refreshTask, generation: sessionGeneration)
            return
        }

        let refreshToken = current.refreshToken
        let generation = sessionGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { throw AuthError.sessionUnavailable }
            let refreshed: KanbanAuthSession = try await self.sendAuth(
                .refresh,
                body: AuthRefreshRequest(refreshToken: refreshToken, deviceName: Self.deviceName)
            )
            try self.ensureCurrentGeneration(generation)
            try self.store(refreshed)
        }
        refreshTask = task
        refreshTaskGeneration = generation
        defer {
            if refreshTaskGeneration == generation {
                refreshTask = nil
                refreshTaskGeneration = nil
            }
        }
        try await awaitRefreshTask(task, generation: generation)
    }

    private func awaitRefreshTask(_ task: Task<Void, any Error>, generation: UInt64) async throws {
        do {
            try await task.value
            try ensureCurrentGeneration(generation)
        } catch {
            guard generation == sessionGeneration ||
                    (authSession == nil && lastTerminalGeneration == generation) else { throw CancellationError() }
            if let issue = Self.environmentAccessIssue(from: error) {
                await invalidateSession(for: .environmentRestricted(issue))
                throw AuthError.environmentAccessDenied(issue)
            }
            // Only a rejected/expired refresh session is terminal. Gateway and
            // connection failures retain the stored session for a later retry.
            if Self.isExpiredSessionError(error) {
                await invalidateSession(for: .sessionExpired)
                throw AuthError.sessionUnavailable
            }
            throw error
        }
    }

    private func updateStoredUser(_ user: KanbanAuthUser) throws {
        guard var current = authSession else { return }
        current.user = user
        try store(current)
    }

    private func store(_ session: KanbanAuthSession) throws {
        try keychain.write(session, encoder: encoder)
        authSession = session
        lastTerminalRecovery = nil
        lastTerminalGeneration = nil
        logAuthDiagnostics("Stored Kanban session in Keychain.")
    }

    private func send<T: Decodable>(_ path: String, method: String = "GET", body: (any Encodable)? = nil) async throws -> T {
        let generation = sessionGeneration
        try await refreshAuthentication()
        try ensureCurrentGeneration(generation)
        let token = authSession?.accessToken ?? ""
        do {
            let request = try makeRequest(path, method: method, body: body, headers: ["Authorization": "Bearer \(token)"])
            let result: T = try await performAuth(request, path: path)
            try ensureCurrentGeneration(generation)
            return result
        } catch {
            try ensureCurrentGeneration(generation)
            try await rethrowingEnvironmentAccessError(error)
        }
    }

    private func beginSignIn() -> UInt64 {
        advanceSessionGeneration()
        lastTerminalRecovery = nil
        lastTerminalGeneration = nil
        return sessionGeneration
    }

    private func advanceSessionGeneration() {
        sessionGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskGeneration = nil
    }

    private func ensureCurrentGeneration(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw CancellationError() }
    }

    func sessionRequest(_ endpoint: KanbanSessionEndpoint, body: any Encodable, headers: [String: String] = [:]) throws -> URLRequest {
        var request = try makeRequest(endpoint.rawValue, method: "POST", body: body, headers: headers)
        request.setValue(KanbanSessionPlatform.value, forHTTPHeaderField: KanbanSessionPlatform.header)
        return request
    }

    private func sendAuth<T: Decodable>(_ endpoint: KanbanSessionEndpoint, body: any Encodable, headers: [String: String] = [:]) async throws -> T {
        let request = try sessionRequest(endpoint, body: body, headers: headers)
        return try await performAuth(request, path: endpoint.rawValue)
    }

    private func performAuth<T: Decodable>(_ request: URLRequest, path: String) async throws -> T {
        let method = request.httpMethod ?? "GET"
        logAuthDiagnostics("Sending \(method) \(path).")
        let (data, response) = try await session.data(for: request, delegate: KanbanSessionPlatform())
        try validate(response: response, data: data, path: path)
        logAuthDiagnostics("Succeeded \(method) \(path).")
        return try decoder.decode(T.self, from: data)
    }

    private func sendAuthNoResponse(_ path: String, method: String, body: (any Encodable)? = nil, headers: [String: String] = [:]) async throws {
        let request = try makeRequest(path, method: method, body: body, headers: headers)
        let (data, response) = try await session.data(for: request, delegate: KanbanSessionPlatform())
        try validate(response: response, data: data, path: path)
    }

    private func makeRequest(_ path: String, method: String, body: (any Encodable)? = nil, headers: [String: String] = [:]) throws -> URLRequest {
        var baseString = configuration.apiBaseURL.absoluteString
        while baseString.hasSuffix("/") { baseString.removeLast() }
        guard let url = URL(string: "\(baseString)/\(path)") else { throw APIError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let body {
            request.httpBody = try encoder.encode(AnyEncodableAuth(body))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func validate(response: URLResponse, data: Data, path: String) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard !(200..<300).contains(http.statusCode) else { return }
        let rawBody = String(data: data, encoding: .utf8)
        if let problem = try? decoder.decode(APIProblemDetails.self, from: data), problem.hasProblemContent {
            logAuthFailure(status: http.statusCode, path: path, detail: problem.cleanDetail, traceId: problem.traceId, rawBody: rawBody)
            throw APIError.requestFailed(
                http.statusCode,
                cleanAuthErrorDetail(problem.cleanDetail, path: path, statusCode: http.statusCode),
                traceId: problem.traceId,
                rawBody: rawBody,
                path: path
            )
        }
        if let backendError = try? decoder.decode(APIBackendErrorDetails.self, from: data), backendError.hasContent {
            logAuthFailure(status: http.statusCode, path: path, detail: backendError.cleanDetail, traceId: nil, rawBody: rawBody)
            throw APIError.requestFailed(
                http.statusCode,
                cleanAuthErrorDetail(backendError.cleanDetail, path: path, statusCode: http.statusCode),
                rawBody: rawBody,
                path: path
            )
        }
        logAuthFailure(status: http.statusCode, path: path, detail: rawBody ?? "", traceId: nil, rawBody: rawBody)
        throw APIError.requestFailed(
            http.statusCode,
            cleanAuthErrorDetail(rawBody ?? "", path: path, statusCode: http.statusCode),
            rawBody: rawBody,
            path: path
        )
    }

    private func microsoftTokenSource() throws -> MicrosoftProviderTokenSource {
        guard configuration.signInOptions.allows(.microsoft) else {
            throw AuthError.microsoftSetupFailed("Microsoft sign-in is disabled for this installation.")
        }
        if let microsoftProvider {
            return microsoftProvider
        }
        let provider = try MicrosoftProviderTokenSource(configuration: configuration)
        microsoftProvider = provider
        return provider
    }

    private func cleanAuthErrorDetail(_ detail: String, path: String, statusCode: Int) -> String {
        // The actual HTTP response owns classification, not text or the body's status.
        if APIError.isGatewayAvailabilityStatus(statusCode) {
            return APIError.backendUnavailableMessage
        }
        return Self.cleanedAuthErrorDetail(detail, path: path)
    }

    static func cleanedAuthErrorDetail(_ detail: String, path: String) -> String {
        let sanitized = APIError.sanitizeMessage(detail)
        if sanitized == APIError.backendUnavailableMessage {
            return "Kanban is temporarily unavailable. Check your connection and try again."
        }
        if path == "api/v1/auth/apple/native" {
            return "Apple sign-in could not be verified. Try again."
        }
        if path.contains("/auth/microsoft") || path.contains("auth/microsoft") {
            return sanitized.isEmpty ? "Microsoft sign-in could not be verified. Try again." : sanitized
        }
        return sanitized.isEmpty ? "The request could not be completed." : sanitized
    }

    private func logAuthDiagnostics(_ message: String) {
        #if DEBUG
        let host = configuration.apiBaseURL.host ?? configuration.apiBaseURL.absoluteString
        print("[AuthDiagnostics] host=\(host) \(message)")
        #endif
    }

    private static func isExpiredSessionError(_ error: any Error) -> Bool {
        if case AuthError.sessionUnavailable = error {
            return true
        }
        if let apiError = error as? APIError, apiError.statusCode == 401 {
            return true
        }
        return false
    }

    private static func environmentAccessIssue(from error: any Error) -> EnvironmentAccessIssue? {
        if case AuthError.environmentAccessDenied(let issue) = error {
            return issue
        }
        return (error as? APIError)?.environmentAccessIssue
    }

    private func rethrowingEnvironmentAccessError(_ error: any Error) async throws -> Never {
        guard let issue = Self.environmentAccessIssue(from: error) else {
            throw error
        }
        await invalidateSession(for: .environmentRestricted(issue))
        throw AuthError.environmentAccessDenied(issue)
    }

    private static func safeSessionStoreDetail(_ error: any Error) -> String {
        if let keychainError = error as? KeychainSessionStoreError {
            return keychainError.errorDescription ?? "Keychain operation failed."
        }
        return APIError.sanitizeMessage(error.localizedDescription)
    }

    private func logAuthFailure(status: Int, path: String, detail: String, traceId: String?, rawBody: String?) {
        #if DEBUG
        let host = configuration.apiBaseURL.host ?? configuration.apiBaseURL.absoluteString
        if let rawBody,
           let data = rawBody.data(using: .utf8),
           let problem = try? decoder.decode(APIProblemDetails.self, from: data),
           let diagnostic = APIRestrictedEnvironmentDiagnosticMetadata.resolve(
               host: host,
               statusCode: status,
               code: problem.code,
               traceId: problem.traceId ?? traceId
           ) {
            logRestrictedEnvironmentDiagnostics(diagnostic)
            return
        }
        let cleanDetail = APIError.sanitizeMessage(detail)
        var parts = [
            "host=\(host)",
            "status=\(status)",
            "path=\(path)",
            "detail=\(cleanDetail)"
        ]
        if let traceId, !traceId.isEmpty {
            parts.append("traceId=\(traceId)")
        }
        if let rawBody, !rawBody.isEmpty {
            parts.append("debugBody=\(APIError.redactedDebugBody(rawBody))")
        }
        print("[AuthDiagnostics] " + parts.joined(separator: " "))
        #endif
    }

    private func logRestrictedEnvironmentDiagnostics(
        _ metadata: APIRestrictedEnvironmentDiagnosticMetadata?
    ) {
        #if DEBUG
        guard let metadata else {
            logAuthDiagnostics("Kanban session was invalidated by the environment access policy.")
            return
        }
        let trace = metadata.traceId.map { " traceId=\($0)" } ?? ""
        print(
            "[AuthDiagnostics] request failed host=\(metadata.host) status=\(metadata.statusCode) code=\(metadata.code)\(trace)"
        )
        #endif
    }

    private static var deviceName: String {
        #if os(iOS)
        "iPhone"
        #elseif os(macOS)
        "Mac"
        #else
        "Apple device"
        #endif
    }

    static func sha256Base64URL(_ input: String) -> String {
        let inputData = Data(input.utf8)
        let hashedData = SHA256.hash(data: inputData)
        return Data(hashedData)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomNonceString(length: Int = 32) -> String {
        precondition(length > 0)
        let charset = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        var result = ""
        var remainingLength = length
        while remainingLength > 0 {
            var randoms = [UInt8](repeating: 0, count: 16)
            let status = SecRandomCopyBytes(kSecRandomDefault, randoms.count, &randoms)
            if status != errSecSuccess { continue }
            randoms.forEach { random in
                if remainingLength == 0 { return }
                if random < UInt8(charset.count) {
                    result.append(charset[Int(random)])
                    remainingLength -= 1
                }
            }
        }
        return result
    }
}

private enum KeychainSessionStoreError: LocalizedError {
    case unexpectedStatus(operation: String, status: OSStatus)

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let operation, let status):
            "\(operation) failed with status \(status)."
        }
    }
}

private final class KeychainSessionStore: KanbanSessionStoring {
    // Avoid synthesized isolated teardown on early iOS 26 runtimes (swift#88036).
    // Releasing a store must not clear the persisted account session.
    nonisolated deinit {}

    private let service: String
    private let account: String
    private let defaults: UserDefaults
    private let invalidationMarkerKey: String

    init(
        service: String,
        account: String,
        defaults: UserDefaults = .standard
    ) {
        self.service = service
        self.account = account
        self.defaults = defaults
        invalidationMarkerKey = "KanbanTasker.KanbanSessionInvalidated.\(service).\(account)"
    }

    func read(decoder: JSONDecoder) throws -> KanbanAuthSession? {
        if defaults.bool(forKey: invalidationMarkerKey) {
            // A prior terminal invalidation may have been unable to delete the
            // Keychain item. Never reload that token; opportunistically retry
            // the deletion while keeping the marker if it still fails.
            try? clear()
            return nil
        }
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw KeychainSessionStoreError.unexpectedStatus(operation: "Keychain read", status: status)
        }
        guard let data = item as? Data else { return nil }
        return try decoder.decode(KanbanAuthSession.self, from: data)
    }

    func write(_ session: KanbanAuthSession, encoder: JSONEncoder) throws {
        let data = try encoder.encode(session)
        var query = baseQuery()
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        switch status {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(query as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainSessionStoreError.unexpectedStatus(operation: "Keychain add", status: addStatus)
            }
        default:
            throw KeychainSessionStoreError.unexpectedStatus(operation: "Keychain update", status: status)
        }
        defaults.removeObject(forKey: invalidationMarkerKey)
    }

    func clear() throws {
        // Set the marker first. If Keychain deletion fails, the next process
        // still refuses to restore the rejected session.
        defaults.set(true, forKey: invalidationMarkerKey)
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainSessionStoreError.unexpectedStatus(operation: "Keychain delete", status: status)
        }
        defaults.removeObject(forKey: invalidationMarkerKey)
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

private struct AnyEncodableAuth: Encodable {
    private let encodeClosure: (Encoder) throws -> Void

    init(_ value: any Encodable) {
        encodeClosure = value.encode(to:)
    }

    func encode(to encoder: Encoder) throws {
        try encodeClosure(encoder)
    }
}

enum MicrosoftAuthenticationErrorPolicy {
    // Public MSAL contract: MSALErrorDomain / MSALErrorUserCanceled.
    nonisolated static func isCancellation(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "MSALErrorDomain" && nsError.code == -50005
    }
}

#if canImport(MSAL) && (canImport(UIKit) || canImport(AppKit))
import MSAL
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@MainActor
private final class MicrosoftProviderTokenSource {
    enum Prompt: Equatable {
        case selectAccount
    }

    private let application: MSALPublicClientApplication

    init(configuration: AppConfiguration) throws {
        let clientId = configuration.microsoftClientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientId.isEmpty else {
            throw AuthError.microsoftSetupFailed("The Microsoft client ID is missing.")
        }
        guard !Self.isPlaceholderIdentifier(clientId) else {
            throw AuthError.microsoftSetupFailed("Set MS_CLIENT_ID to the mobile Entra app client ID.")
        }
        guard !configuration.microsoftScopes.isEmpty else {
            throw AuthError.microsoftSetupFailed("Set MS_SCOPES to the Kanban API access scope for your Entra app.")
        }
        guard !configuration.microsoftScopes.contains(where: Self.containsPlaceholderIdentifier) else {
            throw AuthError.microsoftSetupFailed("Set MS_SCOPES to the Kanban API access scope for your Entra app.")
        }
        guard let authorityURL = URL(string: configuration.microsoftAuthorityURL) else {
            throw AuthError.microsoftSetupFailed("The Microsoft authority URL is invalid.")
        }
        guard let redirectURL = URL(string: configuration.microsoftRedirectURI), let redirectScheme = redirectURL.scheme else {
            throw AuthError.microsoftSetupFailed("The Microsoft redirect URI is invalid.")
        }
        guard Self.registeredURLSchemes().contains(redirectScheme.lowercased()) else {
            throw AuthError.microsoftSetupFailed("The Microsoft redirect URI scheme is not registered in Info.plist.")
        }
        let authority: MSALAuthority
        do {
            authority = try MSALAuthority(url: authorityURL)
        } catch {
            throw Self.microsoftSetupError(error, fallback: "The Microsoft authority URL is invalid.")
        }
        let config = MSALPublicClientApplicationConfig(
            clientId: clientId,
            redirectUri: configuration.microsoftRedirectURI,
            authority: authority
        )
        if AppConfiguration.independent, let bundleID = Bundle.main.bundleIdentifier {
            config.cacheConfig.keychainSharingGroup = bundleID
        }
        MSALGlobalConfig.brokerAvailability = .none
        do {
            application = try MSALPublicClientApplication(configuration: config)
        } catch {
            throw Self.microsoftSetupError(error, fallback: "Microsoft sign-in could not be configured.")
        }
    }

    func acquireAccessToken(scopes: [String], prompt: Prompt?) async throws -> String {
        let controller = try Self.presentationController()
        let webParameters = MSALWebviewParameters(authPresentationViewController: controller)
        let parameters = MSALInteractiveTokenParameters(scopes: scopes, webviewParameters: webParameters)
        if prompt == .selectAccount {
            parameters.promptType = .selectAccount
        }
        do {
            let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MSALResult, any Error>) in
                application.acquireToken(with: parameters) { result, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let result {
                        continuation.resume(returning: result)
                    } else {
                        continuation.resume(throwing: AuthError.missingAccount)
                    }
                }
            }
            return result.accessToken
        } catch {
            if MicrosoftAuthenticationErrorPolicy.isCancellation(error) {
                throw CancellationError()
            }
            throw Self.microsoftSetupError(error, fallback: "Microsoft sign-in could not be completed.")
        }
    }

    func signOut() async {
        for account in (try? application.allAccounts()) ?? [] {
            try? application.remove(account)
        }
    }

    #if canImport(UIKit)
    private static func presentationController() throws -> UIViewController {
        guard
            let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
            let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController
        else {
            throw AuthError.missingPresentationContext
        }
        var controller = root
        while let presented = controller.presentedViewController {
            controller = presented
        }
        return controller
    }
    #elseif canImport(AppKit)
    private static func presentationController() throws -> NSViewController {
        let window = NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.isVisible && !$0.isMiniaturized })
        guard let controller = window?.contentViewController else {
            throw AuthError.missingPresentationContext
        }
        return controller
    }
    #endif

    private static func isPlaceholderIdentifier(_ value: String) -> Bool {
        value == "00000000-0000-0000-0000-000000000000"
    }

    private static func containsPlaceholderIdentifier(_ value: String) -> Bool {
        value.contains("00000000-0000-0000-0000-000000000000")
    }

    private static func registeredURLSchemes() -> Set<String> {
        guard let urlTypes = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] else {
            return []
        }
        return Set(urlTypes.flatMap { type in
            (type["CFBundleURLSchemes"] as? [String]) ?? []
        }.map { $0.lowercased() })
    }

    private static func microsoftSetupError(_ error: any Error, fallback: String) -> AuthError {
        let nsError = error as NSError
        let safeDetail = Self.safeMicrosoftErrorDetail(nsError, fallback: fallback)
        #if DEBUG
        print("[AuthDiagnostics] microsoft error domain=\(nsError.domain) code=\(nsError.code) detail=\(safeDetail)")
        #endif
        return .microsoftSetupFailed(safeDetail)
    }

    private static func safeMicrosoftErrorDetail(_ error: NSError, fallback: String) -> String {
        let candidateKeys = [
            "MSALErrorDescriptionKey",
            "MSALInternalErrorCodeKey",
            NSLocalizedDescriptionKey,
            NSDebugDescriptionErrorKey
        ]
        let details = candidateKeys.compactMap { key -> String? in
            guard let value = error.userInfo[key] else { return nil }
            let text = "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        let joined = details.joined(separator: " ")
        if !joined.isEmpty, !joined.localizedCaseInsensitiveContains("operation couldn") {
            return APIError.sanitizeMessage(joined)
        }
        if error.domain.localizedCaseInsensitiveContains("MSAL"), error.code == -50000 {
            return "MSAL reported an internal setup error. Confirm the mobile Entra client ID, redirect URI, URL scheme, and keychain settings."
        }
        return fallback
    }
}
#else
@MainActor
private final class MicrosoftProviderTokenSource {
    enum Prompt: Equatable {
        case selectAccount
    }

    init(configuration: AppConfiguration) throws {
        throw AuthError.msalNotLinked
    }

    func acquireAccessToken(scopes: [String], prompt: Prompt?) async throws -> String {
        throw AuthError.msalNotLinked
    }

    func signOut() async {}
}
#endif

#if canImport(AuthenticationServices)
import AuthenticationServices

@MainActor
private final class AppleProviderTokenSource: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var continuation: CheckedContinuation<ASAuthorizationAppleIDCredential, any Error>?

    func signIn(nonceHash: String) async throws -> ASAuthorizationAppleIDCredential {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let provider = ASAuthorizationAppleIDProvider()
            let request = provider.createRequest()
            request.requestedScopes = [.fullName, .email]
            request.nonce = nonceHash
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            controller.performRequests()
        }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
            continuation?.resume(throwing: AuthError.invalidAppleCredential)
            continuation = nil
            return
        }
        continuation?.resume(returning: credential)
        continuation = nil
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        #if os(iOS)
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        if let scene {
            return scene.windows.first { $0.isKeyWindow }
                ?? scene.windows.first
                ?? UIWindow(windowScene: scene)
        }
        preconditionFailure("Apple sign-in requires an active window scene.")
        #else
        NSApplication.shared.keyWindow ?? ASPresentationAnchor()
        #endif
    }
}

private extension ASAuthorizationAppleIDCredential {
    func identityTokenString() throws -> String {
        guard let identityToken, let token = String(data: identityToken, encoding: .utf8) else {
            throw AuthError.missingIdentityToken
        }
        return token
    }

    func authorizationCodeString() -> String? {
        guard let authorizationCode else { return nil }
        return String(data: authorizationCode, encoding: .utf8)
    }
}
#else
@MainActor
private final class AppleProviderTokenSource {
    func signIn(nonceHash: String) async throws -> Never {
        throw AuthError.appleUnavailable
    }
}
#endif
