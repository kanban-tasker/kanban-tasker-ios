import XCTest
@testable import KanbanTasker

@MainActor
final class AuthServiceTests: XCTestCase {
    func testIndependentProviderSelectionFollowsRegistrationNotBilling() {
        var config = authTestConfiguration()
        let identifier = "org.operator.boards"
        config.microsoftClientId = "467605f9-0019-4982-b7bd-8fd4d8d80a91"
        config.microsoftRedirectURI = "msauth.org.operator.boards://auth"
        config.googleClientId = "123-app.apps.googleusercontent.com"
        config.googleServerClientId = "123-web.apps.googleusercontent.com"
        let callbacks = ["msauth.org.operator.boards", "com.googleusercontent.apps.123-app"]
        var info: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundleURLTypes": [["CFBundleURLSchemes": callbacks]]
        ]
        XCTAssertEqual(config.signInOptions(info: info, independent: true), .oidc)
        info["AUTHENTICATION_MODE"] = "providers"
        XCTAssertEqual(config.signInOptions(info: info, independent: true), .unavailable)
        for mask in 1...7 {
            info["MICROSOFT_SIGN_IN_ENABLED"] = mask & 1 != 0
            info["APPLE_SIGN_IN_ENABLED"] = mask & 2 != 0
            config.googleSignInEnabled = mask & 4 != 0
            var expected = Set<AuthMode>()
            if mask & 1 != 0 { expected.insert(.microsoft) }
            if mask & 2 != 0 { expected.insert(.apple) }
            if mask & 4 != 0 { expected.insert(.google) }
            for enabled in [false, true] {
                config.billing.isEnabled = enabled
                XCTAssertEqual(config.signInOptions(info: info, independent: true), .providers(expected))
            }
        }
        info["AUTHENTICATION_MODE"] = "oidc"
        XCTAssertEqual(config.signInOptions(info: info, independent: true), .oidc)
        info["AUTHENTICATION_MODE"] = "typo"
        XCTAssertEqual(config.signInOptions(info: info, independent: true), .unavailable)
        XCTAssertEqual(config.signInOptions(info: info, independent: false), .providers([.microsoft, .apple, .google]))
        config.googleSignInEnabled = false
        XCTAssertEqual(config.signInOptions(info: info, independent: false), .providers([.microsoft, .apple]))
    }

    func testIndependentRegistrationsRejectMismatchesAndReservedDestinations() {
        var config = authTestConfiguration()
        let info: [String: Any] = [
            "AUTHENTICATION_MODE": "providers", "CFBundleIdentifier": "org.operator.boards",
            "CFBundleURLTypes": [["CFBundleURLSchemes": ["msauth.org.operator.boards"]]],
            "MICROSOFT_SIGN_IN_ENABLED": true
        ]
        config.microsoftClientId = "467605f9-0019-4982-b7bd-8fd4d8d80a91"
        XCTAssertEqual(config.signInOptions(info: info, independent: true), .unavailable)
        config.microsoftRedirectURI = "msauth.org.operator.boards://auth"
        XCTAssertEqual(config.signInOptions(info: info, independent: true), .providers([.microsoft]))
        config.microsoftAuthorityURL = "https://login.microsoftonline.com@other.invalid/common"
        XCTAssertEqual(config.signInOptions(info: info, independent: true), .unavailable)
        config.microsoftAuthorityURL = "https://login.microsoftonline.com/common"
        config.googleSignInEnabled = true
        config.googleClientId = "123-app.apps.googleusercontent.com"
        config.googleServerClientId = "123-web.apps.googleusercontent.com"
        XCTAssertEqual(config.signInOptions(info: info, independent: true), .unavailable)
        for reserved in ["com.johnsontech.kanbantasker", "org.example.boards.community"] {
            let apple: [String: Any] = ["AUTHENTICATION_MODE": "providers", "CFBundleIdentifier": reserved,
                                        "APPLE_SIGN_IN_ENABLED": true]
            config.googleSignInEnabled = false
            XCTAssertEqual(config.signInOptions(info: apple, independent: true), .unavailable)
        }
        for host in ["api.kanbantasker.app", "api-staging.kanbantasker.app.", "api.kanbantasker.app:443",
                     "Cloud.KanbanTasker.App.", "billing.johnsontech.co"] {
            XCTAssertEqual(AppConfiguration.independentAPIURL("https://" + host).host, "boards.example.invalid")
        }
    }

    func testOnlyIndependentLoginRejectsManagedOrigins() throws {
        var config = authTestConfiguration()
        config.googleSignInEnabled = false
        config.apiBaseURL = try XCTUnwrap(URL(string: "https://api-staging.kanbantasker.app"))
        let provider: [String: Any] = [
            "CFBundleIdentifier": "org.operator.boards", "AUTHENTICATION_MODE": "providers",
            "APPLE_SIGN_IN_ENABLED": true
        ]
        XCTAssertEqual(config.signInOptions(info: [:], independent: true), .unavailable)
        XCTAssertEqual(config.signInOptions(info: provider, independent: true), .unavailable)
        XCTAssertEqual(config.signInOptions(info: provider, independent: false), .providers([.microsoft, .apple]))

        config.apiBaseURL = try XCTUnwrap(URL(string: "https://mykanbantasker.app"))
        XCTAssertEqual(config.signInOptions(info: [:], independent: true), .oidc)
        XCTAssertEqual(config.signInOptions(info: provider, independent: true), .providers([.apple]))
    }

    func testInstalledCommunityProfileMatchesItsManifestAndCannotSell() throws {
        try XCTSkipUnless(AppConfiguration.independent)
        let config = AppConfiguration.current
        XCTAssertNil(config.appStoreAppId)
        XCTAssertTrue(config.billing.isEnabled)
        XCTAssertEqual(config.billing.mode, .appleBackend)
        XCTAssertTrue(config.billing.productIds.isEmpty)
        XCTAssertFalse(config.localDevAuthEnabled)
        let info = Bundle.main.infoDictionary ?? [:]
        if (info["AUTHENTICATION_MODE"] as? String)?.lowercased() == "providers" {
            var expected = Set<AuthMode>()
            if AppConfiguration.boolValue(info["MICROSOFT_SIGN_IN_ENABLED"]) == true { expected.insert(.microsoft) }
            if AppConfiguration.boolValue(info["APPLE_SIGN_IN_ENABLED"]) == true { expected.insert(.apple) }
            if AppConfiguration.boolValue(info["GOOGLE_SIGN_IN_ENABLED"]) == true { expected.insert(.google) }
            XCTAssertFalse(expected.isEmpty)
            XCTAssertEqual(config.signInOptions, .providers(expected))
        } else {
            XCTAssertEqual(config.signInOptions, .oidc)
        }
    }

    func testLocalDevelopmentAuthModeIsIgnoredWhenDisabled() {
        XCTAssertEqual(
            AppConfiguration.resolvedAuthMode(
                savedMode: .localDevelopment,
                defaultMode: .localDevelopment,
                localDevAuthEnabled: false
            ),
            .microsoft
        )
        XCTAssertEqual(
            AppConfiguration.resolvedAuthMode(
                savedMode: .localDevelopment,
                defaultMode: .microsoft,
                localDevAuthEnabled: true
            ),
            .localDevelopment
        )
    }

    func testMissingLocalDevFlagDoesNotEnableLocalDevelopment() {
        XCTAssertNil(AppConfiguration.boolValue(nil))
        XCTAssertNil(AppConfiguration.boolValue("$(LOCAL_DEV_AUTH_ENABLED)"))
        XCTAssertEqual(
            AppConfiguration.resolvedAuthMode(
                savedMode: .localDevelopment,
                defaultMode: .microsoft,
                localDevAuthEnabled: AppConfiguration.boolValue(nil) ?? false
            ),
            .microsoft
        )
    }

    func testOptionalStringTrimsBlankAndBuildPlaceholders() {
        XCTAssertNil(AppConfiguration.optionalString(nil))
        XCTAssertNil(AppConfiguration.optionalString(""))
        XCTAssertNil(AppConfiguration.optionalString("   "))
        XCTAssertNil(AppConfiguration.optionalString("$(APP_STORE_APP_ID)"))
        XCTAssertEqual(AppConfiguration.optionalString(" 123456789 "), "123456789")
    }

    func testHostedConfigurationAlwaysUsesBundledAPIBaseURL() {
        XCTAssertEqual(
            AppConfiguration.resolvedAPIBaseURL(
                savedBaseURL: "http://localhost:5002",
                bundledBaseURL: "https://kanban.example.test",
                localDevAuthEnabled: false
            ),
            "https://kanban.example.test"
        )
        XCTAssertEqual(
            AppConfiguration.resolvedAPIBaseURL(
                savedBaseURL: "http://127.0.0.1:5002",
                bundledBaseURL: "https://kanban.example.test",
                localDevAuthEnabled: false
            ),
            "https://kanban.example.test"
        )
        XCTAssertEqual(
            AppConfiguration.resolvedAPIBaseURL(
                savedBaseURL: "https://example.ngrok.invalid",
                bundledBaseURL: "https://kanban.example.test",
                localDevAuthEnabled: false
            ),
            "https://kanban.example.test"
        )
    }

    func testLocalDevelopmentConfigurationMayUseSavedAPIBaseURL() {
        XCTAssertEqual(
            AppConfiguration.resolvedAPIBaseURL(
                savedBaseURL: "http://127.0.0.1:5002",
                bundledBaseURL: "https://kanban.example.test",
                localDevAuthEnabled: true
            ),
            "http://127.0.0.1:5002"
        )
        XCTAssertEqual(
            AppConfiguration.resolvedAPIBaseURL(
                savedBaseURL: "https://example.ngrok.invalid",
                bundledBaseURL: "https://kanban.example.test",
                localDevAuthEnabled: true
            ),
            "https://example.ngrok.invalid"
        )
    }

    func testOnlyManagedBuildHandlesItsOwnBillingPortalReturnWhileWidgetsWorkInBothEditions() {
        let scheme = WidgetLinkScheme.app
        XCTAssertEqual(
            AppDeepLink(url: URL(string: "\(scheme)://billing/portal/return")!),
            AppConfiguration.independent ? nil : .billingPortalReturn
        )
        let otherScheme = AppConfiguration.independent ? "kanbantasker" : "boards-apple"
        XCTAssertNil(AppDeepLink(url: URL(string: "\(otherScheme)://billing/portal/return")!))
        XCTAssertEqual(
            AppDeepLink(url: URL(string: "\(scheme)://widget/today")!),
            .widgetToday
        )
        XCTAssertEqual(
            AppDeepLink(url: URL(string: "\(scheme)://widget/task/42?workspaceId=7")!),
            .widgetTask(taskId: 42, workspaceId: 7)
        )
        XCTAssertEqual(
            AppDeepLink(url: URL(string: "\(scheme)://widget/task/42")!),
            .widgetTask(taskId: 42, workspaceId: nil)
        )
        XCTAssertNil(AppDeepLink(url: URL(string: "\(scheme)://auth/apple-link")!))
        XCTAssertNil(AppDeepLink(url: URL(string: "https://billing.example.test")!))
    }

    func testAppleNonceHashUsesBase64URLSHA256Bytes() {
        let hash = KanbanSessionAuthService.sha256Base64URL("test")

        XCTAssertEqual(hash, "n4bQgYhMfWWaL-qgxVrQFaO_TxsrC4Is0V1sFbDwCgg")
        XCTAssertFalse(hash.contains("+"))
        XCTAssertFalse(hash.contains("/"))
        XCTAssertFalse(hash.contains("="))
    }

    func testAppleNativeRequestSendsRawNonce() throws {
        let rawNonce = "raw-nonce-123"
        let hashedNonce = KanbanSessionAuthService.sha256Base64URL(rawNonce)
        let request = AppleNativeAuthRequest(
            identityToken: "identity-token",
            authorizationCode: "auth-code",
            nonce: rawNonce,
            deviceName: "iPhone"
        )

        let data = try JSONEncoder().encode(request)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(payload["nonce"] as? String, rawNonce)
        XCTAssertNotEqual(payload["nonce"] as? String, hashedNonce)
        XCTAssertEqual(payload["identityToken"] as? String, "identity-token")
        XCTAssertEqual(payload["authorizationCode"] as? String, "auth-code")
        XCTAssertEqual(payload["clientKind"] as? String, "ios")
    }

    func testServerSignInRejectsStaleCallbackAfterSignOut() async throws {
        let storage = InMemoryKanbanSessionStore(session: nil)
        let service = availabilityService(storage)
        let independent = authTestConfiguration().signInOptions == .oidc
        do {
            try await service.signInWithServer { url in
                XCTAssertTrue(independent, "A managed build must not start independent authentication")
                let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                XCTAssertEqual(parts.path, "/signin/native")
                let state = try XCTUnwrap(parts.queryItems?.first(where: { $0.name == "state" })?.value)
                XCTAssertEqual(state.count, 43)
                await service.signOut()
                return try XCTUnwrap(URL(string: "boards-apple://auth/callback?state=\(state)&ticket=abcdefghijklmnopqrst"))
            }
            XCTFail("The callback must not restore the previous session")
        } catch is CancellationError {
            XCTAssertTrue(independent)
        } catch let error as URLError where error.code == .badURL {
            XCTAssertFalse(independent)
        }
        XCTAssertNil(storage.session)
        XCTAssertFalse(service.isAuthenticated)
    }

    func testSessionRequestsReportDevicePlatformWithoutChangingAuthClientKind() throws {
        let service = availabilityService(InMemoryKanbanSessionStore(session: nil))
        let requests: [(KanbanSessionEndpoint, String, any Encodable)] = [
            (.microsoft, "microsoft/exchange", AuthSessionRequest(deviceName: "device")),
            (.apple, "apple/native", AppleNativeAuthRequest(
                identityToken: "fixture", authorizationCode: nil, nonce: "nonce", deviceName: "device"
            )),
            (.googleChallenge, "google/challenge", GoogleChallengeRequest(purpose: "login", deviceName: "device")),
            (.google, "google/exchange", GoogleCredentialRequest(
                challengeHandle: "challenge", authorizationCode: "fixture", deviceName: "device"
            )),
            (.refresh, "session/refresh", AuthRefreshRequest(refreshToken: "fixture", deviceName: "device"))
        ]
        for (endpoint, path, body) in requests {
            let headers = endpoint == .microsoft ? ["Authorization": "Bearer fixture"] : [:]
            let request = try service.sessionRequest(endpoint, body: body, headers: headers)
            XCTAssertEqual(request.url?.host, "restricted.example.test")
            XCTAssertEqual(request.url?.path, "/api/v1/auth/\(path)")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), headers["Authorization"])
            #if os(macOS)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Kanban-Platform"), "macos")
            #else
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Kanban-Platform"), "ios")
            #endif
            let data = try XCTUnwrap(request.httpBody)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(payload["clientKind"] as? String, "ios")
        }
    }

    func testSessionRedirectsRejectCredentialReplayOutsideTheOriginalOrigin() async throws {
        let original = authTestConfiguration().apiBaseURL
        let service = availabilityService(InMemoryKanbanSessionStore(session: nil))
        let request = try service.sessionRequest(.refresh, body: AuthRefreshRequest(refreshToken: "fixture", deviceName: "device"))
        let task = URLSession.shared.dataTask(with: request)
        defer { task.cancel() } // The suspended task supplies the original request only.
        let delegate = KanbanSessionPlatform()
        XCTAssertNil(KanbanSessionPlatform.redirectedRequest(request, originalURL: nil))
        for status in [307, 308] {
            for url in [
                "https://restricted.example.test:443/internal",
                "https://provider.example.test",
                "http://restricted.example.test",
                "https://restricted.example.test:8443"
            ] {
                var redirect = request
                redirect.url = try XCTUnwrap(URL(string: url))
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: original, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": url]
                ))
                let result: URLRequest? = await withCheckedContinuation { continuation in
                    delegate.urlSession(.shared, task: task, willPerformHTTPRedirection: response, newRequest: redirect) {
                        continuation.resume(returning: $0)
                    }
                }
                if url.hasSuffix("/internal") {
                    let allowed = try XCTUnwrap(result)
                    XCTAssertEqual(allowed.httpMethod, "POST")
                    XCTAssertEqual(allowed.httpBody, request.httpBody)
                    XCTAssertEqual(allowed.value(forHTTPHeaderField: "X-Kanban-Platform"), KanbanSessionPlatform.value)
                } else {
                    XCTAssertNil(result)
                }
            }
        }
    }

    func testAppleAuthBackendUnavailableShowsKanbanAvailabilityMessage() {
        let ngrokHTML = """
        <!DOCTYPE html>
        <html>
        <body>Traffic successfully made it to the ngrok agent, but the agent failed to establish a connection.</body>
        </html>
        """

        XCTAssertEqual(
            KanbanSessionAuthService.cleanedAuthErrorDetail(ngrokHTML, path: "api/v1/auth/apple/native"),
            "Kanban is temporarily unavailable. Check your connection and try again."
        )
    }

    func testAppleAuthVerificationFailureKeepsAppleMessage() {
        XCTAssertEqual(
            KanbanSessionAuthService.cleanedAuthErrorDetail(
                "Apple nonce validation failed.",
                path: "api/v1/auth/apple/native"
            ),
            "Apple sign-in could not be verified. Try again."
        )
    }

    func testMicrosoftSetupErrorIsNotReportedAsPackageMissing() {
        let error = AuthError.microsoftSetupFailed("The Microsoft client ID is missing.")

        XCTAssertEqual(
            error.localizedDescription,
            "Microsoft sign-in setup needs attention: The Microsoft client ID is missing."
        )
        XCTAssertNotEqual(error.localizedDescription, AuthError.msalNotLinked.localizedDescription)
    }

    func testMicrosoftCancellationUsesExactMSALErrorContract() {
        XCTAssertTrue(
            MicrosoftAuthenticationErrorPolicy.isCancellation(
                NSError(domain: "MSALErrorDomain", code: -50005)
            )
        )
        XCTAssertFalse(
            MicrosoftAuthenticationErrorPolicy.isCancellation(
                NSError(domain: "MSALErrorDomain", code: -50000)
            )
        )
        XCTAssertFalse(
            MicrosoftAuthenticationErrorPolicy.isCancellation(
                NSError(domain: "OtherErrorDomain", code: -50005)
            )
        )
    }

    func testConcurrentRestrictedRefreshClearsStoredSessionAndEmitsOneTerminalRecovery() async throws {
        let requestCounter = AuthRequestCounter()
        AuthURLProtocolMock.requestHandler = { request in
            requestCounter.increment()
            XCTAssertEqual(request.url?.path, "/api/v1/auth/session/refresh")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Kanban-Platform"), KanbanSessionPlatform.value)
            let data = Data(
                """
                {
                  "title": "Environment access denied",
                  "status": 403,
                  "code": "environment_access_denied",
                  "traceId": "restricted-trace"
                }
                """.utf8
            )
            return (
                HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 403,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/problem+json"]
                )!,
                data
            )
        }
        defer { AuthURLProtocolMock.requestHandler = nil }

        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [AuthURLProtocolMock.self]
        let sessionStore = InMemoryKanbanSessionStore(session: staleAuthSession())
        let service = KanbanSessionAuthService(
            configuration: authTestConfiguration(),
            session: URLSession(configuration: sessionConfiguration),
            sessionStore: sessionStore
        )
        let recorder = AccountRecoveryRecorder()
        service.setTerminalSessionHandler { recovery in
            recorder.append(recovery)
        }

        let failures = await withTaskGroup(of: EnvironmentAccessIssue?.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        _ = try await service.authenticationHeaders()
                        return nil
                    } catch AuthError.environmentAccessDenied(let issue) {
                        return issue
                    } catch {
                        XCTFail("Expected an environment-access denial, got \(error)")
                        return nil
                    }
                }
            }
            var issues: [EnvironmentAccessIssue] = []
            for await issue in group {
                if let issue { issues.append(issue) }
            }
            return issues
        }

        XCTAssertEqual(failures.count, 2)
        XCTAssertEqual(Set(failures.map(\.code)), ["environment_access_denied"])
        XCTAssertEqual(requestCounter.value, 1)
        XCTAssertEqual(sessionStore.clearCount, 1)
        XCTAssertNil(sessionStore.session)
        XCTAssertEqual(
            recorder.recoveries,
            [.environmentRestricted(EnvironmentAccessIssue(
                statusCode: 403,
                code: "environment_access_denied",
                traceId: "restricted-trace"
            ))]
        )

        do {
            _ = try await service.authenticationHeaders()
            XCTFail("Expected the invalidated session to fail locally.")
        } catch AuthError.sessionUnavailable {
            // Expected. The rejected refresh token must not be retried.
        }
        XCTAssertEqual(requestCounter.value, 1)
        XCTAssertEqual(sessionStore.clearCount, 1)
    }

    func testRestrictedInvalidationDeduplicatesDifferentRequestTraceIDs() async {
        let sessionStore = InMemoryKanbanSessionStore(session: staleAuthSession())
        let service = KanbanSessionAuthService(
            configuration: authTestConfiguration(),
            sessionStore: sessionStore
        )
        let recorder = AccountRecoveryRecorder()
        service.setTerminalSessionHandler { recovery in
            recorder.append(recovery)
        }
        let firstIssue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "first-request"
        )
        let secondIssue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "second-request"
        )

        await service.invalidateSession(for: .environmentRestricted(firstIssue))
        await service.invalidateSession(for: .environmentRestricted(secondIssue))

        XCTAssertFalse(service.isAuthenticated)
        XCTAssertEqual(sessionStore.clearCount, 1)
        XCTAssertEqual(recorder.recoveries, [.environmentRestricted(firstIssue)])
    }

    func testRestrictedInvalidationStopsLocalReuseWhenPersistentClearFails() async {
        let sessionStore = InMemoryKanbanSessionStore(session: staleAuthSession())
        sessionStore.clearError = AuthSessionStoreTestError.clearFailed
        let service = KanbanSessionAuthService(
            configuration: authTestConfiguration(),
            sessionStore: sessionStore
        )
        let issue = EnvironmentAccessIssue(
            statusCode: 403,
            code: "environment_access_denied",
            traceId: "clear-failure"
        )
        let recorder = AccountRecoveryRecorder()
        service.setTerminalSessionHandler { recovery in
            recorder.append(recovery)
        }

        await service.invalidateSession(for: .environmentRestricted(issue))

        XCTAssertFalse(service.isAuthenticated)
        XCTAssertEqual(sessionStore.clearCount, 1)
        XCTAssertNotNil(sessionStore.session)
        XCTAssertEqual(recorder.recoveries, [.environmentRestricted(issue)])
        do {
            _ = try await service.authenticationHeaders()
            XCTFail("Expected the invalidated in-memory session to remain unusable.")
        } catch AuthError.sessionUnavailable {
            // Expected. Persistent cleanup failure cannot reactivate this process.
        } catch {
            XCTFail("Expected sessionUnavailable, got \(error)")
        }
    }

    func testConfirmedDeletionClearsOnlyMatchingSessionWithoutNetwork() throws {
        let storage = InMemoryKanbanSessionStore(session: staleAuthSession())
        let service = KanbanSessionAuthService(configuration: authTestConfiguration(), sessionStore: storage)
        XCTAssertThrowsError(try service.clearConfirmedDeletedSession(accountID: 99))
        XCTAssertEqual(storage.clearCount, 0)
        XCTAssertEqual(service.currentUser?.id, 42)
        try service.clearConfirmedDeletedSession(accountID: 42)
        XCTAssertEqual(storage.clearCount, 1)
        XCTAssertNil(service.currentUser)
        XCTAssertTrue(service.hasVerifiedEmptySession)
    }

    func testUnreadableSessionStoreDoesNotAuthorizeSignedOutDeletionCleanup() {
        let storage = InMemoryKanbanSessionStore(session: staleAuthSession())
        storage.readError = AuthSessionStoreTestError.clearFailed
        let service = KanbanSessionAuthService(configuration: authTestConfiguration(), sessionStore: storage)
        XCTAssertNil(service.currentUser)
        XCTAssertFalse(service.hasVerifiedEmptySession)
        XCTAssertThrowsError(try service.clearConfirmedDeletedSession(accountID: 42))
        XCTAssertEqual(storage.clearCount, 0)
    }

    func testLateRefreshCannotReplaceRestoredSessionForSameAccount() async throws {
        let started = expectation(description: "Old refresh started")
        let release = DispatchSemaphore(value: 0)
        var late = staleAuthSession()
        late.accessToken = "late-old-access"
        late.accessTokenExpiresAt = Date().addingTimeInterval(3_600)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let body = try encoder.encode(late)
        AuthURLProtocolMock.requestHandler = { request in
            started.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        defer { release.signal() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthURLProtocolMock.self]
        let storage = InMemoryKanbanSessionStore(session: staleAuthSession())
        let service = KanbanSessionAuthService(configuration: authTestConfiguration(),
            session: URLSession(configuration: configuration), sessionStore: storage)
        let originalGeneration = service.sessionGeneration
        let refresh = Task { try await service.authenticationHeaders() }
        await fulfillment(of: [started], timeout: 3)
        try service.clearConfirmedDeletedSession(accountID: 42)
        var replacement = staleAuthSession()
        replacement.accessToken = "replacement-access"
        replacement.accessTokenExpiresAt = Date().addingTimeInterval(3_600)
        storage.session = replacement
        let restored = try await service.restoreStoredSession()
        XCTAssertTrue(restored)
        release.signal()
        do {
            _ = try await refresh.value
            XCTFail("An old refresh must not restore a superseded session.")
        } catch is CancellationError { }
        XCTAssertGreaterThan(service.sessionGeneration, originalGeneration)
        XCTAssertEqual(storage.session?.accessToken, "replacement-access")
        XCTAssertEqual(service.currentUser?.id, 42)
        XCTAssertEqual(storage.clearCount, 1)
        let headers = try await service.authenticationHeaders()
        XCTAssertEqual(headers["Authorization"], "Bearer replacement-access")
    }

    func testFreshSessionGatewayFailuresDoNotRenewOrSignOut() async throws {
        var fresh = staleAuthSession()
        fresh.accessTokenExpiresAt = Date().addingTimeInterval(3_600)
        let storage = InMemoryKanbanSessionStore(session: fresh)
        let service = availabilityService(storage)
        let recorder = AccountRecoveryRecorder()
        service.setTerminalSessionHandler { recorder.append($0) }
        let generation = service.sessionGeneration
        let counter = AuthRequestCounter()
        defer { AuthURLProtocolMock.requestHandler = nil }

        for status in [502, 503, 504] {
            AuthURLProtocolMock.requestHandler = { request in
                counter.increment()
                XCTAssertEqual(request.url?.path, "/api/v1/workspaces/5/boards")
                return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                    headerFields: nil)!, Data(#"{"status":401,"detail":"Your session has expired. Sign in again."}"#.utf8))
            }
            let client = availabilityClient(service)
            do {
                _ = try await client.getBoards(workspaceId: 5)
                XCTFail("Expected availability failure")
            } catch let error as APIError {
                XCTAssertEqual(error.statusCode, status, "Use the HTTP status, not the problem body's status")
                XCTAssertEqual(APIError.userFacingMessage(for: error), APIError.backendUnavailableMessage)
            }
        }
        XCTAssertEqual(counter.value, 3, "No refresh or automatic retry on gateway errors")
        XCTAssertEqual(storage.clearCount, 0)
        XCTAssertEqual(storage.session?.accessToken, fresh.accessToken)
        XCTAssertEqual(service.sessionGeneration, generation)
        XCTAssertTrue(recorder.recoveries.isEmpty)
    }

    func testStaleAccessGatewayFailureRetainsSessionAndLaterRetryRenews() async throws {
        defer { AuthURLProtocolMock.requestHandler = nil }
        for status in [502, 503, 504] {
            let storage = InMemoryKanbanSessionStore(session: staleAuthSession())
            let service = availabilityService(storage)
            let recorder = AccountRecoveryRecorder()
            service.setTerminalSessionHandler { recorder.append($0) }
            let generation = service.sessionGeneration
            AuthURLProtocolMock.requestHandler = { request in
                XCTAssertEqual(request.url?.path, "/api/v1/auth/session/refresh")
                return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                    headerFields: nil)!, Data(#"{"status":401,"detail":"Session expired"}"#.utf8))
            }
            do {
                _ = try await service.authenticationHeaders()
                XCTFail("Expected availability failure")
            } catch let error as APIError {
                XCTAssertEqual(error.statusCode, status)
                XCTAssertEqual(APIError.userFacingMessage(for: error), APIError.backendUnavailableMessage)
            }
            XCTAssertEqual(storage.clearCount, 0)
            XCTAssertNotNil(service.currentUser)
            XCTAssertEqual(service.sessionGeneration, generation)
            XCTAssertTrue(recorder.recoveries.isEmpty)
            try installSuccessfulRefresh()
            let headers = try await service.authenticationHeaders()
            XCTAssertEqual(headers["Authorization"], "Bearer recovered-access")
            XCTAssertEqual(storage.session?.accessToken, "recovered-access")
        }
        AuthURLProtocolMock.requestHandler = nil
    }

    func testUnauthorizedThenGatewayRenewalFailureDoesNotRetryResourceOrExpireSession() async throws {
        var fresh = staleAuthSession()
        fresh.accessTokenExpiresAt = Date().addingTimeInterval(3_600)
        let storage = InMemoryKanbanSessionStore(session: fresh)
        let service = availabilityService(storage)
        let recorder = AccountRecoveryRecorder()
        service.setTerminalSessionHandler { recorder.append($0) }
        let counter = AuthRequestCounter()
        AuthURLProtocolMock.requestHandler = { request in
            counter.increment()
            let refresh = request.url?.path == "/api/v1/auth/session/refresh"
            return (HTTPURLResponse(url: request.url!, statusCode: refresh ? 502 : 401,
                httpVersion: nil, headerFields: nil)!, Data(#"{"detail":"Session expired"}"#.utf8))
        }
        defer { AuthURLProtocolMock.requestHandler = nil }
        do {
            _ = try await availabilityClient(service).getBoards(workspaceId: 5)
            XCTFail("Expected unavailable renewal")
        } catch let error as APIError {
            XCTAssertEqual(error.statusCode, 502)
            XCTAssertEqual(APIError.userFacingMessage(for: error), APIError.backendUnavailableMessage)
        }
        XCTAssertEqual(counter.value, 2)
        XCTAssertEqual(storage.clearCount, 0)
        XCTAssertNotNil(service.currentUser)
        XCTAssertTrue(recorder.recoveries.isEmpty)
    }

    func testRenewalConnectionFailureIsRetryableWithoutSessionInvalidation() async throws {
        let storage = InMemoryKanbanSessionStore(session: staleAuthSession())
        let service = availabilityService(storage)
        let recorder = AccountRecoveryRecorder()
        service.setTerminalSessionHandler { recorder.append($0) }
        AuthURLProtocolMock.requestHandler = { _ in throw URLError(.timedOut) }
        defer { AuthURLProtocolMock.requestHandler = nil }
        do {
            try await service.recoverAuthenticationAfterUnauthorized()
            XCTFail("Expected timeout")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
            XCTAssertEqual(APIError.userFacingMessage(for: error), APIError.backendUnavailableMessage)
        }
        XCTAssertEqual(storage.clearCount, 0)
        XCTAssertTrue(recorder.recoveries.isEmpty)
        try installSuccessfulRefresh()
        let headers = try await service.authenticationHeaders()
        XCTAssertEqual(headers["Authorization"], "Bearer recovered-access")
    }

    func testConcurrentRejectedRefreshNotifiesTerminalRecoveryExactlyOnce() async throws {
        let storage = InMemoryKanbanSessionStore(session: staleAuthSession())
        let service = availabilityService(storage)
        let recorder = AccountRecoveryRecorder()
        service.setTerminalSessionHandler { recorder.append($0) }
        let counter = AuthRequestCounter()
        AuthURLProtocolMock.requestHandler = { request in
            counter.increment()
            return (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil,
                headerFields: nil)!, Data(#"{"detail":"Refresh session rejected"}"#.utf8))
        }
        defer { AuthURLProtocolMock.requestHandler = nil }
        let failures = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do { _ = try await service.authenticationHeaders(); return false }
                    catch AuthError.sessionUnavailable { return true }
                    catch { return false }
                }
            }
            var failures = 0
            for await expired in group { if expired { failures += 1 } }
            return failures
        }
        XCTAssertEqual(failures, 2)
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(storage.clearCount, 1)
        XCTAssertNil(service.currentUser)
        XCTAssertEqual(recorder.recoveries, [.sessionExpired])
        do { _ = try await service.authenticationHeaders(); XCTFail("Session must stay expired") }
        catch AuthError.sessionUnavailable { }
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(storage.clearCount, 1)
    }

    func testExpiredRefreshLifetimeRoutesToSignInWithoutNetwork() async throws {
        defer { AuthURLProtocolMock.requestHandler = nil }
        var expired = staleAuthSession()
        expired.refreshTokenExpiresAt = Date().addingTimeInterval(-300)
        for restoring in [false, true] {
            let storage = InMemoryKanbanSessionStore(session: expired)
            let service = availabilityService(storage)
            let recorder = AccountRecoveryRecorder()
            service.setTerminalSessionHandler { recorder.append($0) }
            AuthURLProtocolMock.requestHandler = { _ in
                XCTFail("An expired refresh token must not be sent")
                throw URLError(.badServerResponse)
            }
            do {
                if restoring { _ = try await service.restoreStoredSession() }
                else { _ = try await service.authenticationHeaders() }
                XCTFail("Expected expired session")
            } catch AuthError.sessionUnavailable { }
            XCTAssertNil(service.currentUser)
            XCTAssertEqual(storage.clearCount, 1)
            XCTAssertEqual(recorder.recoveries, [.sessionExpired])
        }
        AuthURLProtocolMock.requestHandler = nil
    }

    func testStoredSessionRestoreDuringOutageRetainsRetryableSession() async throws {
        let storage = InMemoryKanbanSessionStore(session: staleAuthSession())
        let service = availabilityService(storage)
        let recorder = AccountRecoveryRecorder()
        service.setTerminalSessionHandler { recorder.append($0) }
        AuthURLProtocolMock.requestHandler = { request in
            return (HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil,
                headerFields: nil)!, Data("<html>Bad gateway</html>".utf8))
        }
        defer { AuthURLProtocolMock.requestHandler = nil }
        let restored = try await service.restoreStoredSession()
        XCTAssertTrue(restored)
        XCTAssertEqual(storage.clearCount, 0)
        XCTAssertTrue(recorder.recoveries.isEmpty)
        try installSuccessfulRefresh()
        let headers = try await service.authenticationHeaders()
        XCTAssertEqual(headers["Authorization"], "Bearer recovered-access")
    }

    private func availabilityService(_ storage: InMemoryKanbanSessionStore) -> KanbanSessionAuthService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthURLProtocolMock.self]
        return KanbanSessionAuthService(configuration: authTestConfiguration(),
            session: URLSession(configuration: configuration), sessionStore: storage)
    }

    private func availabilityClient(_ service: KanbanSessionAuthService) -> KanbanAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthURLProtocolMock.self]
        return KanbanAPIClient(baseURL: authTestConfiguration().apiBaseURL,
            authService: service, session: URLSession(configuration: configuration))
    }

    private func installSuccessfulRefresh() throws {
        var refreshed = staleAuthSession()
        refreshed.accessToken = "recovered-access"
        refreshed.accessTokenExpiresAt = Date().addingTimeInterval(3_600)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(refreshed)
        AuthURLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/auth/session/refresh")
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: nil)!, data)
        }
    }

    private func authTestConfiguration() -> AppConfiguration {
        AppConfiguration(
            apiBaseURL: URL(string: "https://restricted.example.test")!,
            authMode: .microsoft,
            localDevUser: "local@example.test",
            microsoftClientId: "client-id",
            microsoftAuthorityURL: "https://login.microsoftonline.com/common",
            microsoftRedirectURI: "msauth.example://auth",
            microsoftScopes: ["api://example/access_as_user"],
            localDevAuthEnabled: false,
            billing: .disabled
        )
    }

    private func staleAuthSession() -> KanbanAuthSession {
        KanbanAuthSession(
            accessToken: "expired-access-token",
            accessTokenExpiresAt: Date().addingTimeInterval(-300),
            refreshToken: "restricted-refresh-token",
            refreshTokenExpiresAt: Date().addingTimeInterval(3_600),
            user: KanbanAuthUser(
                id: 42,
                displayName: "Restricted Tester",
                email: "restricted@example.test",
                billingEmail: nil,
                billingDisplayName: nil,
                billingEmailUpdatedAt: nil,
                identities: []
            )
        )
    }
}

@MainActor
private final class InMemoryKanbanSessionStore: KanbanSessionStoring {
    var session: KanbanAuthSession?
    var clearError: (any Error)?
    var readError: (any Error)?
    private(set) var clearCount = 0

    init(session: KanbanAuthSession?) {
        self.session = session
    }

    func read(decoder: JSONDecoder) throws -> KanbanAuthSession? {
        if let readError { throw readError }
        return session
    }

    func write(_ session: KanbanAuthSession, encoder: JSONEncoder) throws {
        self.session = session
    }

    func clear() throws {
        clearCount += 1
        if let clearError {
            throw clearError
        }
        session = nil
    }
}

private enum AuthSessionStoreTestError: Error {
    case clearFailed
}

@MainActor
private final class AccountRecoveryRecorder {
    private(set) var recoveries: [AccountAccessRecovery] = []

    func append(_ recovery: AccountAccessRecovery) {
        recoveries.append(recovery)
    }
}

private final class AuthRequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var value: Int {
        lock.withLock { count }
    }
}

private final class AuthURLProtocolMock: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let requestHandler = Self.requestHandler else {
            XCTFail("Missing auth request handler.")
            return
        }
        do {
            let (response, data) = try requestHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
