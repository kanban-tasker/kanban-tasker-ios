import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

#if os(iOS)
/// A busy simulator can still be attaching the root after the render delay.
/// Never recycle a snapshot window in the middle of its appearance transition.
@MainActor
final class SnapshotHostingController<Content: View>: UIHostingController<Content> {
    private var appeared = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
    }

    func waitForAppearance() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !appeared && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(appeared, "The snapshot host never appeared")
    }
}
#endif

/// Offline visual fixtures: no authentication, purchases, writes or model calls.
@MainActor
final class ExpandedStylingPresentationTests: XCTestCase {
    // Bound each XCTest separately. The full phone matrix can otherwise exceed
    // the simulator's 120-second limit even when every snapshot succeeds.
    func testSecondarySurfacesInLightModeAtStandardTextSize() async throws {
        try await renderSecondarySurfaces(scheme: .light, accessibility: false)
    }

    func testSecondarySurfacesInLightModeAtAccessibilityTextSize() async throws {
        try await renderSecondarySurfaces(scheme: .light, accessibility: true)
    }

    func testSecondarySurfacesInDarkModeAtStandardTextSize() async throws {
        try await renderSecondarySurfaces(scheme: .dark, accessibility: false)
    }

    func testSecondarySurfacesInDarkModeAtAccessibilityTextSize() async throws {
        try await renderSecondarySurfaces(scheme: .dark, accessibility: true)
    }

    private func renderSecondarySurfaces(scheme: ColorScheme, accessibility: Bool) async throws {
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://styling.example.test")!
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(configuration: configuration)
        let billing = BillingStore(configuration: configuration)
        let todo = MicrosoftTodoStore()
        let chat = AIChatViewModel()
        let platform = KTPlatformContext.current(horizontalSizeClass: nil)
        #if os(macOS)
        let sizes: [(CGFloat, CGFloat, DynamicTypeSize)] = [(520, 680, .large), (680, 760, .accessibility3)]
        #else
        let sizes: [(CGFloat, CGFloat, DynamicTypeSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [(420, 820, .large), (800, 1000, .accessibility3)]
            : [(402, 820, .large), (402, 900, .accessibility3),
               (960, 640, .large), (640, 960, .large), (960, 640, .accessibility3)]
        #endif
        var item = TaskListItem.blank(listId: 7)
        item.title = "Review the release checklist"
        item.notes = "A visual-only fixture. No changes are saved."
        item.tags = "Release, Design"
        item.dueAt = Date(timeIntervalSince1970: 1_791_720_000)
        item.recurrenceKind = "Weekly"
        var workspace = Workspace.blank
        workspace.id = 7
        workspace.name = "Release planning workspace"
        workspace.description = "A bounded editor with readable labels and room for longer descriptions."
        let todoTask = MicrosoftTodoTask(externalListId: "fixture-list", externalListName: "Release planning",
            externalTaskId: "fixture-task", title: "Review the release checklist and accessibility notes",
            body: "A visual-only fixture with longer labels and dates. No changes are saved.",
            importance: "high", status: "notStarted", startAt: item.dueAt, dueAt: item.dueAt,
            reminderAt: item.dueAt, isReminderOn: true, checklistCount: 12, completedChecklistCount: 3)
        let announcement = AppAnnouncement(id: 7, title: "Scheduled maintenance notice",
            body: "This is an offline visual fixture. Your saved work remains available. A longer notice should wrap naturally without clipping its actions.",
            severity: "warning", placement: "banner", audience: "all", startsAt: Date(),
            endsAt: nil, dismissible: true, actionText: "Read more", actionUrl: "https://example.test",
            createdAt: Date(), updatedAt: nil)
        var surfaces: [(String, AnyView)] = [
            ("Import and integrations", AnyView(NavigationStack { Form { ImportIntegrationsSection() } })),
            ("To Do filters", AnyView(MicrosoftTodoFilterSheet(todo: todo))),
            ("To Do task detail", AnyView(MicrosoftTodoDetailSheet(task: todoTask, isBusy: false,
                onToggleCompleted: { _ in }, onImport: {}))),
            ("Personal required", AnyView(PersonalRequiredView(featureKey: "ai", action: {}).padding(20))),
            ("Kora settings", AnyView(KoraSettingsSheet(selectedBoardId: .constant(nil),
                boardScopeOwner: TaskEditorCatalogViewport(), suggestions: ["Summarize my work", "Find upcoming tasks"],
                hasConversation: false, pendingReservedCredits: 0, needsCreditTopUp: false, region: .available,
                newChat: {}, sendSuggestion: { _ in }, buyCredits: {}))),
            ("Kora history empty", AnyView(KoraHistorySheet(viewModel: chat, store: store, billing: billing,
                newChat: {}, selectConversation: { _, _ in }, deleteConversation: { _, _ in }))),
            ("Kora capabilities", AnyView(KoraCapabilitiesSheet())),
            ("Kora sharing", AnyView(KoraSharingSheet(
                permission: KoraSharingPermission(origin: configuration.apiBaseURL, account: "visual-fixture"),
                allowTitle: "Allow and send", allow: {}
            ))),
            ("Legal links", AnyView(NavigationStack { Form { Section("About") { AppLegalLinks() } } })),
            ("Billing email", AnyView(BillingEmailPicker(options: ["design@example.test", "billing@example.test"],
                selectedEmail: .constant("design@example.test"), isBusy: false, onCancel: {}, onSave: {}))),
            ("List item editor", AnyView(NavigationStack { ListItemEditorView(item: item) })),
            ("Workspace editor", AnyView(NavigationStack { WorkspaceEditorView(workspace: workspace, account: 0) })),
            ("Deletion recovery", AnyView(AccountDeletionRecoveryView(baseURL: configuration.apiBaseURL))),
            ("Announcement detail", AnyView(AppAnnouncementDetailSheet(announcement: announcement, dismissAnnouncement: {}))),
            ("Kora Markdown and task link", AnyView(ScrollView {
                VStack(spacing: 20) {
                    ChatBubble(message: AiChatMessage(role: .user, content: "Find the release checklist and summarize its next steps."), onCopy: { _ in }, onOpenTaskLink: { _ in })
                    ChatBubble(message: AiChatMessage(role: .assistant,
                        content: "## Release checklist\n\n**Next steps**\n\n- Review the design\n- Verify the checklist\n\n[Open release task](/workspaces/7/boards/8/tasks/9)\n\n`Ready for review`",
                        chargedCredits: 2), onCopy: { _ in }, onOpenTaskLink: { _ in })
                }.padding(20)
            })),
            ("Billing checking and unavailable", AnyView(ScrollView {
                VStack(spacing: 20) {
                    BillingAccessCheckingView()
                    BillingUnavailableNotice(message: "Your saved work has not changed. Try again when the connection is available.", retry: {})
                    EmptyStateView(icon: "magnifyingglass", title: "No matching tasks", message: "Try another search or adjust your filters.")
                }.padding(20)
            }))
        ]
        #if DEBUG
        surfaces.insert(("Developer connection", AnyView(DeveloperConnectionSheet(
            apiBaseURL: .constant("https://styling.example.test"), localUser: .constant("design@example.test"),
            isBusy: false, useLocalDevAuth: {}))), at: 4)
        #endif
        let layouts = sizes.filter { $0.2.isAccessibilitySize == accessibility }
        XCTAssertFalse(layouts.isEmpty, "Missing secondary surface layouts for this text size group")
        for (width, height, textSize) in layouts {
            #if os(macOS)
            // Only the content changes. Don't repeatedly take and relinquish
            // key-window focus for noninteractive appearance snapshots.
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            #endif
            for (name, surface) in surfaces {
                let content = surface.environment(store).environment(billing)
                    .environment(\.ktPlatformContext, platform)
                    .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
                    .environment(\.dynamicTypeSize, textSize)
                    .preferredColorScheme(scheme)
                    .frame(width: width, height: height)
                    .background(Color.ktGroupedBackground)
                    .environment(\.colorScheme, scheme)
                #if os(macOS)
                let host = NSHostingView(rootView: content)
                window.contentView = host
                #else
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                let host = SnapshotHostingController(rootView: content)
                window.rootViewController = host
                window.frame = CGRect(x: 0, y: 0, width: width, height: height)
                window.makeKeyAndVisible()
                host.view.frame = window.bounds
                #endif
                try await Task.sleep(for: .milliseconds(150))
                #if os(macOS)
                host.layoutSubtreeIfNeeded()
                let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: representation)
                let image = NSImage(size: host.bounds.size)
                image.addRepresentation(representation)
                #else
                try await host.waitForAppearance()
                host.view.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                #endif
                XCTAssertGreaterThan(image.size.width, 0)
                let shot = XCTAttachment(image: image)
                shot.name = "Secondary \(name) \(scheme) \(Int(width)) \(textSize)"
                shot.lifetime = .keepAlways
                add(shot)
                #if os(macOS)
                window.contentView = nil
                #else
                window.isHidden = true; window.rootViewController = nil
                #endif
            }
        }
    }
}
