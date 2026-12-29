import XCTest
@testable import KanbanTasker

@MainActor
final class AiConversationPagingTests: XCTestCase {
    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        super.tearDown()
    }

    func testKoraPermissionIsLocalToAccountAndEnvironmentAndCanBeWithdrawn() throws {
        let suite = "KoraSharingTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = URL(string: "https://example.test/api")!
        let owner = KoraSharingPermission(origin: url, account: "user:1")
        let other = KoraSharingPermission(origin: url, account: "user:2")
        let staging = KoraSharingPermission(origin: URL(string: "https://stage.example.test/api")!, account: "user:1")
        XCTAssertFalse(owner.isAllowed(in: defaults))
        owner.setAllowed(true, in: defaults)
        XCTAssertTrue(owner.isAllowed(in: try XCTUnwrap(UserDefaults(suiteName: suite))))
        XCTAssertFalse(other.isAllowed(in: defaults))
        XCTAssertFalse(staging.isAllowed(in: defaults))
        owner.setAllowed(false, in: defaults)
        XCTAssertFalse(owner.isAllowed(in: defaults))
    }

    func testNoPermissionBlocksDraftSuggestionAndEstimateBeforeAnyRequest() async {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        store.authService = LocalDevAuthService(userName: UUID().uuidString)
        let model = AIChatViewModel()
        model.input = "Private draft"
        await model.refreshQuote(using: store)
        await model.send(using: store)
        await model.send(using: store, prompt: "Starter prompt")
        XCTAssertTrue(fixture.dataRequests.isEmpty)
        XCTAssertNil(model.usageQuote)
        XCTAssertEqual(model.input, "Private draft")
    }

    func testOnlyExplicitUnmeteredKoraSkipsCreditQuotesAndStillSendsThroughAPI() async {
        for (unmetered, enabled) in [(true, true), (true, false), (false, true)] {
            let fixture = AiHistoryHTTPFixture()
            let store = makeStore(fixture)
            let billing = await makeKoraBillingFixture(unmetered: unmetered, enabled: enabled)
            let model = AIChatViewModel(allowsSharing: { _ in true })
            model.input = "First question"
            await model.refreshQuote(using: store, billing: billing)
            await model.send(using: store, billing: billing)
            let paths = fixture.dataRequests.map { $0.url!.path }
            XCTAssertEqual(paths.contains { $0.hasSuffix("/quote") }, !unmetered && enabled)
            XCTAssertEqual(paths.filter { $0.hasSuffix("/send") }.count, enabled ? 1 : 0)
            if unmetered {
                XCTAssertNil(model.usageQuote)
                XCTAssertFalse(model.needsCreditTopUp)
            }
        }
    }

    func testFirstSendShowsOneLocalMessageDuringPreparationAndOnlySavedPairDuringRefresh() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        let quote = AiHistoryHTTPHold("/quote")
        let send = AiHistoryHTTPHold("/send")
        let refresh = AiHistoryHTTPHold("/conversations")
        defer { quote.release(); send.release(); refresh.release() }
        fixture.hold = quote
        model.input = "First question"
        let operation = Task { await model.send(using: store) }

        try await quote.waitUntilEntered()
        XCTAssertEqual(model.displayedMessages.map(\.content), ["First question"])
        let localID = model.outgoingMessage?.id
        await model.send(using: store)
        fixture.hold = send
        quote.release()

        try await send.waitUntilEntered()
        XCTAssertEqual(model.outgoingMessage?.id, localID)
        fixture.hold = refresh
        send.release()

        try await refresh.waitUntilEntered()
        XCTAssertTrue(model.isBusy)
        XCTAssertNil(model.outgoingMessage)
        XCTAssertEqual(model.displayedMessages.map(\.content), ["First question", "Saved response"])
        XCTAssertEqual(model.displayedMessages.last?.role, .assistant)
        refresh.release()
        await operation.value
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/send") }.count, 1)
    }

    func testWithdrawalWhileQuoteIsInFlightDoesNotCreateChatOrSendToProvider() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let suite = "KoraSharingTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let permission = try XCTUnwrap(KoraSharingPermission(store: store))
        permission.setAllowed(true, in: defaults)
        let model = AIChatViewModel(allowsSharing: { KoraSharingPermission(store: $0)?.isAllowed(in: defaults) == true })
        model.input = "Private draft"
        let hold = AiHistoryHTTPHold("/quote")
        fixture.hold = hold
        let pending = Task { await model.send(using: store) }
        defer { hold.release() }
        try await hold.waitUntilEntered()
        permission.setAllowed(false, in: defaults)
        hold.release()
        await pending.value
        XCTAssertFalse(fixture.dataRequests.contains { $0.httpMethod == "POST" && !$0.url!.path.hasSuffix("/quote") })
        XCTAssertTrue(model.displayedMessages.isEmpty)
        XCTAssertEqual(model.input, "Private draft")
    }

    func testActualHostedHistoryPagesThousandRowsAndKeepsOffWindowSelectionAndRawDraft() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel()
        model.input = "Unsubmitted raw draft 🧭"
        await model.loadConversations(using: store)
        let window = try XCTUnwrap(model.historyWindow)
        XCTAssertEqual(window.totalCount, 1000)
        let selected = model.conversations[0]
        await model.loadConversation(selected, using: store)
        for _ in 0..<30 {
            guard window.hasMore else { break }
            window.visibleID = window.items.last?.id
            await model.pageHistory(older: true, window: window, using: store)
            XCTAssertLessThanOrEqual(model.conversations.count, 300)
        }
        XCTAssertFalse(window.hasMore)
        XCTAssertEqual(model.selectedConversation?.id, selected.id)
        XCTAssertFalse(model.conversations.contains { $0.id == selected.id })
        XCTAssertEqual(model.input, "Unsubmitted raw draft 🧭")
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/summary") }.count, 1)
        XCTAssertFalse(fixture.dataRequests.contains { $0.url!.path == "/api/v1/workspaces/5/ai/conversations/1000" })
    }

    func testActualTranscriptTraversesBothDirectionsWithStableRealMessageIdsAndCount() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel()
        await model.loadConversation(summary(), using: store)
        let window = try XCTUnwrap(model.transcriptWindow)
        let originalID = model.messages[0].id
        XCTAssertEqual(window.totalCount, 1000)
        XCTAssertEqual(model.messages.first?.content, "Message 951")
        for _ in 0..<30 {
            guard window.hasMore else { break }
            window.visibleID = window.items.last?.id
            await model.pageTranscript(older: true, window: window, using: store)
            XCTAssertLessThanOrEqual(model.messages.count, 300)
        }
        for _ in 0..<30 {
            guard window.hasEarlier else { break }
            window.visibleID = window.items.first?.id
            await model.pageTranscript(older: false, window: window, using: store)
            XCTAssertLessThanOrEqual(model.messages.count, 300)
        }
        XCTAssertFalse(window.hasEarlier)
        XCTAssertTrue(model.messages.contains { $0.id == originalID })
        XCTAssertEqual(window.items.first?.id, 1000)
        XCTAssertEqual(window.totalCount, 1000)
        XCTAssertTrue(fixture.dataRequests.contains { AiHistoryHTTPFixture.query($0.url!) ["beforeMessageId"] != nil })
    }

    func testHeldOldWorkspaceLibraryCannotPublishAfterReplacementOrEraseRawDraft() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel()
        let hold = AiHistoryHTTPHold("/conversations")
        fixture.hold = hold
        let pending = Task { await model.loadConversations(using: store) }
        try await hold.waitUntilEntered()
        store.selectedWorkspaceId = 6
        model.input = "Latest workspace draft"
        hold.release()
        await pending.value
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertEqual(model.input, "Latest workspace draft")
    }

    func testRetiredRenderedHistoryCallbacksCannotReadSelectOrDeleteOnReplacementOwner() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel()
        await model.loadConversations(using: store)
        let originalWindow = try XCTUnwrap(model.historyWindow)
        let originalSummary = try XCTUnwrap(model.conversations.first)
        model.input = "Replacement owner's raw draft"

        store.api = fixture.client(auth: store.authService)
        let beforeReconfiguration = fixture.dataRequests.count
        XCTAssertFalse(model.isHistoryWindowCurrent(originalWindow, using: store))
        await model.loadConversation(originalSummary, using: store, expectedWindow: originalWindow)
        await model.deleteConversation(originalSummary, using: store, window: originalWindow)
        XCTAssertEqual(fixture.dataRequests.count, beforeReconfiguration)

        await model.loadConversations(using: store)
        let replacementWindow = try XCTUnwrap(model.historyWindow)
        XCTAssertFalse(replacementWindow === originalWindow)
        XCTAssertTrue(model.isHistoryWindowCurrent(replacementWindow, using: store))
        let afterReconfiguration = fixture.dataRequests.count
        await model.loadConversation(originalSummary, using: store, expectedWindow: originalWindow)
        await model.deleteConversation(originalSummary, using: store, window: originalWindow)
        XCTAssertEqual(fixture.dataRequests.count, afterReconfiguration)
        XCTAssertNil(model.selectedConversation)
        XCTAssertEqual(model.input, "Replacement owner's raw draft")
        XCTAssertFalse(fixture.dataRequests.contains { $0.httpMethod == "DELETE" })
    }

    func testLibraryDenialFencesHeldSiblingTranscriptSuccessOnSameOwner() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel()
        await model.loadConversations(using: store)
        let hold = AiHistoryHTTPHold("/messages")
        fixture.hold = hold
        let pending = Task { await model.loadConversation(self.summary(), using: store) }
        try await hold.waitUntilEntered()
        fixture.failurePath = "/conversations"
        fixture.failureStatus = 403
        await model.loadConversations(using: store, force: true)
        model.input = "Preserved independent draft"
        hold.release()
        await pending.value
        XCTAssertNil(model.historyWindow)
        XCTAssertNil(model.transcriptWindow)
        XCTAssertNil(model.selectedConversation)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(model.input, "Preserved independent draft")
    }

    func testTranscriptDenialFencesHeldSiblingLibrarySuccessOnSameOwner() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel()
        await model.loadConversations(using: store)
        let hold = AiHistoryHTTPHold("/conversations")
        fixture.hold = hold
        let pending = Task { await model.loadConversations(using: store, force: true) }
        try await hold.waitUntilEntered()
        fixture.failurePath = "/messages"
        fixture.failureStatus = 403
        await model.loadConversation(summary(), using: store)
        hold.release()
        await pending.value
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertNil(model.historyWindow)
        XCTAssertNil(model.transcriptWindow)
    }

    func testKnownIncrementalAckSurvivesHistoryReadFailureWithoutReplayOrFullDetail() async {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        await model.loadConversations(using: store)
        await model.loadConversation(summary(), using: store)
        XCTAssertEqual(model.historyWindow?.totalCount, 1000)
        XCTAssertEqual(model.transcriptWindow?.totalCount, 1000)
        fixture.failurePath = "/conversations"
        model.input = "Original"
        await model.send(using: store)
        XCTAssertEqual(model.recentExchangeMessages.last?.content, "Saved response")
        XCTAssertNil(model.pendingExchangeMessage)
        XCTAssertNil(model.historyWindow?.totalCount)
        XCTAssertNil(model.historyWindow?.collectionVersion)
        XCTAssertNil(model.transcriptWindow?.totalCount)
        XCTAssertNil(model.transcriptWindow?.collectionVersion)
        XCTAssertEqual(model.historyWindow?.items.count, 50)
        XCTAssertEqual(model.transcriptWindow?.items.count, 50)
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/send") }.count, 1)
        XCTAssertFalse(fixture.dataRequests.contains { $0.url!.path == "/api/v1/workspaces/5/ai/conversations/99" })
        XCTAssertNotNil(model.conversationErrorMessage)
    }

    func testUnknownSendRetainsOriginalKeyAndOnlyExplicitStatusReadResolvesWithoutPostReplay() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        await model.loadConversation(summary(), using: store)
        fixture.failurePath = "/send"
        model.input = "Original"
        await model.send(using: store)
        XCTAssertNotNil(model.pendingExchangeMessage)
        model.input = "Latest independent draft"
        await model.send(using: store)
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/send") }.count, 1)
        fixture.failurePath = nil
        await model.checkPendingExchange(using: store)
        XCTAssertNil(model.pendingExchangeMessage)
        XCTAssertEqual(model.input, "Latest independent draft")
        XCTAssertEqual(model.recentExchangeMessages.last?.content, "Saved response")
        XCTAssertEqual(fixture.dataRequests.filter { $0.httpMethod == "POST" && $0.url!.path.hasSuffix("/send") }.count, 1)
        let sent = try XCTUnwrap(fixture.dataRequests.first { $0.url!.path.hasSuffix("/send") })
        let data = try XCTUnwrap(sent.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let status = try XCTUnwrap(fixture.dataRequests.last { $0.url!.path.hasSuffix("/status") })
        XCTAssertEqual(AiHistoryHTTPFixture.query(status.url!) ["clientMessageId"], body["clientMessageId"] as? String)
    }

    func testUnknownCreateBlocksFreshCreateUntilExplicitAuthoritativeConversationSelection() async {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        fixture.failurePath = "/conversations"
        model.input = "Original"
        await model.send(using: store)
        await model.send(using: store)
        XCTAssertEqual(fixture.dataRequests.filter { $0.httpMethod == "POST" && $0.url!.path.hasSuffix("/conversations") }.count, 1)
        XCTAssertFalse(fixture.dataRequests.contains { $0.url!.path.hasSuffix("/send") })
        fixture.failurePath = nil
        await model.loadConversation(summary(), using: store)
        await model.send(using: store)
        XCTAssertEqual(fixture.dataRequests.filter { $0.httpMethod == "POST" && $0.url!.path.hasSuffix("/conversations") }.count, 1)
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/send") }.count, 1)
    }

    func testHeldSendAckCannotEraseNewChatDraftOrRestoreOldTranscript() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        await model.loadConversation(summary(), using: store)
        let hold = AiHistoryHTTPHold("/send")
        fixture.hold = hold
        model.input = "Original"
        let pending = Task { await model.send(using: store) }
        try await hold.waitUntilEntered()
        model.startNewChat()
        model.input = "New chat raw draft"
        hold.release()
        await pending.value
        XCTAssertNil(model.selectedConversation)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertTrue(model.recentExchangeMessages.isEmpty)
        XCTAssertEqual(model.input, "New chat raw draft")
        XCTAssertNil(model.pendingExchangeMessage)
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/send") }.count, 1)
    }

    func testHeldKnownAckAfterAuthAndApiReplacementClearsOnlyOriginalReceiptSlot() async throws {
        let fixture = AiHistoryHTTPFixture()
        let auth = AiHistoryHeadersAuth()
        let store = makeStore(fixture, auth: auth)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        await model.loadConversation(summary(), using: store)
        let hold = AiHistoryHTTPHold("/send")
        fixture.hold = hold
        model.input = "Original"
        let pending = Task { await model.send(using: store) }
        try await hold.waitUntilEntered()
        auth.sessionGeneration &+= 1
        store.api = fixture.client(auth: auth)
        model.startNewChat()
        model.input = "Replacement owner draft"
        hold.release()
        await pending.value
        XCTAssertNil(model.pendingExchangeMessage)
        XCTAssertNil(model.selectedConversation)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(model.input, "Replacement owner draft")
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/send") }.count, 1)
    }

    func testHeldContextNewerInputCannotDispatchQuoteCreateOrPaidSend() async throws {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        let hold = AiHistoryHTTPHold("/workspace-context")
        fixture.hold = hold
        model.input = "Original"
        let pending = Task { await model.send(using: store) }
        try await hold.waitUntilEntered()
        model.input = "Newer input"
        hold.release()
        await pending.value
        XCTAssertFalse(fixture.dataRequests.contains { $0.httpMethod == "POST" })
        XCTAssertNil(model.pendingExchangeMessage)
        XCTAssertEqual(model.input, "Newer input")
    }

    func testExplicitStatusHonorsServerRetryAfterWithoutAnotherReadOrReplay() async {
        let fixture = AiHistoryHTTPFixture()
        let store = makeStore(fixture)
        let model = AIChatViewModel(allowsSharing: { _ in true })
        await model.loadConversation(summary(), using: store)
        fixture.failurePath = "/send"
        model.input = "Original"
        await model.send(using: store)
        fixture.failurePath = nil
        fixture.overrideBody = #"{"state":"running","failureCode":"","retryAfterSeconds":60,"result":null}"#
        await model.checkPendingExchange(using: store)
        XCTAssertNotNil(model.exchangeStatusRetryAt)
        await model.checkPendingExchange(using: store)
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/status") }.count, 1)
        XCTAssertEqual(fixture.dataRequests.filter { $0.url!.path.hasSuffix("/send") }.count, 1)
        XCTAssertNotNil(model.pendingExchangeMessage)
    }

    private func makeStore(_ fixture: AiHistoryHTTPFixture, auth: AuthService? = nil) -> WorkspaceStore {
        var configuration = AppConfiguration.current
        configuration.authMode = .microsoft
        let store = WorkspaceStore(configuration: configuration)
        store.authService = auth ?? LocalDevAuthService(userName: "fixture@example.test")
        store.api = fixture.client(auth: store.authService)
        store.isSignedIn = true
        store.selectedWorkspaceId = 5
        return store
    }

    private func summary() -> AiConversationSummary {
        let date = Date(timeIntervalSince1970: 1_791_028_800)
        return AiConversationSummary(id: 99, workspaceId: 5, boardId: nil, title: "Chat99",
            createdAt: date, updatedAt: date, lastMessageAt: date)
    }
}
