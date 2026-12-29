import SwiftUI
import XCTest
@testable import KanbanTasker

/// Mount the actual board against a small, read-only API fixture. Preferences
/// live in a private suite: these tests never switch a user's board layout.
@MainActor
final class BoardLayoutPresentationTests: XCTestCase {
    func testMountedBoardReadsTasksInEachSupportedLayout() async throws {
        #if os(macOS)
        let samples: [(KTDeviceClass, KTLayoutWidth, CGFloat, PhoneBoardLayout)] = [
            (.desktop, .regular, 740, .list), (.desktop, .regular, 1150, .board)
        ]
        #else
        let samples: [(KTDeviceClass, KTLayoutWidth, CGFloat, PhoneBoardLayout)] = [
            (.phone, .compact, 375, .list), (.phone, .compact, 375, .board),
            (.tablet, .compact, 440, .board), (.tablet, .regular, 900, .list)
        ]
        #endif
        let suiteName = "BoardLayoutTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            URLProtocolMock.requestHandler = nil
        }
        let cases = samples.flatMap { device, widthClass, width, choice in
            [false, true].map { (device, widthClass, width, choice, $0) }
        }
        for (device, widthClass, width, choice, detailed) in cases {
            let loading = expectation(description: "Initial columns requested")
            let releaseColumns = DispatchSemaphore(value: 0)
            let loaded = expectation(description: "Task page for \(device) \(widthClass) \(choice)")
            let previewReads = BoardPreviewReadCounter()
            // The detailed phone list is refreshed a second time below.
            loading.assertForOverFulfill = false
            loaded.assertForOverFulfill = false
            URLProtocolMock.requestHandler = { request in
                let body: String
                if request.url?.lastPathComponent == "effective-columns" {
                    loading.fulfill()
                    _ = releaseColumns.wait(timeout: .now() + 5)
                    body = ##"{"items":[{"id":9,"boardId":3,"name":"Review","groupKey":"review","position":1,"maxTaskLimit":0,"width":320,"colorHex":"#007AFF","isArchive":false,"isCompleted":false,"isFuture":false,"taskCount":1}],"collectionVersion":"v1","totalCount":1,"boardColumnCounts":{"matchedTaskCount":1}}"##
                } else if request.url?.lastPathComponent == "capabilities" {
                    body = #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["task-steps","task-step-anchors","task-step-before-anchors","task-step-counts"]}"#
                } else if request.url?.lastPathComponent == "steps" {
                    XCTAssertTrue(detailed, "Compact cards must not load checklist previews")
                    body = #"{"items":[{"id":1,"taskId":42,"title":"Preview step one","position":1,"isComplete":false},{"id":2,"taskId":42,"title":"Preview step two","position":2,"isComplete":true},{"id":3,"taskId":42,"title":"Preview step three","position":3,"isComplete":false}],"nextCursor":"more","collectionVersion":"v1","totalCount":4,"stepCounts":{"completedCount":1}}"#
                        .replacingOccurrences(of: "Preview step one", with: previewReads.next() == 1
                            ? "Preview step one" : "Edited in another client")
                } else {
                    XCTAssertEqual(request.url?.lastPathComponent, "tasks")
                    loaded.fulfill()
                    body = #"{"items":[{"id":42,"boardId":3,"title":"Verify layout","category":"Review","positionKey":1,"isArchived":false,"stepCount":4,"completedStepCount":1,"metadata":{"description":"Controlled board preview","id":42,"boardId":3,"title":"Verify layout","category":"Review","positionKey":1}}],"collectionVersion":"v1","totalCount":1}"#
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [URLProtocolMock.self]
            let session = URLSession(configuration: config)
            let store = WorkspaceStore()
            defer {
                // Retire the fixture owner before queued visibility callbacks
                // can ask its already-unmounted board for another preview.
                store.isSignedIn = false
                store.agendaChecklist.close()
                session.invalidateAndCancel()
            }
            store.authService = TagPresentationFixtureAuth()
            store.isSignedIn = true
            store.selectedWorkspaceId = 7
            store.api = KanbanAPIClient(baseURL: URL(string: "https://board.example.test")!,
                authService: LocalDevAuthService(userName: "board@example.test"), session: session)
            defaults.set(choice.rawValue, forKey: "board.iphone.layout")
            defaults.set(detailed, forKey: AgendaDetailPreference.board)
            let root = NavigationStack { BoardDetailView(boardId: 3) }
                .environment(store).environment(AnnouncementStore()).environment(KoraPresentationCoordinator())
                .environment(\.ktPlatformContext, .init(deviceClass: device, layoutWidth: widthClass))
                .defaultAppStorage(defaults)
                .frame(width: width, height: 950)
            #if os(macOS)
            let host = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: CGRect(x: 30, y: 30, width: width, height: 950),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            #else
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let host = UIHostingController(rootView: root)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            #endif

            func capture(_ state: String) throws {
                #if os(macOS)
                host.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let image = NSImage(size: host.bounds.size)
                image.addRepresentation(rep)
                #else
                host.view.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                #endif

                let shot = XCTAttachment(image: image)
                shot.name = "\(device)-\(Int(width))-\(choice.rawValue)-\(detailed ? "detailed" : "compact")-\(state)"
                shot.lifetime = .keepAlways
                add(shot)
            }

            await fulfillment(of: [loading], timeout: 5)
            try await Task.sleep(for: .milliseconds(200))
            try capture("loading")
            releaseColumns.signal()
            await fulfillment(of: [loaded], timeout: 5)
            try await Task.sleep(for: .milliseconds(200))
            try capture("loaded")
            if detailed {
                for _ in 0..<100 where store.agendaChecklist.entries.values.first?.total == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(store.agendaChecklist.entries.values.first?.total, 4,
                    "Visible detailed cards must load bounded previews, including native touch drag hosts")
                try capture("checklist")
                #if !os(macOS)
                if device == .phone, choice == .list {
                    // Exercise the actual SwiftUI .refreshable wiring, not just
                    // the cache API: an external edit has no local revision bump.
                    func refreshControl(in view: UIView) -> UIRefreshControl? {
                        if let control = view as? UIRefreshControl { return control }
                        if let scroll = view as? UIScrollView, let control = scroll.refreshControl { return control }
                        return view.subviews.lazy.compactMap { refreshControl(in: $0) }.first
                    }
                    let control = try XCTUnwrap(refreshControl(in: host.view))
                    releaseColumns.signal()
                    control.beginRefreshing()
                    control.sendActions(for: .valueChanged)
                    for _ in 0..<250 {
                        if store.agendaChecklist.entries.values.first?.items.first?.title == "Edited in another client" { break }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    XCTAssertEqual(store.agendaChecklist.entries.values.first?.items.first?.title,
                        "Edited in another client", "Pull-to-refresh must revalidate visible checklist previews")
                    control.endRefreshing()
                }
                #endif
            } else {
                XCTAssertTrue(store.agendaChecklist.entries.isEmpty)
            }
        }
    }
}

private final class BoardPreviewReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
