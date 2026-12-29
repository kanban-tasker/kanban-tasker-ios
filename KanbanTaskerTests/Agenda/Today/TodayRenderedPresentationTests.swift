import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
@testable import KanbanTasker

/// Render the real dashboard against a held, isolated transport. No shipping
/// hooks, live account changes or backend outages are needed to inspect loading.
@MainActor
final class TodayRenderedPresentationTests: XCTestCase {
    private func makeFixture() -> (WorkspaceStore, URLSession) {
        TodayHeldURLProtocol.reset()
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [TodayHeldURLProtocol.self]
        let session = URLSession(configuration: transport)
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://today-presentation.example.test")!
        let store = WorkspaceStore(configuration: configuration)
        let auth = LocalDevAuthService(userName: "today-fixture@example.test")
        store.authService = auth
        store.isSignedIn = true
        store.api = KanbanAPIClient(baseURL: configuration.apiBaseURL, authService: auth, session: session)
        store.showAgendaAcrossWorkspaces = true
        store.selectedWorkspaceId = 7
        return (store, session)
    }

    #if os(macOS)
    func testNewSplitWindowLoadsTodayWithoutManualRefresh() async throws {
        let (store, session) = makeFixture()
        defer { session.invalidateAndCancel(); TodayHeldURLProtocol.reset() }
        // A warm second window mounts the dashboard immediately, without an access gate.
        func openWindow() -> NSWindow {
            let content = NavigationSplitView {
                Text("Sidebar")
            } detail: {
                TodayAccessContent(needsCheck: false, mayRetain: false) { HomeDashboardView() }
            }
            .environment(store).environment(AnnouncementStore()).environment(KoraPresentationCoordinator())
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1100, height: 760),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: content)
            window.makeKeyAndOrderFront(nil)
            return window
        }

        func assertPendingSummaries(_ count: Int, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while TodayHeldURLProtocol.pendingSummaries.count != count && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(TodayHeldURLProtocol.pendingSummaries.count, count, line: line)
        }
        let first = openWindow()
        defer { first.orderOut(nil); first.contentView = nil }
        try await assertPendingSummaries(1)
        let original = try XCTUnwrap(TodayHeldURLProtocol.pendingSummaries.first)
        let second = openWindow()
        do {
            defer { second.orderOut(nil); second.contentView = nil }
            try await assertPendingSummaries(2)
        }
        try await assertPendingSummaries(1)
        XCTAssertTrue(TodayHeldURLProtocol.pendingSummaries.first === original)
    }
    #endif

    func testAdaptiveInitialLoadingAndFailureRendering() async throws {
        #if os(macOS)
        let sizes: [(CGFloat, CGFloat, DynamicTypeSize)] = [(500, 650, .large), (1000, 800, .large)]
        #else
        let tablet = UIDevice.current.userInterfaceIdiom == .pad
        let sizes: [(CGFloat, CGFloat, DynamicTypeSize)] = tablet
            ? [(1024, 900, .large), (420, 740, .large), (1024, 900, .accessibility3)]
            : [(402, 780, .large), (402, 780, .accessibility3)]
        #endif
        for (width, height, typeSize) in sizes {
            let (store, session) = makeFixture()
            #if os(macOS)
            let sizeClass: UserInterfaceSizeClass = .regular
            #else
            let sizeClass: UserInterfaceSizeClass = width < 600 ? .compact : .regular
            #endif
            let content = HomeDashboardView()
                .environment(store).environment(AnnouncementStore()).environment(KoraPresentationCoordinator())
                .environment(\.horizontalSizeClass, sizeClass)
                .environment(\.dynamicTypeSize, typeSize)
                .preferredColorScheme(.dark)
            #if os(macOS)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; session.invalidateAndCancel() }
            #else
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            // Phone windows can be shorter than the reference portrait fixture.
            // Let the actual scene propose its viewport; retain explicit split widths on iPad.
            let host = UIHostingController(rootView: content.frame(
                width: tablet ? width : nil, height: tablet ? height : nil))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; session.invalidateAndCancel() }
            #endif
            for _ in 0..<30 {
                if TodayHeldURLProtocol.hasPendingRequest { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(TodayHeldURLProtocol.hasPendingRequest, "Render must reach the held initial Home request")
            try await Task.sleep(for: .milliseconds(150))
            #if os(iOS)
            if typeSize.isAccessibilitySize {
                scrollToResults(in: host.view)
                try await Task.sleep(for: .milliseconds(100))
            }
            #endif
            capture(host, name: "Today loading \(Int(width))x\(Int(height)) \(typeSize)")
            TodayHeldURLProtocol.failPendingRequests()
            try await Task.sleep(for: .milliseconds(250))
            #if os(iOS)
            if typeSize.isAccessibilitySize {
                scrollToResults(in: host.view)
                try await Task.sleep(for: .milliseconds(100))
            }
            #endif
            capture(host, name: "Today failed retry \(Int(width))x\(Int(height)) \(typeSize)")
        }
    }

    #if os(macOS)
    private func capture<V: View>(_ host: NSHostingView<V>, name: String) {
        host.layoutSubtreeIfNeeded()
        guard let representation = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            XCTFail("Today snapshot unavailable"); return
        }
        host.cacheDisplay(in: host.bounds, to: representation)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(representation)
        let snapshot = XCTAttachment(image: image)
        snapshot.name = name; snapshot.lifetime = .keepAlways; add(snapshot)
    }
    #elseif os(iOS)
    private func scrollToResults(in view: UIView) {
        view.layoutIfNeeded()
        func scrolls(in view: UIView) -> [UIScrollView] {
            ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrolls(in: $0) }
        }
        guard let scroll = scrolls(in: view).filter({ $0.contentSize.height > $0.bounds.height })
            .max(by: { $0.contentSize.height < $1.contentSize.height }) else { return }
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x,
            y: scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom), animated: false)
    }

    private func capture<V: View>(_ host: UIHostingController<V>, name: String) {
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let snapshot = XCTAttachment(image: image)
        snapshot.name = name; snapshot.lifetime = .keepAlways; add(snapshot)
    }
    #endif
}

nonisolated private final class TodayHeldURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: [TodayHeldURLProtocol] = []
    static var hasPendingRequest: Bool { lock.withLock { !pending.isEmpty } }
    static var pendingSummaries: [TodayHeldURLProtocol] {
        lock.withLock { pending.filter { $0.request.url?.path == "/api/v1/agenda/today/summary" } }
    }
    static func reset() { lock.withLock { pending.removeAll() } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "today-presentation.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let url = request.url, url.path == "/api/v1/paging/capabilities" {
            let body = #"{"version":1,"defaultPageSize":50,"maxPageSize":100,"collections":["today-home","today-home-list-items","today-home-before-anchors"]}"#
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.lock.withLock { Self.pending.append(self) }
    }
    override func stopLoading() { Self.lock.withLock { Self.pending.removeAll { $0 === self } } }
    static func failPendingRequests() {
        let requests = lock.withLock { let requests = pending; pending.removeAll(); return requests }
        for entry in requests {
            let response = HTTPURLResponse(url: entry.request.url!, statusCode: 429, httpVersion: nil,
                                           headerFields: ["Retry-After": "5"])!
            entry.client?.urlProtocol(entry, didReceive: response, cacheStoragePolicy: .notAllowed)
            entry.client?.urlProtocol(entry, didLoad: Data(#"{"message":"Temporarily unavailable."}"#.utf8))
            entry.client?.urlProtocolDidFinishLoading(entry)
        }
    }
}
