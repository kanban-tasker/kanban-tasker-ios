import XCTest
@testable import KanbanTasker

@MainActor
final class AnnouncementStoreTests: XCTestCase {
    func testColdActivationBeforeOrAfterFirstPollReadsOnceAcrossWindows() async throws {
        for activeBeforePolling in [true, false] {
            let api = AnnouncementFixture()
            let store = AnnouncementStore()
            defer { store.clear() }
            store.sceneActivityChanged(isActive: activeBeforePolling)
            store.configure(api: api, owner: "first")
            let first = try XCTUnwrap(store.startPolling())
            await first.value
            store.configure(api: api, owner: "first")
            XCTAssertNil(store.startPolling())
            XCTAssertNil(store.sceneActivityChanged(isActive: true))
            XCTAssertNil(store.sceneActivityChanged(isActive: true))
            XCTAssertEqual(api.reads, 1)
            XCTAssertEqual(store.currentAnnouncement, api.row)

            store.sceneActivityChanged(isActive: false)
            let foreground = try XCTUnwrap(store.sceneActivityChanged(isActive: true))
            await foreground.value
            XCTAssertNil(store.sceneActivityChanged(isActive: true))
            XCTAssertEqual(api.reads, 2)
            await store.refresh(isSignedIn: true)
            XCTAssertEqual(api.reads, 3)
        }
    }

    func testForegroundJoinsPendingPollAndOldAccountCannotReplaceNewRows() async throws {
        let old = AnnouncementFixture()
        old.holdRead = true
        let store = AnnouncementStore()
        defer { store.clear() }
        store.sceneActivityChanged(isActive: true)
        store.configure(api: old, owner: "first")
        let first = try XCTUnwrap(store.startPolling())
        try await old.waitUntilHeld()
        store.sceneActivityChanged(isActive: false)
        let joined = try XCTUnwrap(store.sceneActivityChanged(isActive: true))
        XCTAssertEqual(joined, first)
        store.clear()
        let next = AnnouncementFixture()
        next.row.id = 2
        store.configure(api: next, owner: "second")
        let replacement = try XCTUnwrap(store.startPolling())
        await replacement.value
        old.resume()
        await first.value
        XCTAssertEqual(old.reads, 1)
        XCTAssertEqual(next.reads, 1)
        XCTAssertEqual(store.currentAnnouncement, next.row)
    }

    func testDismissalOutlivesHeldReadAndCancellationDoesNotEraseFreshContent() async throws {
        let api = AnnouncementFixture()
        let store = AnnouncementStore()
        store.configure(api: api)
        await store.refresh(isSignedIn: true)
        api.holdRead = true
        let held = Task { await store.refresh(isSignedIn: true) }
        try await api.waitUntilHeld()
        await store.dismiss(api.row)
        api.resume()
        await held.value
        XCTAssertNil(store.currentAnnouncement)

        api.row.id = 2
        await store.refresh(isSignedIn: true)
        api.holdRead = true
        api.readError = .notConnectedToInternet
        let cancelled = Task { await store.refresh(isSignedIn: true) }
        try await api.waitUntilHeld()
        cancelled.cancel()
        api.resume()
        await cancelled.value
        XCTAssertEqual(store.currentAnnouncement, api.row)
        api.readError = .cancelled
        await store.refresh(isSignedIn: true)
        XCTAssertEqual(store.currentAnnouncement, api.row)
    }

    func testLostSessionRejectsLateFetchAndNewRequestsBeforeReconfiguration() async throws {
        let api = AnnouncementFixture()
        let store = AnnouncementStore()
        defer { store.clear() }
        api.holdRead = true
        store.configure(api: api, owner: "first") { api.generation }
        let first = try XCTUnwrap(store.startPolling())
        try await api.waitUntilHeld()
        api.generation = nil
        api.resume()
        await first.value
        await store.refresh(isSignedIn: true)
        XCTAssertEqual(api.reads, 1)
        XCTAssertNil(store.currentAnnouncement)
    }

    func testSameAccountCredentialRotationRejectsHeldResponseAndKeepsPolling() async throws {
        let api = AnnouncementFixture()
        let store = AnnouncementStore()
        defer { store.clear() }
        store.sceneActivityChanged(isActive: true)
        api.holdRead = true
        store.configure(api: api, owner: "first") { api.generation }
        let first = try XCTUnwrap(store.startPolling())
        try await api.waitUntilHeld()
        api.generation = 2
        api.resume()
        await first.value
        XCTAssertNil(store.currentAnnouncement)
        store.sceneActivityChanged(isActive: false)
        let next = try XCTUnwrap(store.sceneActivityChanged(isActive: true))
        await next.value
        XCTAssertEqual(store.currentAnnouncement, api.row)
        XCTAssertEqual(api.reads, 2)
    }
}

@MainActor
private final class AnnouncementFixture: AnnouncementAPIProviding {
    var row = AppAnnouncement(id: 1, title: "News", body: "Example", severity: "info",
                              placement: "banner", audience: "all", startsAt: .now, dismissible: true, createdAt: .now)
    var generation: UInt64? = 1
    var reads = 0
    var holdRead = false
    var readError: URLError.Code?
    private var held: CheckedContinuation<Void, Never>?

    func getActiveAnnouncements() async throws -> [AppAnnouncement] {
        reads += 1
        if holdRead {
            holdRead = false
            await withCheckedContinuation { held = $0 }
        }
        if let readError { throw URLError(readError) }
        return [row]
    }

    func dismissAnnouncement(_ announcementId: Int64) async throws {}

    func waitUntilHeld() async throws {
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        while held == nil {
            if ContinuousClock.now >= timeout { throw URLError(.timedOut) }
            await Task.yield()
        }
    }

    func resume() {
        held?.resume()
        held = nil
    }
}
