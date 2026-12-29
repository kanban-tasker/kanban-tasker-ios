import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class TagDisplayCompatibilityTests: XCTestCase {
    func testSameNamedInlineTagsSurviveWorkspaceSwitchAndReverseWithoutLookup() async throws {
        let (store, session) = fixture(mode: .inline)
        defer { store.visibleTagMetadata.close(); session.invalidateAndCancel() }
        for workspace in [7, 8, 7, 8, 7] {
            store.selectedWorkspaceId = workspace
            store.configureVisibleTagMetadata()
            let window = store.makeBoardTaskWindow(boardId: 3, columnId: 9)
            await window.refresh()
            let task = try XCTUnwrap(window.items.first)
            XCTAssertEqual(task.workspaceId, workspace)
            XCTAssertEqual(task.tagDisplay?.first?.colorHex, workspace == 7 ? "#FF0000" : "#8000FF")
            try await render(task: task, store: store, name: "Inline workspace \(workspace)")
            await store.visibleTagMetadata.flush()
            XCTAssertEqual(store.visibleTagMetadata.registrationCount, 0)
            window.close()
        }
        XCTAssertEqual(TagCompatibilityProtocol.paths.filter { $0.hasSuffix("/tags/selection") }.count, 0)
        XCTAssertEqual(TagCompatibilityProtocol.paths.filter { $0.hasSuffix("/tasks") }.count, 5)
    }

    func testOlderResponseUsesBatchedWorkspaceOwnedFallbackForVisibleRowIntent() async throws {
        let (store, session) = fixture(mode: .legacy)
        defer { store.visibleTagMetadata.close(); session.invalidateAndCancel() }
        for workspace in [7, 8, 7] {
            store.selectedWorkspaceId = workspace
            store.configureVisibleTagMetadata()
            let window = store.makeBoardTaskWindow(boardId: 3, columnId: 9)
            await window.refresh()
            let task = try XCTUnwrap(window.items.first)
            XCTAssertNil(task.tagDisplay, "Missing sidecar must retain the older-response path")
            // In-process native windows do not reliably publish scroll-visibility
            // callbacks. Explicit viewport intents exercise the real coordinator
            // and HTTP adapter; native rows below verify the resulting display.
            let visibleRows = [UUID(), UUID()]
            for token in visibleRows { store.visibleTagMetadata.register(token, workspace: workspace, names: task.tagList) }
            await store.visibleTagMetadata.flush()
            try await render(task: task, store: store, name: "Older response workspace \(workspace)")
            let expected = workspace == 7 ? "#FF0000" : "#8000FF"
            // Metadata is inspected while the real visible rows are mounted by
            // render(), not after their onDisappear releases the registration.
            XCTAssertTrue(TagCompatibilityProtocol.resolved.contains("\(workspace):\(expected)"))
            for token in visibleRows { store.visibleTagMetadata.unregister(token) }
            await store.visibleTagMetadata.flush()
            window.close()
        }
        let lookups = TagCompatibilityProtocol.paths.filter { $0.hasSuffix("/tags/selection") }
        XCTAssertEqual(lookups.count, 3, "Two visible rows coalesce into one bounded lookup per workspace visit")
        XCTAssertFalse(TagCompatibilityProtocol.paths.contains { $0.hasSuffix("/tags") }, "No complete catalog fallback")
    }

    func testExplicitUnknownInlineTagStaysNeutralWithoutLegacyLookup() async throws {
        let (store, session) = fixture(mode: .unknown)
        defer { store.visibleTagMetadata.close(); session.invalidateAndCancel() }
        let page = try await store.api.getBoardTaskPage(boardId: 3, effectiveColumnId: 9, query: nil,
            page: BoardPageRequest(), workspaceId: 7)
        let task = try XCTUnwrap(page.items.first)
        XCTAssertEqual(task.tagDisplay?.count, 1)
        XCTAssertNil(task.tagDisplay?.first?.colorHex)
        try await render(task: task, store: store, name: "Explicit unknown inline neutral")
        XCTAssertFalse(TagCompatibilityProtocol.paths.contains { $0.hasSuffix("/tags/selection") })
    }

    private func fixture(mode: TagCompatibilityProtocol.Mode) -> (WorkspaceStore, URLSession) {
        TagCompatibilityProtocol.reset(mode)
        let transport = URLSessionConfiguration.ephemeral; transport.protocolClasses = [TagCompatibilityProtocol.self]
        let session = URLSession(configuration: transport)
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://tag-compatibility.example.test")!
        let auth = TagPresentationFixtureAuth()
        let store = WorkspaceStore(configuration: configuration)
        store.authService = auth; store.isSignedIn = true; store.selectedWorkspaceId = 7
        store.api = KanbanAPIClient(baseURL: configuration.apiBaseURL, authService: auth, session: session)
        store.configureVisibleTagMetadata()
        return (store, session)
    }

    private func render(task: KanbanTask, store: WorkspaceStore, name: String) async throws {
        let content = ScrollView {
            VStack(spacing: 16) {
                TaskCardView(task: task, tagCatalog: [], onOpen: {}).frame(height: 210)
                CompactTaskRowView(task: task, tagCatalog: [], onOpen: {})
            }.padding(20)
        }.environment(store).frame(width: 380, height: 600)
        #if os(macOS)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 380, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close(); window.contentView = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: content)
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 380, height: 600)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif
        try await Task.sleep(for: .milliseconds(180))
        await store.visibleTagMetadata.flush()
        if task.tagDisplay == nil {
            XCTAssertTrue(TagCompatibilityProtocol.paths.contains("/api/v1/workspaces/\(task.workspaceId ?? 0)/tags/selection"),
                "Positive control: legacy visibility intent must dispatch its scoped lookup")
            XCTAssertEqual(store.visibleTagMetadata.metadata(workspace: task.workspaceId ?? 0, rawName: "Shared")?.colorHex,
                task.workspaceId == 7 ? "#FF0000" : "#8000FF")
        }
        #if os(macOS)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = NSImage(size: host.bounds.size); image.addRepresentation(rep)
        #else
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
        #endif
        let capture = XCTAttachment(image: image); capture.name = name; capture.lifetime = .keepAlways; add(capture)
        // Let onDisappear retire this visit before the next workspace is shown.
        #if os(macOS)
        window.orderOut(nil); window.contentView = nil
        #else
        window.isHidden = true; window.rootViewController = nil
        #endif
        try await Task.sleep(for: .milliseconds(30))
        await store.visibleTagMetadata.flush()
    }
}

/// A stable synthetic hosted identity. LocalDevAuthService deliberately has no
/// currentUser, so it cannot configure hosted metadata ownership for these tests.
@MainActor
final class TagPresentationFixtureAuth: AuthService {
    var isAuthenticated: Bool { true }
    var accountName: String { "tag-fixture@example.test" }
    var currentUser: KanbanAuthUser? {
        KanbanAuthUser(id: 42, displayName: "Tag fixture", email: accountName,
            billingEmail: nil, billingDisplayName: nil, billingEmailUpdatedAt: nil, identities: [])
    }
    func signIn() async throws {}
    func signOut() async {}
    func authenticationHeaders() async throws -> [String: String] { ["Authorization": "Bearer synthetic-fixture"] }
}

nonisolated private final class TagCompatibilityProtocol: URLProtocol {
    enum Mode { case inline, legacy, unknown }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var mode = Mode.inline
    nonisolated(unsafe) private static var requests: [String] = []
    nonisolated(unsafe) private static var selections: [String] = []
    static var paths: [String] { lock.withLock { requests } }
    static var resolved: [String] { lock.withLock { selections } }
    static func reset(_ value: Mode) { lock.withLock { mode = value; requests = []; selections = [] } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "tag-compatibility.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let path = request.url!.path
            let workspace = Int(path.split(separator: "/").dropFirst(3).first ?? "7") ?? 7
            let color = workspace == 7 ? "#FF0000" : "#8000FF"
            let mode = Self.lock.withLock { Self.requests.append(path); return Self.mode }
            let tag: [String: Any] = ["id": workspace * 10, "workspaceId": workspace, "name": "Shared", "normalizedName": "SHARED", "colorHex": color]
            let body: [String: Any]
            if path.hasSuffix("/capabilities") {
                body = ["version": 1, "defaultPageSize": 50, "maxPageSize": 100, "collections": ["tags", "tag-catalog-anchors"]]
            } else if path.hasSuffix("/tags/selection") {
                Self.lock.withLock { Self.selections.append("\(workspace):\(color)") }
                body = ["collectionVersion": "v1", "items": [["name": "Shared", "selected": tag]]]
            } else if path.hasSuffix("/tasks") {
                let row: [String: Any] = ["id": 42, "workspaceId": workspace, "boardId": 3, "title": "Workspace \(workspace) task", "description": "Fixture", "category": "Open", "tags": "Shared", "positionKey": 8]
                var page: [String: Any] = ["items": [["id": 42, "boardId": 3, "title": "Workspace \(workspace) task", "category": "Open", "positionKey": 8, "isArchived": false, "stepCount": 0, "completedStepCount": 0, "metadata": row]], "collectionVersion": "v1", "totalCount": 1]
                if mode != .legacy {
                    page["tagDisplay"] = [["workspaceId": workspace, "rawName": "Shared", "name": "Shared",
                        "tagId": mode == .unknown ? NSNull() as Any : workspace * 10,
                        "colorHex": mode == .unknown ? NSNull() as Any : color]]
                }
                body = page
            } else { throw URLError(.unsupportedURL) }
            let data = try JSONSerialization.data(withJSONObject: body)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
