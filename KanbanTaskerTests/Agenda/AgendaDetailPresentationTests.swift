import SwiftUI
import XCTest

@testable import KanbanTasker

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

@MainActor
final class AgendaDetailPresentationTests: XCTestCase {
    func testPassiveWrappedTagsUseIntrinsicHeightsAndFivePointGaps() {
        for typeSize in [DynamicTypeSize.large, .accessibility3] {
            let chip = TagChip(name: "Release checklist", color: .purple, isCompact: true)
                .frame(width: 180)
                .environment(\.dynamicTypeSize, typeSize)

            let wrapped = FlowLayout(spacing: 5, constrainToWidth: true) {
                chip
                chip
                chip
            }
            .frame(width: 200)

            #if os(macOS)
                let chipSize = NSHostingView(rootView: chip).fittingSize
                let wrappedSize = NSHostingView(rootView: wrapped).fittingSize
            #else
                let proposal = CGSize(width: 200, height: 1_000)
                let chipSize = UIHostingController(rootView: chip).sizeThatFits(in: proposal)
                let wrappedSize = UIHostingController(rootView: wrapped).sizeThatFits(in: proposal)
            #endif

            XCTAssertEqual(wrappedSize.width, 200, accuracy: 1)
            XCTAssertEqual(wrappedSize.height, 3 * chipSize.height + 10, accuracy: 1)
            if typeSize == .large {
                XCTAssertLessThan(chipSize.height, 44, "Passive tags must not inherit interactive row padding")
            }
        }
    }

    func testCompactAndDetailedAdaptiveCards() async throws {
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://agenda-render.example.test")!
        let store = WorkspaceStore(configuration: configuration)
        store.authService = TagPresentationFixtureAuth()
        store.isSignedIn = true
        store.selectedWorkspaceId = 7

        var task = KanbanTask.blank(boardId: 2, columnName: "In Progress")
        task.id = 9
        task.workspaceId = 7
        task.title = "Prepare the release checklist"
        task.description = "Confirm all three Apple layouts and preserve existing task behavior."
        task.checklistCount = 5
        task.completedChecklistCount = 2
        task.tags = "Release,Design,Accessibility,Testing"
        task.tagDisplay = task.tagList.enumerated().map {
            TagDisplay(workspaceId: 7, rawName: $0.element, tagId: $0.offset + 1, name: $0.element, colorHex: "#8000FF")
        }

        // Prime the shared preview without making live API requests.
        store.configureAgendaChecklist()
        store.agendaChecklist.configure(
            owner: store.agendaChecklistIdentity,
            read: { key, _ in
                if key.taskID == 10 { try await Task.sleep(for: .seconds(60)) }
                return TaskStepPage(
                    items: (1...3).map {
                        TaskStep(
                            id: $0, taskId: key.taskID,
                            title: $0 == 2
                                ? "Check longer checklist text wraps cleanly at narrow widths and larger Dynamic Type sizes"
                                : "Review step \($0)",
                            isComplete: $0 < 3, position: $0)
                    }, nextCursor: "more", collectionVersion: "render", totalCount: 5,
                    isAnchoredWindow: false, stepCounts: .init(completedCount: 2))
            }, save: { _, step in step })

        let registration = UUID()
        store.agendaChecklist.register(
            registration, key: .init(workspaceID: 7, taskID: 9), revision: store.taskDataRevision)
        for _ in 0..<100 where store.agendaChecklist.entries.values.contains(where: { $0.isLoading }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        var loadingTask = task
        loadingTask.id = 10
        store.agendaChecklist.register(UUID(), key: .init(workspaceID: 7, taskID: 10), revision: store.taskDataRevision)

        for width in [CGFloat(320), 420, 800] {
            for mode in ["Compact", "Detailed", "Loading"] {
                let detailed = mode != "Compact"
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    let scheme: ColorScheme = width == 800 ? .dark : .light
                    let content = ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            AgendaDetailMenu(detailed: .constant(detailed))
                            CompactTaskRowView(
                                task: mode == "Loading" ? loadingTask : task,
                                boardName: "Apple release", tagCatalog: [], detailed: detailed, onOpen: {})
                        }
                        .padding(16)
                    }
                    .frame(width: width, height: 850)
                    .background(Color.ktGroupedBackground)
                    .environment(store)
                    .environment(\.dynamicTypeSize, typeSize)
                    .environment(\.colorScheme, scheme)
                    .preferredColorScheme(scheme)

                    #if os(macOS)
                        let host = NSHostingView(rootView: content)
                        let window = NSWindow(
                            contentRect: NSRect(x: 100, y: 100, width: width, height: 850),
                            styleMask: [.titled], backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        window.contentView = host
                        window.makeKeyAndOrderFront(nil)
                        defer {
                            window.orderOut(nil)
                            window.contentView = nil
                        }
                    #else
                        let scene = try XCTUnwrap(
                            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                        let host = UIHostingController(rootView: content)
                        let window = UIWindow(windowScene: scene)
                        window.frame = CGRect(x: 0, y: 0, width: width, height: 850)
                        window.rootViewController = host
                        window.makeKeyAndVisible()
                        host.view.frame = window.bounds
                        defer {
                            window.isHidden = true
                            window.rootViewController = nil
                        }
                    #endif
                    try await Task.sleep(for: .milliseconds(120))
                    #if os(macOS)
                        host.layoutSubtreeIfNeeded()
                        let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: representation)
                        let image = NSImage(size: host.bounds.size)
                        image.addRepresentation(representation)
                    #else
                        host.view.layoutIfNeeded()
                        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                        }
                    #endif

                    let capture = XCTAttachment(image: image)
                    capture.name = "Agenda \(mode) \(Int(width)) \(typeSize)"
                    capture.lifetime = .keepAlways
                    add(capture)
                    XCTAssertEqual(store.visibleTagMetadata.registrationCount, 0)
                }
            }
        }

        store.agendaChecklist.close()
    }
}
