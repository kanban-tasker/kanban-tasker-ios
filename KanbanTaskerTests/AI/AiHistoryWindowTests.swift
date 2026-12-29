import XCTest
@testable import KanbanTasker

@MainActor
final class AiHistoryWindowTests: XCTestCase {
    func testNewerHeadRefillsPastOldCountToKeepVisibleChat() async {
        let fixture = AiWindowFixture()
        fixture.rows = Array(fixture.rows.suffix(6))
        let window = fixture.window()
        let initial = await window.refresh()
        XCTAssertTrue(initial)
        let original = window.items.map(\.id)
        let visible = original[0]
        window.visibleID = visible
        window.visibleIDs = [visible]
        window.pinnedIDs = [visible]
        let head = (1...65).reversed().map { AiWindowFixture.base + 1000 + Int64($0) }
        fixture.rows = head + fixture.rows
        fixture.version = "v2"
        let before = fixture.requests.count
        let refreshed = await window.refresh()
        XCTAssertTrue(refreshed)
        XCTAssertEqual(fixture.requests.count - before, 2)
        XCTAssertEqual(window.items.count, 71)
        XCTAssertTrue(Set(original).isSubset(of: Set(window.items.map(\.id))))
        XCTAssertEqual(window.totalCount, 71)
        XCTAssertEqual(window.restorationID, visible)
        XCTAssertEqual(window.pinnedIDs, [visible])
        XCTAssertNil(window.errorMessage)
    }

    func testInvalidHistoryPageShowsSafeRecoveryWithoutInternalType() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        let original = window.items.map(\.id)
        fixture.pageOverride = { _ in
            CollectionPageResponse(items: [AiWindowRow(id: -1)], nextCursor: nil,
                collectionVersion: "v2", totalCount: 1, isAnchoredWindow: false)
        }
        let refreshed = await window.refresh()
        XCTAssertFalse(refreshed)
        XCTAssertEqual(window.items.map(\.id), original)
        XCTAssertEqual(window.errorMessage,
            "Kora history could not be refreshed. Your loaded chats are unchanged. Refresh to try again.")
        XCTAssertFalse(window.authorityDenied)
    }

    func testHeadBeyondRetentionRebasesWithoutTrappingProtectedChat() async {
        let fixture = AiWindowFixture()
        fixture.rows = Array(fixture.rows.suffix(6))
        let window = fixture.window()
        _ = await window.refresh()
        let original = window.items.map(\.id)
        window.visibleID = original[0]
        window.visibleIDs = [original[0]]
        window.pinnedIDs = [original[0]]
        fixture.rows = (1...365).reversed().map { AiWindowFixture.base + 1000 + Int64($0) } + fixture.rows
        fixture.version = "v2"
        let before = fixture.requests.count
        let refreshed = await window.refresh()
        XCTAssertTrue(refreshed)
        XCTAssertEqual(fixture.requests.count - before, 7, "Six bounded head reads plus one anchored recovery")
        XCTAssertEqual(window.items.map(\.id), original)
        XCTAssertTrue(window.hasEarlier)
        XCTAssertEqual(window.totalCount, 371)
        XCTAssertEqual(window.restorationID, original[0])
        XCTAssertNil(window.errorMessage)
        await window.previous()
        XCTAssertGreaterThan(window.items.count, original.count)
        XCTAssertLessThanOrEqual(window.items.count, 300)
        XCTAssertTrue(Set(original).isSubset(of: Set(window.items.map(\.id))))
    }

    func testLegitimateShortRefillKeepsUnchangedRowsAndResumesChangedRevision() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<5 { await window.next() }
        let rows = window.items.map(\.id)
        window.visibleID = rows.last
        window.visibleIDs = [rows.last!]
        window.pinnedIDs = [rows.last!]
        fixture.pageLength = 20
        var before = fixture.requests.count
        let unchanged = await window.refresh()
        XCTAssertTrue(unchanged)
        XCTAssertEqual(fixture.requests.count - before, 6)
        XCTAssertEqual(window.items.map(\.id), rows)
        fixture.version = "v2"
        for _ in 0..<2 {
            before = fixture.requests.count
            let accepted = await window.refresh()
            XCTAssertFalse(accepted)
            XCTAssertEqual(fixture.requests.count - before, 6)
            XCTAssertEqual(window.items.map(\.id), rows)
            XCTAssertEqual(window.errorMessage, PagedRefillPolicy.continuationMessage)
            XCTAssertEqual(window.collectionVersion, "v1")
        }
        before = fixture.requests.count
        let accepted = await window.refresh()
        XCTAssertTrue(accepted)
        XCTAssertEqual(fixture.requests.count - before, 3)
        XCTAssertEqual(window.items.map(\.id), rows)
        XCTAssertEqual(window.collectionVersion, "v2")
        XCTAssertEqual(window.totalCount, 1000)
        XCTAssertEqual(window.restorationID, rows.last)
        XCTAssertEqual(window.pinnedIDs, [rows.last!])
        XCTAssertNil(window.errorMessage)
        await window.next()
        XCTAssertLessThan(window.items.last!.id, rows.last!)
    }

    func testSparseRefillReusesValidatedUnchangedTailWithinSixReads() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<5 { await window.next() }
        let rows = window.items.map(\.id)
        let visible = rows[20]
        window.visibleID = visible
        window.visibleIDs = [visible, rows[21]]
        window.pinnedIDs = [visible]
        let before = fixture.requests.count
        var sparseReads = 0
        fixture.pageOverride = { request in
            sparseReads += 1
            return CollectionPageResponse(items: [AiWindowRow(id: AiWindowFixture.base + Int64(1001 - sparseReads))],
                nextCursor: "sparse:\(sparseReads)", collectionVersion: "v1",
                totalCount: request.cursor == nil ? 1000 : nil, isAnchoredWindow: false)
        }
        let accepted = await window.refresh()
        XCTAssertTrue(accepted)
        XCTAssertEqual(fixture.requests.count - before, 6)
        XCTAssertEqual(window.items.map(\.id), rows)
        XCTAssertEqual(window.totalCount, 1000)
        XCTAssertEqual(window.collectionVersion, "v1")
        XCTAssertEqual(window.visibleID, visible)
        XCTAssertEqual(window.visibleIDs, [visible, rows[21]])
        XCTAssertEqual(window.pinnedIDs, [visible])
        XCTAssertEqual(window.restorationID, visible)
        XCTAssertNil(window.errorMessage)
        XCTAssertFalse(window.authorityDenied)
    }

    func testAnchorOnlyContinuationRejectsFakeProgressButAcceptsTrueEnd() async {
        for claimsMore in [true, false] {
            let fixture = AiWindowFixture()
            let window = fixture.window()
            _ = await window.refresh()
            let rows = window.items.map(\.id)
            let anchor = rows.last!
            window.visibleID = anchor
            window.visibleIDs = [anchor]
            window.pinnedIDs = [anchor]
            window.invalidateRead()
            fixture.pageOverride = { _ in
                CollectionPageResponse(items: [AiWindowRow(id: anchor)], nextCursor: claimsMore ? "phantom" : nil,
                    collectionVersion: "v1", totalCount: 1000, isAnchoredWindow: true)
            }
            let before = fixture.requests.count
            await window.next()
            XCTAssertEqual(fixture.requests.count - before, 1)
            XCTAssertEqual(fixture.requests.last?.anchorID, anchor)
            XCTAssertNil(fixture.requests.last?.cursor)
            XCTAssertEqual(window.items.map(\.id), rows)
            XCTAssertEqual(window.totalCount, 1000)
            XCTAssertEqual(window.collectionVersion, "v1")
            XCTAssertEqual(window.visibleID, anchor)
            XCTAssertEqual(window.pinnedIDs, [anchor])
            XCTAssertEqual(window.errorMessage != nil, claimsMore)
            XCTAssertEqual(window.hasMore, claimsMore)
            XCTAssertFalse(window.authorityDenied)
        }
    }

    func testInvalidatedHeldRefillStopsAfterFirstResponseWithoutRestoringOldCountOrError() async throws {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<5 { await window.next() }
        let rows = window.items.map(\.id)
        let visible = rows[20]
        window.visibleID = visible
        window.visibleIDs = [visible]
        window.pinnedIDs = [visible]
        let before = fixture.requests.count
        let gate = AiWindowGate()
        fixture.gate = gate
        let pending = Task { await window.refresh() }
        do {
            try await gate.waitUntilEntered()
        } catch {
            window.close()
            pending.cancel()
            gate.release()
            _ = await pending.value
            throw error
        }
        window.invalidateAfterMutation()
        gate.release()
        let accepted = await pending.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(fixture.requests.count - before, 1)
        XCTAssertEqual(window.items.map(\.id), rows)
        XCTAssertEqual(window.visibleID, visible)
        XCTAssertEqual(window.pinnedIDs, [visible])
        XCTAssertNil(window.totalCount)
        XCTAssertNil(window.collectionVersion)
        XCTAssertNil(window.errorMessage)
        XCTAssertFalse(window.isLoading)
        XCTAssertFalse(window.authorityDenied)
    }

    func testKnownMutationWithdrawsCountAndFencesHeldReadWithoutErasingRowsOrBookmark() async throws {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        let rows = window.items.map(\.id)
        let visible = try XCTUnwrap(rows.first)
        window.visibleID = visible
        window.pinnedIDs = [visible]
        let gate = AiWindowGate()
        fixture.gate = gate
        let pending = Task { await window.refresh() }
        do {
            try await gate.waitUntilEntered()
        } catch {
            window.close()
            pending.cancel()
            gate.release()
            _ = await pending.value
            throw error
        }
        window.invalidateAfterMutation()
        gate.release()
        _ = await pending.value
        XCTAssertEqual(window.items.map(\.id), rows)
        XCTAssertEqual(window.visibleID, visible)
        XCTAssertEqual(window.pinnedIDs, [visible])
        XCTAssertNil(window.totalCount)
        XCTAssertNil(window.collectionVersion)
        fixture.gate = nil
        _ = await window.refresh()
        XCTAssertEqual(window.totalCount, 1000)
        XCTAssertNotNil(window.collectionVersion)
    }

    func testThousandInt64RowsTraverseBothDirectionsWithoutAccumulatingVisitedPages() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        let loaded = await window.refresh()
        XCTAssertTrue(loaded)
        XCTAssertEqual(window.totalCount, 1000)
        var visited = Set(window.items.map(\.id))
        for _ in 0..<30 {
            guard window.hasMore else { break }
            window.visibleIDs = [window.items.last!.id]
            window.visibleID = window.items.last!.id
            await window.next()
            XCTAssertLessThanOrEqual(window.items.count, 300)
            XCTAssertNil(window.errorMessage)
            visited.formUnion(window.items.map(\.id))
        }
        XCTAssertFalse(window.hasMore)
        XCTAssertEqual(visited.count, 1000)
        for _ in 0..<30 {
            guard window.hasEarlier else { break }
            window.visibleIDs = [window.items.first!.id]
            window.visibleID = window.items.first!.id
            await window.previous()
            XCTAssertLessThanOrEqual(window.items.count, 300)
            XCTAssertNil(window.errorMessage)
        }
        XCTAssertFalse(window.hasEarlier)
        XCTAssertEqual(window.items.first?.id, AiWindowFixture.base + 1000)
        XCTAssertTrue(fixture.requests.contains { $0.beforeID != nil })
        XCTAssertTrue(fixture.requests.allSatisfy { $0.pageSize == 50 })
    }

    func testVisibleAndReceiptPinsPreventEvictionBeforeDispatch() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<5 { await window.next() }
        let first = window.items.first!.id
        window.pinnedIDs = [first]
        let count = fixture.requests.count
        await window.next()
        XCTAssertEqual(fixture.requests.count, count)
        XCTAssertEqual(window.items.count, 300)
        XCTAssertEqual(window.items.first?.id, first)
    }

    func testHeldForwardReadResamplesLatestVisiblePinBeforePublication() async throws {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<5 { await window.next() }
        let original = window.items.map(\.id)
        let gate = AiWindowGate()
        fixture.gate = gate
        let pending = Task { await window.next() }
        do {
            try await gate.waitUntilEntered()
        } catch {
            window.close()
            pending.cancel()
            gate.release()
            _ = await pending.value
            throw error
        }
        window.visibleID = original[0]
        window.visibleIDs = [original[0]]
        gate.release()
        _ = await pending.value
        XCTAssertEqual(window.items.map(\.id), original)
        XCTAssertNotNil(window.errorMessage)
    }

    func testChangedSeekVersionRebasesOnceWithBoundedRefill() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<5 { await window.next() }
        fixture.version = "v2"
        let before = fixture.requests.count
        await window.next()
        XCTAssertEqual(window.collectionVersion, "v2")
        XCTAssertEqual(window.items.count, 300)
        XCTAssertLessThanOrEqual(fixture.requests.count - before, 7)
        XCTAssertNil(window.errorMessage)
    }

    func testMissingHeadRecoversAtLatestSurvivingVisibleNeighborWithoutFirstPageReset() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<6 { await window.next() }
        let missing = window.items.first!.id
        let neighbor = window.items[1].id
        window.visibleID = missing
        window.visibleIDs = [missing, neighbor]
        fixture.deleted.insert(missing)
        let accepted = await window.refresh()
        XCTAssertTrue(accepted)
        XCTAssertEqual(window.items.first?.id, neighbor)
        XCTAssertEqual(window.restorationID, neighbor)
        XCTAssertFalse(window.visibleIDs.contains(missing))
        XCTAssertEqual(fixture.proofs, 2)
        XCTAssertNil(window.errorMessage)
    }

    func testMissingNeighborWithConfirmedAuthorityRetainsWindowRatherThanClearingOrLooping() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<6 { await window.next() }
        let rows = window.items.map(\.id)
        fixture.deleted.formUnion(rows.prefix(2))
        window.visibleID = rows[0]
        window.visibleIDs = [rows[0], rows[1]]
        let before = fixture.requests.count
        let loaded = await window.refresh()
        XCTAssertFalse(loaded)
        XCTAssertEqual(window.items.map(\.id), rows)
        XCTAssertFalse(window.authorityDenied)
        XCTAssertEqual(fixture.requests.count - before, 2)
        XCTAssertEqual(fixture.proofs, 2)
    }

    func testUnconfirmedMissingAnchorProofRetiresAuthorityWithoutLegacyFallback() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        for _ in 0..<6 { await window.next() }
        fixture.deleted.insert(window.items.first!.id)
        fixture.proofError = APIError.requestFailed(503, "Unconfirmed")
        _ = await window.refresh()
        XCTAssertTrue(window.authorityDenied)
        XCTAssertTrue(window.items.isEmpty)
        XCTAssertNil(window.totalCount)
        XCTAssertEqual(fixture.proofs, 1)
    }

    func testDeniedAuthorityStaysRetiredThroughTransientRetryUntilAcceptedPage() async {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        fixture.error = APIError.requestFailed(403, "Denied")
        _ = await window.refresh()
        fixture.error = APIError.requestFailed(503, "Unavailable")
        _ = await window.refresh()
        XCTAssertTrue(window.authorityDenied)
        XCTAssertTrue(window.items.isEmpty)
        fixture.error = nil
        let recovered = await window.refresh()
        XCTAssertTrue(recovered)
        XCTAssertFalse(window.authorityDenied)
        XCTAssertEqual(window.totalCount, 1000)
    }

    func testAcknowledgedDeletionFencesHeldReadAndRetiresOnlyExactRealRow() async throws {
        let fixture = AiWindowFixture()
        let window = fixture.window()
        _ = await window.refresh()
        let first = window.items.first!.id
        let next = window.items[1].id
        window.visibleID = first
        let gate = AiWindowGate()
        fixture.gate = gate
        let pending = Task { await window.refresh() }
        do {
            try await gate.waitUntilEntered()
        } catch {
            window.close()
            pending.cancel()
            gate.release()
            _ = await pending.value
            throw error
        }
        window.acknowledgeDeletion(first)
        window.visibleIDs = [next]
        gate.release()
        _ = await pending.value
        XCTAssertFalse(window.items.contains { $0.id == first })
        XCTAssertEqual(window.totalCount, 999)
        XCTAssertEqual(window.visibleID, next)
        window.acknowledgeDeletion(first)
        window.acknowledgeDeletion(1)
        XCTAssertEqual(window.totalCount, 999)
    }

    func testClosedWindowCannotPublishHeldSuccessOrDenial() async throws {
        for failure in [nil, APIError.requestFailed(403, "Denied")] {
            let fixture = AiWindowFixture()
            let window = fixture.window()
            _ = await window.refresh()
            let gate = AiWindowGate()
            fixture.gate = gate
            fixture.error = failure
            let pending = Task { await window.refresh() }
            do {
                try await gate.waitUntilEntered()
            } catch {
                window.close()
                pending.cancel()
                gate.release()
                _ = await pending.value
                throw error
            }
            window.close()
            gate.release()
            _ = await pending.value
            XCTAssertTrue(window.items.isEmpty)
            XCTAssertNil(window.errorMessage)
        }
    }
}

nonisolated private struct AiWindowRow: Decodable, Identifiable, Sendable {
    let id: Int64
}

@MainActor
private final class AiWindowFixture {
    static let base: Int64 = 5_000_000_000
    var rows = (1...1000).reversed().map { AiWindowFixture.base + Int64($0) }
    var requests: [AiHistoryPageRequest] = []
    var deleted: Set<Int64> = []
    var version = "v1"
    var error: Error?
    var proofError: Error?
    var proofs = 0
    var gate: AiWindowGate?
    var pageOverride: ((AiHistoryPageRequest) -> CollectionPageResponse<AiWindowRow>)?
    var pageLength = 50

    func window() -> AiHistoryWindow<AiWindowRow> {
        AiHistoryWindow(readPage: { try await self.read($0) }, confirmAuthority: {
            self.proofs += 1
            if let error = self.proofError { throw error }
        })
    }

    private func read(_ request: AiHistoryPageRequest) async throws -> CollectionPageResponse<AiWindowRow> {
        requests.append(request)
        let rows = rows.filter { !deleted.contains($0) }
        let failure = error
        let currentVersion = version
        if let gate {
            self.gate = nil
            await gate.wait()
        }
        if let failure { throw failure }
        if let pageOverride { return pageOverride(request) }
        var start = 0
        var end = rows.count
        if let cursor = request.cursor {
            let pieces = cursor.split(separator: ":")
            let index = Int(pieces.last!)!
            if pieces.first == "newer" { end = index; start = max(0, end - 50) }
            else { start = index }
        } else if let anchor = request.anchorID {
            guard let index = rows.firstIndex(of: anchor) else { throw missing() }
            start = index
        } else if let before = request.beforeID {
            guard let index = rows.firstIndex(of: before) else { throw missing() }
            end = index
            start = max(0, end - 50)
        }
        end = min(end, start + pageLength)
        let reverse = request.beforeID != nil || request.cursor?.hasPrefix("newer:") == true
        let cursor = reverse ? (start > 0 ? "newer:\(start)" : nil) : (end < rows.count ? "older:\(end)" : nil)
        return CollectionPageResponse(items: rows[start..<end].map { AiWindowRow(id: $0) }, nextCursor: cursor,
            collectionVersion: currentVersion, totalCount: request.cursor == nil ? rows.count : nil,
            isAnchoredWindow: request.anchorID != nil || request.beforeID != nil || reverse)
    }

    private func missing() -> APIError {
        .requestFailed(404, "Missing", rawBody: #"{"code":"paging_resource_not_found"}"#)
    }
}

@MainActor
private final class AiWindowGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entered = false
    private var released = false
    func wait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilEntered() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !entered {
            guard clock.now < deadline else { throw APIError.requestFailed(500, "Fixture gate was not entered") }
            await Task.yield()
        }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
