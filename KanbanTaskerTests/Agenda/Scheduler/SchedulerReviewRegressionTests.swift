import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class SchedulerReviewRegressionTests: XCTestCase {
    func testRetryControlsBecomeAvailableWhenCooldownEndsWithoutAnotherStateChange() async throws {
        var observed: [Bool] = []
        let state = SchedulerTestRetryState()
        let content = SchedulerRetryHarness(state: state) { observed.append($0) }
        try await withHost(content) { _ in
            for _ in 0..<100 where observed.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(observed, [false])
            // Start the cooldown only after the native host has laid out. Host
            // creation can be slower than a short test deadline on a busy runner.
            state.retryAt = Date().addingTimeInterval(0.5)
            try await Task.sleep(for: .seconds(1.2))
            XCTAssertEqual(observed, [false, true, false], "The controls must unlock at the deadline without a page refresh or another tap")
            state.retryAt = Date().addingTimeInterval(60)
            for _ in 0..<100 where observed.last != true {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(observed.last, true)
            state.retryAt = nil
            for _ in 0..<100 where observed.last != false {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(observed.last, false, "Replacing the projection must retire its old cooldown")
        }
    }

    func testLayoutSwitchKeepsHeldInitialReadAndPublishesGrid() async throws {
        let suite = "SchedulerLayoutSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(SchedulerDisplayStyle.agenda.rawValue, forKey: "scheduler.displayStyle")
        defer { defaults.removePersistentDomain(forName: suite) }
        SchedulerHeldReadProtocol.reset()
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [SchedulerHeldReadProtocol.self]
        let session = URLSession(configuration: transport)
        defer { session.invalidateAndCancel() }
        var configuration = AppConfiguration.current
        configuration.authMode = .microsoft
        configuration.apiBaseURL = URL(string: "https://scheduler-review.invalid")!
        let store = WorkspaceStore(configuration: configuration)
        let auth = LocalDevAuthService(userName: "scheduler-fixture@example.test")
        store.authService = auth
        store.isSignedIn = true
        store.selectedWorkspaceId = 7
        store.showAgendaAcrossWorkspaces = false
        store.api = KanbanAPIClient(baseURL: configuration.apiBaseURL, authService: auth, session: session)
        let content = SchedulerView(usesExistingNavigation: true)
            .environment(store).environment(AnnouncementStore()).environment(KoraPresentationCoordinator())
            .defaultAppStorage(defaults)
        try await withHost(content) { root in
            for _ in 0..<100 where SchedulerHeldReadProtocol.pendingCount == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(SchedulerHeldReadProtocol.pendingCount, 1)
            XCTAssertNil(self.horizontalScroll(in: root), "An explicitly saved Agenda preference must remain selected")
            defaults.set(SchedulerDisplayStyle.timeGrid.rawValue, forKey: "scheduler.displayStyle")
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(SchedulerHeldReadProtocol.cancelledReads, 0, "Layout must not cancel the initial read")
            XCTAssertEqual(SchedulerHeldReadProtocol.pendingCount, 1)
            SchedulerHeldReadProtocol.release()
            for _ in 0..<100 where self.horizontalScroll(in: root) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(self.horizontalScroll(in: root), "The held initial read must publish a usable Time Grid")
            XCTAssertEqual(SchedulerHeldReadProtocol.scheduleReads, 1, "Layout changes must not restart the same projection")
        }
    }

    func testWeekSelectionRepositionsWithoutRecreatingGrid() async throws {
        let calendar = Calendar.current
        let days = SchedulerGridLayout.days(containing: Date(), mode: .week, calendar: calendar)
        let selection = SchedulerTestDate(date: days[0])
        let content = SchedulerSelectionHarness(selection: selection)
        try await withHost(content) { root in
            try await Task.sleep(for: .milliseconds(200))
            let scroll = try XCTUnwrap(self.horizontalScroll(in: root))
            let initial = self.horizontalOffset(scroll)
            selection.date = days[4]
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertTrue(self.horizontalScroll(in: root) === scroll, "Same-week selection should preserve the grid instance")
            XCTAssertGreaterThan(self.horizontalOffset(scroll), initial + 500)
            selection.date = days[0]
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(self.horizontalOffset(scroll), initial, accuracy: 2)
        }
    }

    func testWeekSelectionScrollsAfterMidnightDSTGap() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Santiago"))
        calendar.firstWeekday = 1
        let transition = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-06T12:00:00Z"))
        let first = calendar.startOfDay(for: transition)
        let later = calendar.startOfDay(for: try XCTUnwrap(calendar.date(byAdding: .day, value: 4, to: first)))
        let selection = SchedulerTestDate(date: first)
        let content = SchedulerSelectionHarness(selection: selection).environment(\.calendar, calendar)
        try await withHost(content) { root in
            try await Task.sleep(for: .milliseconds(200))
            let scroll = try XCTUnwrap(self.horizontalScroll(in: root))
            let initial = self.horizontalOffset(scroll)
            selection.date = later
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertTrue(self.horizontalScroll(in: root) === scroll)
            XCTAssertGreaterThan(self.horizontalOffset(scroll), initial + 500,
                                 "Selected midnight must match the rendered day's scroll identity after the gap")
        }
    }

    #if os(macOS)
    private typealias PlatformView = NSView
    private typealias PlatformScroll = NSScrollView
    #else
    private typealias PlatformView = UIView
    private typealias PlatformScroll = UIScrollView
    #endif

    private func descendants(_ view: PlatformView) -> [PlatformView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
    private func horizontalScroll(in root: PlatformView) -> PlatformScroll? {
        descendants(root).compactMap { $0 as? PlatformScroll }.first {
            descendants($0).contains { $0 is PlatformScroll }
        }
    }
    private func horizontalOffset(_ scroll: PlatformScroll) -> CGFloat {
        #if os(macOS)
        scroll.contentView.bounds.minX
        #else
        scroll.contentOffset.x
        #endif
    }

    private func withHost<V: View>(_ content: V, action: (PlatformView) async throws -> Void) async throws {
        #if os(macOS)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 375, height: 720),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close(); window.contentView = nil }
        try await action(host)
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: content)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 720)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await action(host.view)
        #endif
    }
}

@MainActor @Observable
private final class SchedulerTestRetryState {
    var retryAt: Date?
}

private struct SchedulerRetryHarness: View {
    let state: SchedulerTestRetryState
    let changed: (Bool) -> Void
    var body: some View {
        SchedulerRetryControls(retryAt: state.retryAt) { coolingDown in
            Button("Refresh schedule") {}
                .disabled(coolingDown)
                .onChange(of: coolingDown, initial: true) { _, value in changed(value) }
        }
    }
}

@MainActor @Observable
private final class SchedulerTestDate {
    var date: Date
    init(date: Date) { self.date = date }
}

private struct SchedulerSelectionHarness: View {
    let selection: SchedulerTestDate
    var body: some View {
        SchedulerTimeGrid(entries: [], mode: .week, selectedDate: selection.date, selectDay: { _ in }, open: { _ in })
    }
}

nonisolated private final class SchedulerHeldReadProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: [SchedulerHeldReadProtocol] = []
    nonisolated(unsafe) private static var cancelled = 0
    nonisolated(unsafe) private static var reads = 0
    static var pendingCount: Int { lock.withLock { pending.count } }
    static var cancelledReads: Int { lock.withLock { cancelled } }
    static var scheduleReads: Int { lock.withLock { reads } }
    static func reset() { lock.withLock { pending = []; cancelled = 0; reads = 0 } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "scheduler-review.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url!.path.hasSuffix("capabilities") { respond(SchedulerFixture.capabilities) }
        else if request.url!.path.hasSuffix("/schedule") {
            Self.lock.withLock { Self.reads += 1; Self.pending.append(self) }
        } else if request.url!.path.hasSuffix("/days") {
            respond(#"{"projectionId":"11111111-1111-1111-1111-111111111111","collectionVersion":"one","days":[]}"#)
        } else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)) }
    }
    override func stopLoading() {
        Self.lock.withLock {
            if Self.pending.contains(where: { $0 === self }) { Self.cancelled += 1 }
            Self.pending.removeAll { $0 === self }
        }
    }
    static func release() {
        let requests = lock.withLock { let requests = pending; pending = []; return requests }
        for entry in requests {
            entry.respond(#"{"projectionId":"11111111-1111-1111-1111-111111111111","collectionVersion":"one","items":[],"totalCount":0,"nextCursor":null,"isAnchoredWindow":false}"#)
        }
    }
    private func respond(_ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
