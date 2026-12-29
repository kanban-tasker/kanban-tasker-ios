import SwiftUI
import XCTest
@testable import KanbanTasker

@MainActor
final class BoardLibraryPresentationTests: XCTestCase {
    func testUnknownIsNotEmptyAndErrorsAreNotSearchMisses() {
        for query in ["", "work"] {
            XCTAssertEqual(BoardLibraryState.resolve(hasRows: false, count: nil, query: query, error: nil), .loading)
            XCTAssertEqual(BoardLibraryState.resolve(hasRows: false, count: 0, query: query, error: "Offline"), .failed("Offline"))
            XCTAssertEqual(BoardLibraryState.resolve(hasRows: false, count: 0, query: query, error: nil), query.isEmpty ? .empty : .noMatches)
        }
    }

    func testRetainedRowsStayVisibleDuringRefreshAndFailure() {
        for error in [nil, "Offline"] {
            XCTAssertEqual(BoardLibraryState.resolve(hasRows: true, count: 3, query: "", error: error), .rows)
        }
    }

    func testOnlyEvictedBoardAnchorsNeedReplacement() {
        struct Row: Identifiable { let id: Int }
        let refreshed = [Row(id: 1), Row(id: 2)]
        XCTAssertFalse(BoardView.needsReplacementAnchor(nil, in: refreshed), "The header is not a missing board")
        XCTAssertFalse(BoardView.needsReplacementAnchor(2, in: refreshed))
        XCTAssertTrue(BoardView.needsReplacementAnchor(3, in: refreshed))
    }

    #if os(iOS)
    func testRefreshingPopulatedListDoesNotScrollPastHeaderToFirstBoard() async throws {
        let board = #"{"id":1,"workspaceId":7,"name":"One","taskCount":0,"columnCount":1,"metadata":{"id":1,"workspaceId":7,"name":"One","notes":""}}"#
        let page = #"{"items":[\#(board)],"collectionVersion":"v1","totalCount":1,"counts":{"activeCount":1,"archivedCount":0}}"#
        URLProtocolMock.requestHandler = { request in
            let body = request.url?.lastPathComponent == "capabilities"
                ? #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["boards","board-anchors","board-before-anchors","board-summary-column-counts"]}"#
                : page
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        defer { URLProtocolMock.requestHandler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let store = WorkspaceStore()
        let auth = TagPresentationFixtureAuth()
        store.authService = auth
        store.isSignedIn = true
        store.selectedWorkspaceId = 7
        store.selectedBoardId = 0
        store.api = KanbanAPIClient(baseURL: URL(string: "https://board.example.test")!, authService: auth, session: session)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: BoardView(onOpenBoard: { _ in }).environment(store)
            .environment(AnnouncementStore()).environment(KoraPresentationCoordinator()))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<100 where store.boardDiscovery.totalCount == nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(store.boardDiscovery.totalCount, 1)
        host.view.layoutIfNeeded()
        func findScroll(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.refreshControl != nil { return scroll }
            return view.subviews.lazy.compactMap(findScroll).first
        }
        let scroll = try XCTUnwrap(findScroll(host.view))
        let control = try XCTUnwrap(scroll.refreshControl)
        let rest = -scroll.adjustedContentInset.top
        control.beginRefreshing()
        defer { control.endRefreshing() }
        let pull = rest - max(control.bounds.height, 60)
        scroll.setContentOffset(CGPoint(x: 0, y: pull), animated: false)
        try await Task.sleep(for: .milliseconds(80))
        let before = scroll.contentOffset.y
        XCTAssertLessThan(before, rest)
        await store.loadBoardDiscovery(query: "")
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(16))
            XCTAssertEqual(scroll.contentOffset.y, before, accuracy: 2, "Only the native refresh control should settle this offset")
        }
    }

    func testMountedListDuringInitialRequestAndConfirmedEmptyResponse() async throws {
        let started = expectation(description: "Board list requested")
        let gate = DispatchSemaphore(value: 0)
        URLProtocolMock.requestHandler = { request in
            if request.url?.lastPathComponent == "capabilities" {
                let body = #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["boards","board-anchors","board-before-anchors","board-summary-column-counts"]}"#
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            started.fulfill()
            _ = gate.wait(timeout: .now() + 8)
            let body = #"{"items":[],"collectionVersion":"v1","totalCount":0,"counts":{"activeCount":0,"archivedCount":0}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        defer { gate.signal(); URLProtocolMock.requestHandler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let auth = TagPresentationFixtureAuth()
        let store = WorkspaceStore()
        store.isSignedIn = true
        store.authService = auth
        store.selectedWorkspaceId = 7
        store.selectedBoardId = 0
        store.api = KanbanAPIClient(baseURL: URL(string: "https://board.example.test")!, authService: auth, session: session)
        let root = BoardView(onOpenBoard: { _ in }).environment(store)
            .environment(AnnouncementStore()).environment(KoraPresentationCoordinator())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        func capture(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(150))
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(store.boardDiscovery.isLoading)
        try await capture("Boards-initial")
        gate.signal()
        for _ in 0..<100 where store.boardDiscovery.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.boardDiscovery.totalCount, 0)
        XCTAssertNil(store.boardDiscovery.errorMessage)
        try await capture("Boards-empty")
    }
    #endif
}
