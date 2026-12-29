import XCTest
@testable import KanbanTasker

@MainActor
final class OwnedPagingCapabilityObservationTests: XCTestCase {
    func testFixedSixtySecondPositiveObservationDoesNotSlideOnHits() async throws {
        let fixture = CapabilityObservationFixture()
        let subject = OwnedPagingCapabilityObservation(now: { fixture.now })
        let start = fixture.now
        _ = try await fixture.read(subject)
        for _ in 0..<20 { _ = try await fixture.read(subject) }
        XCTAssertEqual(fixture.fetchCount, 1)
        fixture.now = fixture.now.addingTimeInterval(59.999)
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 1)
        fixture.now = start.addingTimeInterval(60)
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 2)
    }

    func testConcurrentFeatureReadsCoalesceOneFlightAndKeepExactRequirements() async throws {
        let fixture = CapabilityObservationFixture(); fixture.hold = true
        let subject = OwnedPagingCapabilityObservation()
        let first = Task { try await fixture.read(subject, required: ["tags"]) }
        await fixture.waitForFetch(1)
        let second = Task { try await fixture.read(subject, required: ["boards"]) }
        try await waitForWaiters(subject, count: 2)
        fixture.release(1)
        _ = try await first.value; _ = try await second.value
        XCTAssertEqual(fixture.fetchCount, 1)
    }

    func testCancellingOneHeldWaiterDoesNotPoisonSurvivingWaiter() async throws {
        let fixture = CapabilityObservationFixture(); fixture.hold = true
        let subject = OwnedPagingCapabilityObservation()
        let cancelled = Task { try await fixture.read(subject) }
        await fixture.waitForFetch(1)
        let survivor = Task { try await fixture.read(subject) }
        try await waitForWaiters(subject, count: 2)
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled waiter cannot publish") } catch is CancellationError { }
        fixture.release(1)
        _ = try await survivor.value
        fixture.hold = false
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 1)
    }

    func testLastCancelledWaiterDropsFlightAndLateResponseCannotRenewNewObservation() async throws {
        let fixture = CapabilityObservationFixture(); fixture.hold = true
        let subject = OwnedPagingCapabilityObservation(now: { fixture.now })
        let old = Task { try await fixture.read(subject) }
        await fixture.waitForFetch(1)
        old.cancel()
        do { _ = try await old.value; XCTFail("Cancelled flight cannot publish") } catch is CancellationError { }
        fixture.now = fixture.now.addingTimeInterval(5)
        let current = Task { try await fixture.read(subject) }
        await fixture.waitForFetch(2)
        fixture.release(2); _ = try await current.value
        fixture.now = fixture.now.addingTimeInterval(59)
        fixture.release(1)
        await Task.yield()
        fixture.hold = false
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 2)
        fixture.now = fixture.now.addingTimeInterval(1)
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 3, "Late old completion cannot slide the accepted expiry")
    }

    func testHeldOldOwnerCannotClearOrReplaceNewOwnerFlight() async throws {
        let fixture = CapabilityObservationFixture(); fixture.hold = true
        let subject = OwnedPagingCapabilityObservation()
        let oldOwner = fixture.owner
        let old = Task { try await fixture.read(subject, owner: oldOwner) }
        await fixture.waitForFetch(1)
        fixture.owner = Self.owner(id: 8, generation: 2)
        let current = Task { try await fixture.read(subject) }
        await fixture.waitForFetch(2)
        do { _ = try await old.value; XCTFail("Replaced owner cannot publish") } catch is CancellationError { }
        fixture.release(1)
        await Task.yield()
        fixture.release(2); _ = try await current.value
        fixture.hold = false
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 2)
    }

    func testAccountGenerationAndImmutableOriginEachFenceObservation() async throws {
        let fixture = CapabilityObservationFixture()
        let subject = OwnedPagingCapabilityObservation()
        _ = try await fixture.read(subject)
        fixture.owner = Self.owner(id: 7, generation: 2)
        _ = try await fixture.read(subject)
        fixture.owner = Self.owner(id: 8, generation: 2)
        _ = try await fixture.read(subject)
        fixture.owner = Self.owner(id: 8, generation: 2, origin: "https://other.example.test")
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 4)
    }

    func testOwnerChangeDuringHeldResponseWithoutNewReadCannotCacheOldResult() async throws {
        let fixture = CapabilityObservationFixture(); fixture.hold = true
        let subject = OwnedPagingCapabilityObservation()
        let old = Task { try await fixture.read(subject) }
        await fixture.waitForFetch(1)
        fixture.owner = Self.owner(generation: 2)
        fixture.release(1)
        do { _ = try await old.value; XCTFail("Held old owner cannot publish") } catch is CancellationError { }
        fixture.hold = false
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 2)
    }

    func testNilAndNonpositiveOwnersNeverCacheOrCoalesce() async throws {
        for id in [nil, 0, -1] as [Int?] {
            let fixture = CapabilityObservationFixture(); fixture.owner = Self.owner(id: id)
            let subject = OwnedPagingCapabilityObservation()
            _ = try await fixture.read(subject); _ = try await fixture.read(subject)
            XCTAssertEqual(fixture.fetchCount, 2)
        }
    }

    func testFailuresAndUnsupportedDiscoveryAreNotCached() async throws {
        for status in [401, 403, 404, 405, 429, 503] {
            let fixture = CapabilityObservationFixture()
            let subject = OwnedPagingCapabilityObservation()
            fixture.error = APIError.requestFailed(status, "Fixture")
            do { _ = try await fixture.read(subject); XCTFail("Failed observation cannot publish") } catch { }
            fixture.error = nil
            _ = try await fixture.read(subject)
            XCTAssertEqual(fixture.fetchCount, 2)
        }
    }

    func testConcurrentUnpinnedReadsRemainIndependent() async throws {
        let fixture = CapabilityObservationFixture(); fixture.owner = Self.owner(id: nil); fixture.hold = true
        let subject = OwnedPagingCapabilityObservation()
        let first = Task { try await fixture.read(subject) }
        await fixture.waitForFetch(1)
        let second = Task { try await fixture.read(subject) }
        await fixture.waitForFetch(2)
        XCTAssertEqual(subject.pendingReadCount, 0)
        fixture.release(1); fixture.release(2)
        _ = try await first.value; _ = try await second.value
        XCTAssertEqual(fixture.fetchCount, 2)
    }

    func testStrictMetadataAndBlankCollectionsNeverBecomePositiveObservation() async throws {
        let invalid = [Self.value(version: 2), Self.value(defaultSize: 49), Self.value(maxSize: 99),
                       Self.value(collections: ["tags", " \n"])]
        for value in invalid {
            let fixture = CapabilityObservationFixture(); fixture.value = value
            let subject = OwnedPagingCapabilityObservation()
            do { _ = try await fixture.read(subject); XCTFail("Malformed observation cannot publish") } catch { }
            fixture.value = Self.value()
            _ = try await fixture.read(subject)
            XCTAssertEqual(fixture.fetchCount, 2)
        }
    }

    func testMissingRequiredFeatureStaysExactWithoutEvictingValidMetadata() async throws {
        let fixture = CapabilityObservationFixture(); fixture.value = Self.value(collections: ["Tags"])
        let subject = OwnedPagingCapabilityObservation(now: { fixture.now })
        for _ in 0..<2 {
            do { _ = try await fixture.read(subject); XCTFail("Feature names remain exact") } catch { }
        }
        XCTAssertEqual(fixture.fetchCount, 1)
        fixture.now = fixture.now.addingTimeInterval(60)
        fixture.value = Self.value(); _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 2)
        do { _ = try await fixture.read(subject, required: ["not-supported"]); XCTFail("Cache cannot grant missing feature") } catch { }
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 2, "Unsupported feature cannot invalidate valid metadata or renew expiry")
    }

    func testEmptyCollectionsAreValidCachedMetadataWithOptionalFalseAndRequiredDenied() async throws {
        let fixture = CapabilityObservationFixture(); fixture.value = Self.value(collections: [])
        let subject = OwnedPagingCapabilityObservation(now: { fixture.now })
        let metadata = try await fixture.read(subject, required: [])
        XCTAssertFalse(metadata.collections.contains("tags"))
        try metadata.require([])
        do { _ = try await fixture.read(subject); XCTFail("Empty metadata cannot grant required tags") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 501) }
        _ = try await fixture.read(subject, required: [])
        XCTAssertEqual(fixture.fetchCount, 1)
        fixture.now = fixture.now.addingTimeInterval(60); fixture.value = Self.value()
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 2)
    }

    func testCancelledBeforeLookupNeverFetches() async {
        let fixture = CapabilityObservationFixture()
        let subject = OwnedPagingCapabilityObservation()
        let task = Task { try await fixture.read(subject) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled caller cannot fetch") } catch is CancellationError { } catch { XCTFail("Wrong cancellation error") }
        XCTAssertEqual(fixture.fetchCount, 0)
    }

    func testBackwardClockCannotExtendExpiredAuthorityObservation() async throws {
        let fixture = CapabilityObservationFixture()
        let subject = OwnedPagingCapabilityObservation(now: { fixture.now })
        _ = try await fixture.read(subject)
        fixture.now = fixture.now.addingTimeInterval(-1)
        _ = try await fixture.read(subject)
        XCTAssertEqual(fixture.fetchCount, 2)
    }

    func testCancellationDuringInitialOwnerCheckCannotReturnCachedMetadata() async throws {
        let fixture = CapabilityObservationFixture(); let subject = OwnedPagingCapabilityObservation()
        _ = try await fixture.read(subject)
        let gate = CapabilityOwnerCheckGate(holdAt: 1)
        let task = Task {
            try await subject.read(owner: fixture.owner, required: ["tags"], fetch: {
                XCTFail("A cancelled cache hit cannot fetch"); return Self.value()
            }, ensureOwner: { await gate.check() })
        }
        await gate.waitForHeld(); task.cancel(); gate.release()
        do { _ = try await task.value; XCTFail("Cancelled cache hit cannot publish") } catch is CancellationError { }
        XCTAssertEqual(fixture.fetchCount, 1)
    }

    func testUnpinnedCancellationDuringPostFetchOwnerCheckCannotPublish() async {
        let subject = OwnedPagingCapabilityObservation(); let gate = CapabilityOwnerCheckGate(holdAt: 2)
        let task = Task {
            try await subject.read(owner: Self.owner(id: nil), required: ["tags"], fetch: { Self.value() },
                                   ensureOwner: { await gate.check() })
        }
        await gate.waitForHeld(); task.cancel(); gate.release()
        do { _ = try await task.value; XCTFail("Cancelled unpinned read cannot publish") } catch is CancellationError { }
        catch { XCTFail("Wrong cancellation error") }
        XCTAssertEqual(subject.pendingReadCount, 0)
    }

    func testActualOwnedClientTwentyOneReadsUseOneDiscoveryAndAuthenticateEveryDataRead() async throws {
        let recorder = CapabilityRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            return Self.response(request, status: 200, body: request.url?.path == "/api/v1/paging/capabilities"
                ? Self.capabilitiesJSON : #"{"value":1}"#)
        }
        let auth = CapabilityAuthFixture()
        let client = client(auth)
        for _ in 0..<21 {
            let value: CapabilityProbe = try await client.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
            XCTAssertEqual(value.value, 1)
        }
        XCTAssertEqual(recorder.requests.filter { $0.url?.path == "/api/v1/paging/capabilities" }.count, 1)
        XCTAssertEqual(recorder.requests.filter { $0.url?.path == "/api/v1/probe" }.count, 21)
        XCTAssertEqual(auth.headerCount, 22)
        XCTAssertTrue(recorder.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" })
    }

    func testActualCachedDiscoveryCannotBypassDataAuthorityDenial() async throws {
        let recorder = CapabilityRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            return Self.response(request, status: request.url?.path == "/api/v1/paging/capabilities" ? 200 : 403,
                                 body: request.url?.path == "/api/v1/paging/capabilities" ? Self.capabilitiesJSON : "{}")
        }
        let auth = CapabilityAuthFixture(); let client = client(auth)
        for _ in 0..<2 {
            do {
                let _: CapabilityProbe = try await client.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
                XCTFail("Cached discovery is not a data grant")
            } catch { XCTAssertEqual((error as? APIError)?.statusCode, 403) }
        }
        XCTAssertEqual(recorder.requests.count, 3)
        XCTAssertEqual(auth.headerCount, 3)
    }

    func testActualCentralEmptyMetadataDeniesRequiredAndPreservesOptionalReadSemantics() async throws {
        let recorder = CapabilityRequestRecorder()
        let empty = Self.capabilitiesJSON.replacingOccurrences(of: "[\"tags\",\"boards\"]", with: "[]")
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            return Self.response(request, status: 200, body: request.url?.path == "/api/v1/paging/capabilities"
                ? empty : #"{"value":1}"#)
        }
        let auth = CapabilityAuthFixture(); let client = client(auth)
        for _ in 0..<2 {
            do {
                let _: CapabilityProbe = try await client.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
                XCTFail("Required feature cannot dispatch data on empty metadata")
            } catch { XCTAssertEqual((error as? APIError)?.statusCode, 501) }
        }
        XCTAssertEqual(recorder.requests.count, 1)
        let metadata = try JSONDecoder().decode(AgendaPagingCapabilities.self, from: Data(empty.utf8))
        XCTAssertFalse(metadata.collections.contains("tags")); try metadata.require([])
        let optional: CapabilityProbe = try await client.readOwnedResponse("api/v1/probe", query: [])
        XCTAssertEqual(optional.value, 1)
        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertEqual(auth.headerCount, 2, "Optional operation still authenticates its real data request")
    }

    func testActualMalformedOrIncompleteCapabilityPayloadNeverCachesOrDispatchesData() async throws {
        let invalid = [Self.capabilitiesJSON.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
                       Self.capabilitiesJSON.replacingOccurrences(of: "\"defaultPageSize\":50,", with: ""),
                       Self.capabilitiesJSON.replacingOccurrences(of: "\"maxPageSize\":100", with: "\"maxPageSize\":true"),
                       Self.capabilitiesJSON.replacingOccurrences(of: "\"boards\"", with: "\" \""), "{}"]
        for body in invalid {
            let recorder = CapabilityRequestRecorder(); let client = client(CapabilityAuthFixture())
            URLProtocolMock.requestHandler = { @Sendable request in
                recorder.append(request)
                return Self.response(request, status: 200, body: body)
            }
            do {
                let _: CapabilityProbe = try await client.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
                XCTFail("Malformed discovery cannot dispatch protected data")
            } catch { }
            XCTAssertEqual(recorder.requests.count, 1)
            URLProtocolMock.requestHandler = { @Sendable request in
                recorder.append(request)
                return Self.response(request, status: 200, body: request.url?.path == "/api/v1/paging/capabilities"
                    ? Self.capabilitiesJSON : #"{"value":1}"#)
            }
            let _: CapabilityProbe = try await client.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
            XCTAssertEqual(recorder.requests.count, 3)
        }
    }

    func testActualClientSessionReplacementAndSeparateOriginCannotReuseDiscovery() async throws {
        let recorder = CapabilityRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            return Self.response(request, status: 200, body: request.url?.path == "/api/v1/paging/capabilities"
                ? Self.capabilitiesJSON : #"{"value":1}"#)
        }
        let auth = CapabilityAuthFixture(); let first = client(auth)
        let _: CapabilityProbe = try await first.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
        auth.sessionGeneration += 1
        let _: CapabilityProbe = try await first.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
        let other = client(auth, origin: "https://other.example.test")
        let _: CapabilityProbe = try await other.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
        XCTAssertEqual(recorder.requests.filter { $0.url?.path == "/api/v1/paging/capabilities" }.count, 3)
    }

    func testActualHeldCapabilityHeadersCannotDispatchForReplacedGeneration() async throws {
        try await assertHeldHeaderReplacement(holdAt: 1, priorRequests: 0)
    }

    func testActualHeldDataHeadersCannotDispatchForReplacedGeneration() async throws {
        try await assertHeldHeaderReplacement(holdAt: 2, priorRequests: 1)
    }

    private func assertHeldHeaderReplacement(holdAt: Int, priorRequests: Int) async throws {
        let recorder = CapabilityRequestRecorder()
        URLProtocolMock.requestHandler = { @Sendable request in
            recorder.append(request)
            return Self.response(request, status: 200, body: request.url?.path == "/api/v1/paging/capabilities"
                ? Self.capabilitiesJSON : #"{"value":1}"#)
        }
        let auth = CapabilityAuthFixture(); auth.holdHeaderAt = holdAt
        let client = client(auth)
        let old = Task { () -> CapabilityProbe in
            try await client.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
        }
        await auth.waitForHeldHeader()
        XCTAssertEqual(recorder.requests.count, priorRequests)
        auth.sessionGeneration += 1; auth.releaseHeader()
        do { _ = try await old.value; XCTFail("Old captured owner cannot dispatch with new-session headers") }
        catch is CancellationError { }
        XCTAssertEqual(recorder.requests.count, priorRequests)
        let fresh: CapabilityProbe = try await client.readOwnedResponse("api/v1/probe", query: [], requiredCapabilities: ["tags"])
        XCTAssertEqual(fresh.value, 1)
        XCTAssertEqual(recorder.requests.count, priorRequests + 2)
        XCTAssertEqual(recorder.requests.filter { $0.url?.path == "/api/v1/probe" }.count, 1)
    }

    private func client(_ auth: AuthService, origin: String = "https://fixture.example.test") -> KanbanAPIClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: origin)!, authService: auth, session: URLSession(configuration: config))
    }
    private func waitForWaiters(_ subject: OwnedPagingCapabilityObservation, count: Int) async throws {
        for _ in 0..<1_000 {
            if subject.pendingReadCount == count { return }
            await Task.yield()
        }
        XCTFail("Expected held waiters did not register")
        throw CancellationError()
    }
    nonisolated private static let capabilitiesJSON = #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["tags","boards"]}"#
    nonisolated private static func response(_ request: URLRequest, status: Int, body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }
    nonisolated fileprivate static func value(version: Int = 1, defaultSize: Int = 50, maxSize: Int = 100,
                                             collections: [String] = ["tags", "boards"]) -> AgendaPagingCapabilities {
        AgendaPagingCapabilities(version: version, defaultPageSize: defaultSize, maxPageSize: maxSize, collections: collections)
    }
    nonisolated fileprivate static func owner(id: Int? = 7, generation: UInt64 = 1,
                                             origin: String = "https://fixture.example.test") -> PagingCapabilityOwner {
        PagingCapabilityOwner(origin: URL(string: origin)!, accountID: id, sessionGeneration: generation)
    }
}

@MainActor
private final class CapabilityObservationFixture {
    var owner = OwnedPagingCapabilityObservationTests.owner()
    var value = OwnedPagingCapabilityObservationTests.value()
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var error: Error?
    var hold = false
    private(set) var fetchCount = 0
    private var pending: [Int: CheckedContinuation<Void, Never>] = [:]
    private var started: [Int: CheckedContinuation<Void, Never>] = [:]

    func read(_ subject: OwnedPagingCapabilityObservation, owner expected: PagingCapabilityOwner? = nil,
              required: [String] = ["tags"]) async throws -> AgendaPagingCapabilities {
        let expected = expected ?? owner
        return try await subject.read(owner: expected, required: required, fetch: { try await self.fetch() }, ensureOwner: {
            try Task.checkCancellation()
            guard self.owner == expected else { throw CancellationError() }
        })
    }
    private func fetch() async throws -> AgendaPagingCapabilities {
        fetchCount += 1
        let number = fetchCount, snapshot = value, failure = error
        started.removeValue(forKey: number)?.resume()
        if hold { await withCheckedContinuation { pending[number] = $0 } }
        if let failure { throw failure }
        return snapshot
    }
    func waitForFetch(_ number: Int) async {
        if fetchCount >= number { return }
        await withCheckedContinuation { started[number] = $0 }
    }
    func release(_ number: Int) { pending.removeValue(forKey: number)?.resume() }
}

@MainActor
private final class CapabilityAuthFixture: AuthService {
    var sessionGeneration: UInt64 = 1
    var isAuthenticated: Bool { true }
    var accountName: String { "Fixture" }
    var currentUser: KanbanAuthUser? {
        KanbanAuthUser(id: 7, displayName: "Fixture", email: "fixture@example.test", billingEmail: nil,
                      billingDisplayName: nil, billingEmailUpdatedAt: nil, identities: [])
    }
    private(set) var headerCount = 0
    var holdHeaderAt: Int?
    private var headerContinuation: CheckedContinuation<Void, Never>?
    private var headerStarted: CheckedContinuation<Void, Never>?
    func signIn() async throws { sessionGeneration += 1 }
    func signOut() async { sessionGeneration += 1 }
    func authenticationHeaders() async throws -> [String: String] {
        headerCount += 1
        if holdHeaderAt == headerCount {
            await withCheckedContinuation {
                headerContinuation = $0
                headerStarted?.resume(); headerStarted = nil
            }
        }
        return ["Authorization": "Bearer fixture-token"]
    }
    func waitForHeldHeader() async {
        if headerContinuation != nil { return }
        await withCheckedContinuation { headerStarted = $0 }
    }
    func releaseHeader() { headerContinuation?.resume(); headerContinuation = nil }
}

@MainActor
private final class CapabilityOwnerCheckGate {
    private let holdAt: Int
    private var count = 0
    private var held: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?
    init(holdAt: Int) { self.holdAt = holdAt }
    func check() async {
        count += 1
        if count == holdAt {
            await withCheckedContinuation {
                held = $0; started?.resume(); started = nil
            }
        }
    }
    func waitForHeld() async {
        if held != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func release() { held?.resume(); held = nil }
}

nonisolated private struct CapabilityProbe: Decodable, Sendable { let value: Int }
nonisolated private final class CapabilityRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    func append(_ request: URLRequest) { lock.withLock { recorded.append(request) } }
    var requests: [URLRequest] { lock.withLock { recorded } }
}
