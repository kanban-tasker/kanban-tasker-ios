import SwiftUI
import XCTest
@testable import KanbanTasker

@MainActor final class BoardDragPreviewTests: XCTestCase {
    #if os(macOS)
    func testDetailedChecklistSnapshotMatchesAtTopAndLowerInColumn() async throws {
        let store = WorkspaceStore()
        store.authService = TagPresentationFixtureAuth()
        store.isSignedIn = true
        store.selectedWorkspaceId = 7
        defer { store.isSignedIn = false; store.agendaChecklist.close() }
        let task = try JSONDecoder().decode(KanbanTask.self, from: Data(#"{"id":42,"boardId":3,"title":"Detailed task","description":"Ordering fixture","category":"Open","positionKey":1,"checklistCount":5,"completedChecklistCount":1,"workspaceId":7}"#.utf8))
        let key = AgendaChecklistCache.Key(workspaceID: 7, taskID: 42)
        store.agendaChecklist.configure(owner: store.agendaChecklistIdentity, read: { _, _ in
            TaskStepPage(items: (1...3).map {
                TaskStep(id: $0, taskId: 42, title: "Checklist row \($0)", isComplete: $0 == 1, position: $0)
            }, nextCursor: "more", collectionVersion: "v1", totalCount: 5,
            isAnchoredWindow: false, stepCounts: .init(completedCount: 1))
        }, save: { _, step in step })
        store.agendaChecklist.register(UUID(), key: key, revision: store.taskDataRevision)
        for _ in 0..<100 where store.agendaChecklist.entries[key]?.total == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.agendaChecklist.entries[key]?.items.count, 3)

        var baselineSize: CGSize?
        var baselineGreenY: CGFloat?
        for preceding in [0, 4, 6] {
            let capture = BoardCardCapture()
            let card = TaskCardView(task: task, tagCatalog: [], showsColumn: false,
                detailed: true, checklistVisibility: false, onOpen: {})
                .contextMenu { Button("Move to Column") {} }
            let host = NSHostingView(rootView:
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(0..<preceding, id: \.self) { _ in Color.gray.frame(height: 90) }
                        BoardMacCardHost(content: card, capture: capture)
                            .frame(width: 280)
                            .clipped()
                    }
                }
                .frame(width: 280, height: 700)
                .environment(store)
                .environment(\.colorScheme, .dark)
            )
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 280, height: 700),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            let originalSize = try XCTUnwrap(capture.view).bounds.size
            let image = try XCTUnwrap(capture.snapshot())
            XCTAssertEqual(image.size.width, originalSize.width, accuracy: 1)
            XCTAssertEqual(image.size.height, originalSize.height, accuracy: 1,
                "Capturing must not resize the mounted card")
            if let baselineSize {
                XCTAssertEqual(image.size.height, baselineSize.height, accuracy: 1)
                XCTAssertEqual(image.size.width, baselineSize.width, accuracy: 1)
            } else {
                baselineSize = image.size
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            var greenPixels = 0
            var greenYTotal: CGFloat = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<min(bitmap.pixelsWide, 80) {
                    let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    if color.greenComponent > color.redComponent + 0.2 && color.greenComponent > color.blueComponent + 0.1 {
                        greenPixels += 1
                        greenYTotal += CGFloat(y)
                    }
                }
            }
            XCTAssertGreaterThan(greenPixels, 40, "Completed checklist must be captured below \(preceding) cards")
            let greenY = greenYTotal / CGFloat(max(1, greenPixels)) / CGFloat(bitmap.pixelsHigh)
            if let baselineGreenY {
                XCTAssertEqual(greenY, baselineGreenY, accuracy: 0.01,
                    "Checklist position must not stretch when capturing a lower card")
            } else {
                baselineGreenY = greenY
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "Detailed card below \(preceding) rows"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testSnapshotIncludesBottomContentOfCardLowerInScrolledColumn() async throws {
        let capture = BoardCardCapture()
        let card = VStack(spacing: 0) {
            Color.red.frame(height: 60)
            Color.green.frame(height: 100)
            Color.blue.frame(height: 60)
        }
        let host = NSHostingView(rootView:
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(0..<6) { _ in Color.gray.frame(height: 90) }
                    BoardMacCardHost(content: card, capture: capture)
                        .frame(width: 280)
                }
            }.frame(width: 280, height: 700)
        )
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 280, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()

        let image = try XCTUnwrap(capture.snapshot())
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        var bluePixels = 0
        for y in 0..<bitmap.pixelsHigh {
            let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB))
            if color.blueComponent > color.redComponent + 0.3 && color.blueComponent > color.greenComponent + 0.2 && color.alphaComponent > 0.9 {
                bluePixels += 1
            }
        }
        XCTAssertGreaterThan(bluePixels, 30, "The lower part of the card must not be blank in its drag snapshot")
        let attachment = XCTAttachment(image: image)
        attachment.name = "Lower card snapshot"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMountedCardSnapshotPreservesExpandedContentAndDoesNotChangeAfterCapture() async throws {
        let capture = BoardCardCapture()
        let expansion = DragPreviewExpansionFixture()
        let root = BoardMacCardHost(content: DragPreviewCardFixture(expansion: expansion), capture: capture)
            .frame(width: 280)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 280, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let compact = try XCTUnwrap(capture.snapshot())
        expansion.expanded = true
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let expanded = try XCTUnwrap(capture.snapshot())
        XCTAssertGreaterThan(expanded.size.height, compact.size.height)
        XCTAssertLessThan(expanded.size.height, 600)
        XCTAssertEqual(expanded.size.width, 280, accuracy: 1)
        let frozen = try XCTUnwrap(expanded.tiffRepresentation)

        expansion.expanded = false
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(expanded.tiffRepresentation, frozen, "The dragged image cannot collapse with the source")
        let attachment = XCTAttachment(image: expanded)
        attachment.name = "Frozen expanded checklist drag card"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testDragImageRetainedAcrossHoverAndRetiredAfterDrop() throws {
        var state = KanbanTaskMacDropState()
        let payload = KanbanTaskDragPayload(workspaceId: 1, boardId: 2, taskId: 3, sourceColumnId: 4)
        let image = NSImage(size: CGSize(width: 280, height: 340))
        state.beginDrag(payload, trace: KanbanDropDiagnostics.begin(taskID: 3, sourceColumnID: 4), cardSize: image.size)
        state.setPreviewImage(image, for: payload)
        let id = try XCTUnwrap(state.acceptableDrag?.id)
        XCTAssertTrue(state.updateTarget(dragID: id, target: .init(columnID: 5, beforeTaskID: nil)))
        XCTAssertTrue(state.acceptableDrag?.previewImage === image)
        XCTAssertTrue(state.claim(dragID: id))
        XCTAssertNil(state.acceptableDrag, "Accepted drops remove the overlay in the optimistic move transaction")
        state.completeTransfer(dragID: id)
        XCTAssertNil(state.activeDrag)
    }
    #endif

    func testPlaceholderKeepsMeasuredSizeAcrossAppearanceAndAccessibilitySettings() throws {
        for height: CGFloat in [64, 175.25] {
            for scheme in [ColorScheme.light, .dark] {
                for textSize in [DynamicTypeSize.large, .accessibility5] {
                    let renderer = ImageRenderer(content:
                        BoardDragPlaceholder(height: height)
                            .frame(width: 288)
                            .environment(\.colorScheme, scheme)
                            .environment(\.dynamicTypeSize, textSize)
                            .background(scheme == .dark ? Color.black : Color.white)
                    )
                    #if os(macOS)
                    let image = try XCTUnwrap(renderer.nsImage)
                    #else
                    let image = try XCTUnwrap(renderer.uiImage)
                    #endif
                    XCTAssertEqual(image.size.width, 288, accuracy: 1)
                    XCTAssertEqual(image.size.height, height, accuracy: 1,
                        "Decorative slot must reserve the measured card size, not a text-dependent estimate")
                    let capture = XCTAttachment(image: image)
                    capture.name = "Drag slot \(height) \(scheme) \(textSize)"
                    capture.lifetime = .keepAlways
                    add(capture)
                }
            }
        }
    }

    private let frames: [Int: CGRect] = [
        1: CGRect(x: 0, y: 10.25, width: 280, height: 120.5),
        2: CGRect(x: 0, y: 139.75, width: 280, height: 210.25),
        3: CGRect(x: 0, y: 359, width: 280, height: 80.5)
    ]

    func testFirstBetweenLastUseFractionalMountedGeometry() {
        XCTAssertEqual(slot(y: 10), .before(1))
        XCTAssertEqual(slot(y: 200), .before(2))
        XCTAssertEqual(slot(y: 360), .before(3))
        XCTAssertEqual(slot(y: 430), .end)
    }

    func testMissingMountedTailNeverMeansAppend() {
        XCTAssertNil(slot(y: 500, frames: [1: frames[1]!]))
        XCTAssertNil(slot(y: 300, frames: [3: frames[3]!]))
    }

    func testPartialWindowRejectsUnprovenEdgesButKeepsInterior() {
        XCTAssertNil(slot(y: 0, earlier: true))
        XCTAssertNil(slot(y: 500, more: true))
        XCTAssertEqual(slot(y: 200, earlier: true, more: true), .before(2))
    }

    func testOccupiedSlotStaysStableAboveOriginalTailBottom() {
        let occupied = CGRect(x: 0, y: 250.5, width: 280, height: 220.5)
        XCTAssertEqual(slot(y: 260, current: .end, placeholder: occupied), .end)
        XCTAssertEqual(slot(y: 100, current: .end, placeholder: occupied), .before(2))
    }

    func testSourceRemovedGeometryExposesNeighborsAndIgnoresHiddenSource() {
        let projected: [Int: CGRect] = [
            1: CGRect(x: 0, y: 10, width: 280, height: 0),
            2: CGRect(x: 0, y: 10.25, width: 280, height: 210.25),
            3: CGRect(x: 0, y: 229.5, width: 280, height: 80.5)
        ]
        XCTAssertEqual(slot(y: 40, source: 1, frames: projected), .before(2))
        XCTAssertEqual(slot(y: 240, source: 1, frames: projected), .before(3))
    }

    func testEmptyAndOnlySourceHaveARealSlotUnlessWindowIsPartial() {
        XCTAssertEqual(BoardDragPreviewGeometry.slot(ids: [], sourceID: 9, frames: [:], y: 20,
            hasEarlier: false, hasMore: false, current: nil, placeholder: nil), .end)
        XCTAssertEqual(BoardDragPreviewGeometry.slot(ids: [1], sourceID: 1, frames: [:], y: 20,
            hasEarlier: false, hasMore: false, current: nil, placeholder: nil), .end)
        XCTAssertNil(BoardDragPreviewGeometry.slot(ids: [], sourceID: 1, frames: [:], y: 20,
            hasEarlier: false, hasMore: true, current: nil, placeholder: nil))
    }

    func testOriginalNeighborsAreNoOpNotSecondMove() {
        XCTAssertTrue(BoardDragPreviewGeometry.isNoOp(sourceColumn: 1, destinationColumn: 1,
            sourceID: 2, ids: [1, 2, 3], slot: .before(3)))
        XCTAssertTrue(BoardDragPreviewGeometry.isNoOp(sourceColumn: 1, destinationColumn: 1,
            sourceID: 3, ids: [1, 2, 3], slot: .end))
        XCTAssertFalse(BoardDragPreviewGeometry.isNoOp(sourceColumn: 1, destinationColumn: 2,
            sourceID: 2, ids: [1, 2, 3], slot: .before(3)))
    }

    func testHoverStatePreservesPayloadAndSingleClaimAcrossCancellationAndLateCompletion() throws {
        var state = KanbanTaskMacDropState()
        let payload = KanbanTaskDragPayload(workspaceId: 1, boardId: 2, taskId: 3, sourceColumnId: 4)
        let size = CGSize(width: 279.5, height: 175.25)
        state.beginDrag(payload, trace: KanbanDropDiagnostics.begin(taskID: 3, sourceColumnID: 4), cardSize: size)
        let original = try XCTUnwrap(state.acceptableDrag)
        for id in 10...30 {
            XCTAssertTrue(state.updateTarget(dragID: original.id,
                target: KanbanTaskMacDropTarget(columnID: 5, beforeTaskID: id)))
            XCTAssertEqual(state.acceptableDrag?.payload, payload)
            XCTAssertEqual(state.acceptableDrag?.cardSize, size)
        }
        state.clearTarget(columnID: 5)
        XCTAssertNil(state.visualTarget)
        XCTAssertTrue(state.claim(dragID: original.id))
        XCTAssertFalse(state.claim(dragID: original.id))
        state.beginDrag(payload, trace: original.trace, cardSize: size)
        let next = state.acceptableDrag
        state.completeTransfer(dragID: original.id)
        XCTAssertEqual(state.acceptableDrag, next)
    }

    private func slot(y: CGFloat, source: Int = 99, frames override: [Int: CGRect]? = nil,
                      earlier: Bool = false, more: Bool = false, current: BoardDragSlot? = nil,
                      placeholder: CGRect? = nil) -> BoardDragSlot? {
        BoardDragPreviewGeometry.slot(ids: [1, 2, 3], sourceID: source, frames: override ?? frames,
            y: y, hasEarlier: earlier, hasMore: more, current: current, placeholder: placeholder)
    }
}

#if os(macOS)
@MainActor @Observable
private final class DragPreviewExpansionFixture {
    var expanded = false
}

private struct DragPreviewCardFixture: View {
    var expansion: DragPreviewExpansionFixture

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Detailed task").font(.headline)
            Text("Checklist · 1/5")
            ForEach(0..<(expansion.expanded ? 5 : 3), id: \.self) { index in
                Label("Checklist row \(index + 1)", systemImage: index == 0 ? "checkmark.circle.fill" : "circle")
                    .frame(minHeight: 44)
            }
            Text(expansion.expanded ? "Show fewer" : "+2 more checklist items")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ktSecondaryGroupedBackground)
    }
}
#endif
