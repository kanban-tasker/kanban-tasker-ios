import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

/// Pure presentation fixtures: callbacks never change live tasks or integrations.
@MainActor
final class InteractionTargetPresentationTests: XCTestCase {
    func testSearchClearTargetStaysStableWhenTheQueryBecomesEmpty() {
        for size in [DynamicTypeSize.large, .accessibility3] {
            let visible = fittingSize(ItemSearchClearButton(isVisible: true, clear: {})
                .environment(\.dynamicTypeSize, size))
            let empty = fittingSize(ItemSearchClearButton(isVisible: false, clear: {})
                .environment(\.dynamicTypeSize, size))
            XCTAssertGreaterThanOrEqual(visible.width, 44)
            XCTAssertGreaterThanOrEqual(visible.height, 44)
            XCTAssertEqual(visible.width, empty.width, accuracy: 1)
            XCTAssertEqual(visible.height, empty.height, accuracy: 1)
        }
    }

    func testCompactGlyphsReserveNonoverlappingMinimumTargets() {
        for glyphSize: CGFloat in [28, 32, 34] {
            let label = Image(systemName: "circle")
                .frame(width: glyphSize, height: glyphSize)
                .ktMinimumInteractionTarget()
            let size = fittingSize(label)
            XCTAssertEqual(size.width, 44, accuracy: 1)
            XCTAssertEqual(size.height, 44, accuracy: 1)
        }
    }

    func testMinimumTargetDoesNotCapLargeText() {
        let label = Text("Show more checklist items")
            .font(.headline)
            .environment(\.dynamicTypeSize, .accessibility3)
            .ktMinimumInteractionTarget()
        let size = fittingSize(label)
        XCTAssertGreaterThanOrEqual(size.width, 44)
        XCTAssertGreaterThanOrEqual(size.height, 44)
    }

    func testChecklistRowHasARealMinimumHeightWithoutDecorativeGrowth() {
        let preview = ChecklistStepPreview(steps: Array(steps.prefix(1)), limit: 3,
            isExpanded: .constant(false), onToggle: { _ in })
        let size = fittingSize(preview)
        XCTAssertGreaterThanOrEqual(size.height, 44)
        XCTAssertLessThanOrEqual(size.height, 50)
    }

    func testChecklistAddsOneTouchTargetPerStepWithoutExtraGaps() {
        func height(_ count: Int) -> CGFloat {
            fittingSize(ChecklistStepPreview(steps: Array(steps.prefix(count)), limit: 3,
                isExpanded: .constant(false), onToggle: { _ in })).height
        }

        XCTAssertEqual(height(3) - height(1), 2 * 44, accuracy: 1)
    }

    func testSecondaryControlsRenderAtAdaptiveWidthsAndLargeText() async throws {
        let todo = MicrosoftTodoTask(externalListId: "fixture-list", externalListName: "Release planning",
            externalTaskId: "fixture-task", title: "Review the release checklist", body: "Offline presentation fixture.",
            importance: "high", status: "notStarted", isReminderOn: false,
            checklistCount: 4, completedChecklistCount: 1)
        let announcement = AppAnnouncement(id: 7, title: "Scheduled maintenance",
            body: String(repeating: "Your saved work remains available. ", count: 8),
            severity: "info", placement: "banner", audience: "all", startsAt: Date(), endsAt: nil,
            dismissible: true, actionText: "Service status", actionUrl: "https://example.test",
            createdAt: Date(), updatedAt: nil)
        for width: CGFloat in [320, 420, 800] {
            for scheme in [ColorScheme.light, .dark] {
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    let content = VStack(alignment: .leading, spacing: 20) {
                        ChecklistStepPreview(steps: steps, limit: 3,
                            isExpanded: .constant(false), onToggle: { _ in })
                        MicrosoftTodoTaskRow(task: todo, isSelected: true, isBusy: false,
                            onOpen: {}, onImport: {}, onSelected: { _ in }, onCompleted: { _ in })
                        AppAnnouncementBannerView(announcement: announcement, dismiss: {}, showDetails: {})
                    }
                    .padding(16)
                    .frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(Color.ktGroupedBackground)
                    .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, typeSize)
                    #if os(macOS)
                    // ImageRenderer cannot draw AppKit's native borderless buttons.
                    // Mount a real window rather than accepting its yellow placeholders.
                    let host = NSHostingView(rootView: content)
                    let size = host.fittingSize
                    let window = NSWindow(contentRect: NSRect(x: 100, y: 100,
                        width: width, height: size.height), styleMask: [.titled, .resizable],
                        backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.contentView = host
                    window.makeKeyAndOrderFront(nil)
                    defer { window.close(); window.contentView = nil }
                    try await Task.sleep(for: .milliseconds(150))
                    host.layoutSubtreeIfNeeded()
                    let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: representation)
                    let image = NSImage(size: host.bounds.size)
                    image.addRepresentation(representation)
                    #else
                    let renderer = ImageRenderer(content: content)
                    let image = try XCTUnwrap(renderer.uiImage)
                    #endif
                    XCTAssertEqual(image.size.width, width, accuracy: 1)
                    let shot = XCTAttachment(image: image)
                    shot.name = "Touch controls \(Int(width)) \(scheme) \(typeSize)"
                    shot.lifetime = .keepAlways; add(shot)
                }
            }
        }
    }

    private var steps: [TaskStep] {
        (1...4).map { id in
            TaskStep(id: id, taskId: 7, title: id == 1 ? "Review the checklist" : "Confirm release item \(id)",
                isComplete: id == 1, position: id, completedAt: nil)
        }
    }

    private func fittingSize<V: View>(_ view: V) -> CGSize {
        #if os(macOS)
        NSHostingView(rootView: view).fittingSize
        #else
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 800, height: 1_000))
        #endif
    }
}
