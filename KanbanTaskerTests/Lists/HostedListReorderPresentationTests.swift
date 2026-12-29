import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class HostedListReorderPresentationTests: XCTestCase {
    func testReorderDirectionsDistinguishWholeListEndsFromPagedWindowEdges() {
        let only = ListReorderDirectionAvailability(isFirst: true, isLast: true, hasEarlier: false, hasMore: false)
        XCTAssertFalse(only.canMoveUp)
        XCTAssertFalse(only.canMoveDown)
        let first = ListReorderDirectionAvailability(isFirst: true, isLast: false, hasEarlier: false, hasMore: true)
        XCTAssertFalse(first.canMoveUp)
        XCTAssertTrue(first.canMoveDown)
        let last = ListReorderDirectionAvailability(isFirst: false, isLast: true, hasEarlier: true, hasMore: false)
        XCTAssertTrue(last.canMoveUp)
        XCTAssertFalse(last.canMoveDown)
        let retained = ListReorderDirectionAvailability(isFirst: true, isLast: true, hasEarlier: true, hasMore: true)
        XCTAssertTrue(retained.canMoveUp)
        XCTAssertTrue(retained.canMoveDown)
        let middle = ListReorderDirectionAvailability(isFirst: false, isLast: false, hasEarlier: false, hasMore: false)
        XCTAssertTrue(middle.canMoveUp)
        XCTAssertTrue(middle.canMoveDown)
    }

    func testPresentationRequiresAConfiguredSelectedList() async {
        let api = HostedListsFixture(), viewport = configured(api)
        XCTAssertNil(HostedListReorderPresentation(viewport: viewport))
        await viewport.loadCatalog(query: "", selectedID: 1)
        let route = HostedListReorderPresentation(viewport: viewport)
        XCTAssertEqual(route?.listID, 1)
        XCTAssertEqual(route?.owner, viewport.owner)
        XCTAssertEqual(route?.selection, viewport.selectionIdentity)
        XCTAssertTrue(route?.isCurrent(in: viewport) == true)
        viewport.close()
        XCTAssertNil(HostedListReorderPresentation(viewport: viewport))
        XCTAssertFalse(route?.isCurrent(in: viewport) == true)
    }

    func testEveryOpeningHasStableAuthorityAndFreshPresentationIdentity() async throws {
        let api = HostedListsFixture(), viewport = configured(api)
        await viewport.loadCatalog(query: "", selectedID: 1)
        let first = try XCTUnwrap(HostedListReorderPresentation(viewport: viewport))
        let second = try XCTUnwrap(HostedListReorderPresentation(viewport: viewport))
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.owner, second.owner)
        XCTAssertTrue(first.isCurrent(in: viewport))
        viewport.choose(try XCTUnwrap(viewport.selected))
        XCTAssertFalse(first.isCurrent(in: viewport), "Even same-ID reselection retires an old sheet")
        let replacement = try XCTUnwrap(HostedListReorderPresentation(viewport: viewport))
        XCTAssertTrue(replacement.isCurrent(in: viewport))
        viewport.close()
    }

    func testReorderInitializationLoadsManualWindowIncludingCompletedWithoutWrites() async throws {
        let api = HostedListsFixture(), viewport = configured(api), order = HostedListsViewport()
        await viewport.loadCatalog(query: "", selectedID: 1)
        let route = try XCTUnwrap(HostedListReorderPresentation(viewport: viewport))
        await viewport.configureReorder(order, isCurrent: { route.isCurrent(in: viewport) })
        let window = try XCTUnwrap(order.windows[.manual])
        XCTAssertEqual(window.items.map(\.id), Array(1...50))
        XCTAssertTrue(window.items.contains(where: \.isCompleted))
        XCTAssertEqual(window.totalCount, 1000)
        XCTAssertNil(order.errorMessage)
        XCTAssertFalse(order.isLoading)
        XCTAssertEqual(api.writes, 0)
        order.close(); viewport.close()
    }

    func testInvalidatedPresentationCannotStartReadsOrWriteFromExistingOrder() async throws {
        let api = HostedListsFixture(), viewport = configured(api), order = HostedListsViewport()
        await viewport.loadCatalog(query: "", selectedID: 1)
        let route = try XCTUnwrap(HostedListReorderPresentation(viewport: viewport))
        await viewport.configureReorder(order, isCurrent: { route.isCurrent(in: viewport) })
        let row = try XCTUnwrap(order.windows[.manual]?.items.first)
        viewport.choose(try XCTUnwrap(viewport.selected))
        let reads = api.requests.count, headers = api.catalogRequests.count
        let rejected = HostedListsViewport()
        await viewport.configureReorder(rejected, isCurrent: { route.isCurrent(in: viewport) })
        XCTAssertTrue(rejected.windows.isEmpty)
        let moved = await order.move(row, direction: 1)
        XCTAssertFalse(moved)
        XCTAssertEqual(api.writes, 0)
        XCTAssertEqual(api.requests.count, reads)
        XCTAssertEqual(api.catalogRequests.count, headers)
        rejected.close(); order.close(); viewport.close()
    }

    func testHeldLoadCannotPublishAfterParentSelectionChanges() async throws {
        let api = HostedListsFixture(), viewport = configured(api), order = HostedListsViewport()
        await viewport.loadCatalog(query: "", selectedID: 1)
        let route = try XCTUnwrap(HostedListReorderPresentation(viewport: viewport))
        let selected = try XCTUnwrap(viewport.selected), gate = HostedListsGate()
        api.headerGate = gate
        let loading = Task { await viewport.configureReorder(order, isCurrent: { route.isCurrent(in: viewport) }) }
        defer { gate.release(); order.close(); viewport.close() }
        try await gate.waitUntilEntered()
        viewport.choose(selected)
        gate.release()
        await loading.value
        XCTAssertTrue(order.windows.isEmpty)
        XCTAssertFalse(order.isLoading)
        XCTAssertEqual(api.requests.count, 0)
        XCTAssertEqual(api.writes, 0)
    }

    func testReorderServiceRejectsReselectedParentWithoutRelyingOnViewGuard() async throws {
        let api = HostedListsFixture(), viewport = configured(api), order = HostedListsViewport()
        await viewport.loadCatalog(query: "", selectedID: 1)
        await viewport.configureReorder(order)
        let row = try XCTUnwrap(order.windows[.manual]?.items.first)
        viewport.choose(try XCTUnwrap(viewport.selected))
        let moved = await order.move(row, direction: 1)
        XCTAssertFalse(moved)
        XCTAssertEqual(api.writes, 0)
        order.close(); viewport.close()
    }

    func testFailedInitialLoadCanRetryWithoutLosingPresentationAuthority() async throws {
        let api = HostedListsFixture(), viewport = configured(api), order = HostedListsViewport()
        await viewport.loadCatalog(query: "", selectedID: 1)
        let route = try XCTUnwrap(HostedListReorderPresentation(viewport: viewport))
        api.headerError = .requestFailed(503, "fixture")
        await viewport.configureReorder(order, isCurrent: { route.isCurrent(in: viewport) })
        XCTAssertNotNil(order.errorMessage)
        XCTAssertTrue(order.windows.isEmpty)
        XCTAssertTrue(route.isCurrent(in: viewport))
        api.headerError = nil
        await order.refreshItems(query: "", showCompleted: true, manual: true)
        XCTAssertEqual(order.windows[.manual]?.items.count, 50)
        XCTAssertNil(order.errorMessage)
        XCTAssertEqual(api.writes, 0)
        order.close(); viewport.close()
    }

    /// Exercises real SwiftUI item-based presentation and its automatic loading
    /// task on the first opening and on reopen, not only the viewport in isolation.
    func testItemBasedSheetFirstOpeningAndReopenActuallyLoad() async throws {
        let api = HostedListsFixture(), viewport = configured(api)
        await viewport.loadCatalog(query: "", selectedID: 1)
        let state = ReorderSheetFixtureState()
        var manualReads = 0
        api.pageOverride = { query, _ in
            if query.bucket == .manual { manualReads += 1 }
            return nil
        }
        let root = Color.clear.sheet(item: Binding(get: { state.presentation }, set: { state.presentation = $0 }), onDismiss: {
            state.dismissals += 1
        }) { route in
            HostedListReorderSheet(viewport: viewport, presentation: route, onClose: {})
                .background(Color.ktGroupedBackground)
                .environment(\.colorScheme, .light)
                .preferredColorScheme(.light)
        }
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 760, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: root)
        window.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil); window.contentViewController = nil; viewport.close()
        }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; viewport.close() }
        #endif
        try await Task.sleep(for: .milliseconds(150))
        for opening in 1...2 {
            let previous = manualReads
            state.presentation = try XCTUnwrap(HostedListReorderPresentation(viewport: viewport))
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while manualReads == previous, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertGreaterThan(manualReads, previous, "Opening \(opening) must not silently skip its loading task")
            try await Task.sleep(for: .milliseconds(200))
            #if os(macOS)
            let sheet = try XCTUnwrap(window.attachedSheet)
            let content = try XCTUnwrap(sheet.contentView)
            XCTAssertGreaterThanOrEqual(content.bounds.width, 440)
            XCTAssertGreaterThanOrEqual(content.bounds.height, 320)
            if opening == 1 {
                sheet.setContentSize(NSSize(width: 620, height: 560))
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(content.bounds.width, 620, accuracy: 2)
            }
            content.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let image = NSImage(size: content.bounds.size); image.addRepresentation(bitmap)
            #else
            let presented = try XCTUnwrap(host.presentedViewController)
            presented.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: presented.view.bounds).image { _ in
                UIColor.systemBackground.resolvedColor(with: presented.traitCollection).setFill()
                UIRectFill(presented.view.bounds)
                presented.view.drawHierarchy(in: presented.view.bounds, afterScreenUpdates: true)
            }
            #endif
            let capture = XCTAttachment(image: image)
            capture.name = "List Reorder loaded opening \(opening)"
            capture.lifetime = .keepAlways; add(capture)
            state.presentation = nil
            // Do not reopen while SwiftUI is still completing dismissal.
            // A fixed animation delay flakes when other rendered tests compete
            // for the simulator's main thread.
            let dismissalDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while state.dismissals < opening, ContinuousClock.now < dismissalDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(state.dismissals, opening)
        }
        XCTAssertEqual(api.writes, 0)
        XCTAssertEqual(viewport.selected?.id, 1)
        XCTAssertTrue(viewport.owns(viewport.owner))
    }

    private func configured(_ api: HostedListsFixture) -> HostedListsViewport {
        let viewport = HostedListsViewport()
        viewport.configure(api: api, workspaceID: 9, context: "reorder fixture", ensureOwner: {}, acknowledge: {})
        return viewport
    }
}

@MainActor @Observable
private final class ReorderSheetFixtureState {
    var presentation: HostedListReorderPresentation?
    var dismissals = 0
}
