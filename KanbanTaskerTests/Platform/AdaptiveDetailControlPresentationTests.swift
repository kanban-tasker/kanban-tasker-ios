import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class AdaptiveDetailControlPresentationTests: XCTestCase {
    func testAccessibilityCatalogChoiceExpandsInsteadOfTruncatingAndKeepsBusyGeometry() {
        for width: CGFloat in [300, 420, 760] {
            let row = TaskEditorCatalogSelectionRow(title: "Board",
                value: "Release planning and cross-platform acceptance workspace", action: {})
                .frame(width: width)
                .environment(\.dynamicTypeSize, .accessibility3)
            let ready = fittingSize(row)
            let disabled = fittingSize(row.disabled(true))
            XCTAssertEqual(ready.width, width, accuracy: 1)
            let normal = fittingSize(TaskEditorCatalogSelectionRow(title: "Board",
                value: "Release planning and cross-platform acceptance workspace", action: {})
                .frame(width: width).environment(\.dynamicTypeSize, .large))
            // AppKit's semantic fonts do not use UIKit's accessibility point sizes.
            XCTAssertGreaterThanOrEqual(ready.height, 44)
            XCTAssertGreaterThanOrEqual(ready.height, normal.height)
            if width == 300 { XCTAssertGreaterThan(ready.height, normal.height) }
            XCTAssertEqual(ready.height, disabled.height, accuracy: 1)
        }
    }

    func testLargeTextFilterSeparatesItsLabelAndNativePicker() {
        let content = FilterSheetRow(title: "Priority", systemImage: "flag") {
            Text("All priorities").fixedSize()
        }
        .frame(width: 300)
        let normal = fittingSize(content.environment(\.dynamicTypeSize, .large))
        let accessible = fittingSize(content.environment(\.dynamicTypeSize, .accessibility3))
        XCTAssertGreaterThan(accessible.height, normal.height * 2)
        XCTAssertEqual(accessible.width, 300, accuracy: 1)
    }

    func testKoraRowKeepsItsIndependentActionTargetWhileDeleting() {
        let chat = conversation
        for width: CGFloat in [300, 680] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                let ready = fittingSize(KoraConversationRow(conversation: chat, isSelected: true,
                    isDeleting: false, select: {}, delete: {})
                    .frame(width: width).environment(\.dynamicTypeSize, typeSize))
                let deleting = fittingSize(KoraConversationRow(conversation: chat, isSelected: true,
                    isDeleting: true, select: {}, delete: {})
                    .frame(width: width).environment(\.dynamicTypeSize, typeSize))
                XCTAssertGreaterThanOrEqual(ready.height, 44)
                XCTAssertEqual(ready.height, deleting.height, accuracy: 1)
                XCTAssertEqual(ready.width, deleting.width, accuracy: 1)
            }
        }
    }

    func testDetailControlsRenderAcrossAppearancesAndAdaptiveWidths() async throws {
        let billing = BillingStore(configuration: .current)
        billing.apply(overview: BillingOverview(plans: [], status: nil, entitlements: nil,
            usageSummary: nil, storageUsage: nil,
            aiCredits: BillingAiCredits(aiEnabled: true, monthlyIncludedAmount: 250,
                monthlyIncludedRemaining: 200, purchasedRemaining: 12_345,
                bonusRemaining: 10, otherRemaining: 0, used: 50, reserved: 3,
                totalRemaining: 12_555, refreshesAt: nil)))
        #if os(macOS)
        let widths: [CGFloat] = [360, 680, 1_100]
        #else
        let widths: [CGFloat] = UIDevice.current.userInterfaceIdiom == .pad ? [360, 760, 1_100] : [320, 402]
        #endif
        for width in widths {
            for scheme in [ColorScheme.light, .dark] {
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    let content = ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            TaskEditorCatalogSelectionRow(title: "Board", value: "Release planning and acceptance", action: {})
                            FilterSheetRow(title: "Priority", systemImage: "flag") {
                                Picker("Priority", selection: .constant("All")) {
                                    Text("All priorities").tag("All")
                                    Text("High").tag("High")
                                }.labelsHidden()
                            }
                            KoraConversationRow(conversation: conversation, isSelected: true,
                                isDeleting: false, select: {}, delete: {})
                            AICreditSummaryView(style: .compact)
                            AICreditSummaryView()
                        }.padding(20)
                    }
                    .environment(billing)
                    .environment(\.dynamicTypeSize, typeSize)
                    .environment(\.colorScheme, scheme)
                    .preferredColorScheme(scheme)
                    .frame(width: width, height: 900)
                    .background(Color.ktGroupedBackground)
                    #if os(macOS)
                    let host = NSHostingView(rootView: content)
                    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 900),
                        styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.contentView = host
                    window.makeKeyAndOrderFront(nil)
                    defer { window.close(); window.contentView = nil }
                    #else
                    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                    let window = UIWindow(windowScene: scene)
                    let host = UIHostingController(rootView: content)
                    window.rootViewController = host
                    window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
                    window.makeKeyAndVisible()
                    host.view.frame = window.bounds
                    defer { window.isHidden = true; window.rootViewController = nil }
                    #endif
                    try await Task.sleep(for: .milliseconds(150))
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
                    capture.name = "Adaptive detail controls \(Int(width)) \(scheme) \(typeSize)"
                    capture.lifetime = .keepAlways
                    add(capture)
                }
            }
        }
    }

    private var conversation: AiConversationSummary {
        let date = Date(timeIntervalSince1970: 1_792_080_000)
        return AiConversationSummary(id: 1, workspaceId: 7, boardId: nil,
            title: "Release planning and the remaining cross-platform acceptance checks",
            createdAt: date, updatedAt: date, lastMessageAt: date)
    }

    private func fittingSize<V: View>(_ view: V) -> CGSize {
        #if os(macOS)
        NSHostingView(rootView: view).fittingSize
        #else
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 1_100, height: 2_000))
        #endif
    }
}
