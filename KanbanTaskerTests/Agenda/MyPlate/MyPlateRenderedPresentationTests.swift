import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class MyPlateRenderedPresentationTests: XCTestCase {
    func testFiltersWhileWaitingForSummary() async throws {
        let store = WorkspaceStore(configuration: .current)
        let content = MyPlateFilterSheet(boards: [], boardId: .constant(0), priority: .constant("All"),
            includeArchived: .constant(false), selectedBoardChoice: .constant(nil),
            selection: nil, isLoadingSummary: true, accountIdentity: "fixture", usesPaging: true)
            .environment(store)
            .preferredColorScheme(.dark)
        #if os(macOS)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 520, height: 560),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: content.frame(maxWidth: 390, maxHeight: 440))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif
        try await Task.sleep(for: .milliseconds(200))
        capture(host, name: "My Plate filters waiting for summary")
    }

    func testAdaptiveInitialLoadingAndFailureRendering() async throws {
        #if os(macOS)
        let sizes: [(CGFloat, CGFloat, DynamicTypeSize)] = [(500, 650, .large), (1000, 800, .large)]
        #else
        let sizes: [(CGFloat, CGFloat, DynamicTypeSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [(1024, 900, .large), (420, 740, .large), (1024, 900, .accessibility3)]
            : [(402, 780, .large), (402, 780, .accessibility3)]
        #endif
        for (width, height, typeSize) in sizes {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MyPlateHeldURLProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            var appConfiguration = AppConfiguration.current
            appConfiguration.apiBaseURL = URL(string: "https://plate-presentation.example.test")!
            let store = WorkspaceStore(configuration: appConfiguration)
            let auth = LocalDevAuthService(userName: "plate-fixture@example.test")
            store.authService = auth
            store.isSignedIn = true
            store.api = KanbanAPIClient(baseURL: appConfiguration.apiBaseURL, authService: auth, session: session)
            store.showAgendaAcrossWorkspaces = true
            store.selectedWorkspaceId = 7
            let content = MyPlateView()
                .environment(store).environment(AnnouncementStore()).environment(KoraPresentationCoordinator())
                .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
                .environment(\.dynamicTypeSize, typeSize)
                .preferredColorScheme(.dark)
            #if os(macOS)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            #else
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            let host = UIHostingController(rootView: content.frame(width: width, height: height))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            #endif
            for _ in 0..<30 {
                if MyPlateHeldURLProtocol.hasPendingRequest { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(MyPlateHeldURLProtocol.hasPendingRequest)
            try await Task.sleep(for: .milliseconds(150))
            #if os(iOS)
            if typeSize.isAccessibilitySize { scrollToBottom(host.view) }
            #endif
            capture(host, name: "My Plate loading \(Int(width)) \(typeSize)")
            MyPlateHeldURLProtocol.failPendingRequests()
            try await Task.sleep(for: .milliseconds(250))
            #if os(iOS)
            if typeSize.isAccessibilitySize { scrollToBottom(host.view) }
            #endif
            capture(host, name: "My Plate failure \(Int(width)) \(typeSize)")

        }
    }

    #if os(macOS)
    private func capture<V: View>(_ host: NSHostingView<V>, name: String) {
        host.layoutSubtreeIfNeeded()
        guard let representation = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            XCTFail("Snapshot unavailable"); return
        }
        host.cacheDisplay(in: host.bounds, to: representation)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(representation)
        let attachment = XCTAttachment(image: image)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    #else
    private func scrollToBottom(_ view: UIView) {
        view.layoutIfNeeded()
        func scrolls(_ view: UIView) -> [UIScrollView] {
            ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrolls)
        }
        guard let scroll = scrolls(view).filter({ $0.contentSize.height > $0.bounds.height })
            .max(by: { $0.contentSize.height < $1.contentSize.height }) else { return }
        scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom), animated: false)
    }

    private func capture<V: View>(_ host: UIHostingController<V>, name: String) {
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    #endif
}

nonisolated private final class MyPlateHeldURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: [MyPlateHeldURLProtocol] = []
    static var hasPendingRequest: Bool { lock.withLock { !pending.isEmpty } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "plate-presentation.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.lock.withLock { Self.pending.append(self) } }
    override func stopLoading() { Self.lock.withLock { Self.pending.removeAll { $0 === self } } }
    static func failPendingRequests() {
        let entries = lock.withLock { let entries = pending; pending.removeAll(); return entries }
        for entry in entries {
            let response = HTTPURLResponse(url: entry.request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "5"])!
            entry.client?.urlProtocol(entry, didReceive: response, cacheStoragePolicy: .notAllowed)
            entry.client?.urlProtocol(entry, didLoad: Data(#"{"message":"Temporarily unavailable."}"#.utf8))
            entry.client?.urlProtocolDidFinishLoading(entry)
        }
    }
}
