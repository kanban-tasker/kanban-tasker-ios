import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class ClientAuditControlPresentationTests: XCTestCase {
    func testHeaderAddKeepsPhoneBaselineAndStableDisabledGeometry() {
        let enabled = fittingSize(HeaderAddButton(title: "Add task", action: {}))
        let disabled = fittingSize(HeaderAddButton(title: "Add task", isDisabled: true, action: {}))
        XCTAssertEqual(enabled.width, disabled.width, accuracy: 1)
        XCTAssertEqual(enabled.height, disabled.height, accuracy: 1)
        #if os(macOS)
        XCTAssertLessThan(enabled.height, 44, "Desktop uses the native button bezel, not the touch circle")
        #else
        XCTAssertEqual(enabled.width, 44, accuracy: 1)
        XCTAssertEqual(enabled.height, 44, accuracy: 1)
        #endif
    }

    func testCalendarCollapseUsesNativeDesktopSizeAndMinimumTouchSize() {
        let size = fittingSize(CalendarMonthCollapseButton(action: {}))
        #if os(macOS)
        XCTAssertLessThan(size.height, 38)
        #else
        XCTAssertGreaterThanOrEqual(size.width, 44)
        XCTAssertGreaterThanOrEqual(size.height, 44)
        #endif
    }

    func testKoraSuggestionsHaveMinimumTargetsAndWrapAtLargeText() {
        for compact in [true, false] {
            let short = fittingSize(KoraPromptSuggestionLabel(suggestion: "What is due today?", isCompact: compact)
                .frame(width: 280))
            let long = fittingSize(KoraPromptSuggestionLabel(
                suggestion: String(repeating: "Find high-priority work that needs attention. ", count: 3),
                isCompact: compact).frame(width: 280).environment(\.dynamicTypeSize, .accessibility3))
            XCTAssertGreaterThanOrEqual(short.height, 44)
            XCTAssertEqual(long.width, 280, accuracy: 1)
            XCTAssertGreaterThan(long.height, short.height, "Prompt text must wrap, not truncate after two lines")
        }
    }

    func testToolbarLabelsKeepTouchTargetsWithoutOversizingNativeMacControls() {
        let size = fittingSize(Text("Done").ktToolbarLabelTarget())
        #if os(macOS)
        let native = fittingSize(Text("Done"))
        XCTAssertEqual(size.height, native.height, accuracy: 1)
        XCTAssertEqual(size.width, native.width, accuracy: 1)
        #else
        XCTAssertGreaterThanOrEqual(size.width, 44)
        XCTAssertGreaterThanOrEqual(size.height, 44)
        #endif
    }

    func testEmailChoicesWrapAndSelectionDoesNotChangeRowGeometry() {
        let email = "release.acceptance.and.accessibility@example.test"
        for width: CGFloat in [280, 400, 700] {
            for textSize in [DynamicTypeSize.large, .accessibility3] {
                let selected = fittingSize(BillingEmailOptionRow(email: email, isSelected: true, select: {})
                    .frame(width: width).environment(\.dynamicTypeSize, textSize))
                let other = fittingSize(BillingEmailOptionRow(email: email, isSelected: false, select: {})
                    .frame(width: width).environment(\.dynamicTypeSize, textSize))
                XCTAssertEqual(selected.width, width, accuracy: 1)
                XCTAssertGreaterThanOrEqual(selected.height, 44)
                XCTAssertEqual(selected.height, other.height, accuracy: 1)
            }
        }
        let narrow = fittingSize(BillingEmailOptionRow(email: email, isSelected: true, select: {})
            .frame(width: 120).environment(\.dynamicTypeSize, .accessibility3))
        let wide = fittingSize(BillingEmailOptionRow(email: email, isSelected: true, select: {})
            .frame(width: 700).environment(\.dynamicTypeSize, .accessibility3))
        XCTAssertGreaterThan(narrow.height, wide.height)
    }

    func testChoiceScrollHeightFitsShortListsAndRemainsBoundedForLargeLists() async throws {
        let measurements = Measurements()
        let view = VStack(spacing: 16) {
            ForEach([1, 3, 100], id: \.self) { count in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(0..<count, id: \.self) { index in
                            Text("Board \(index)").frame(maxWidth: .infinity, minHeight: 44)
                        }
                    }
                }
                .ktContentFittingScrollHeight(maximum: 180)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measurements.heights[count] = $0 }
            }
        }.frame(width: 400, height: 600, alignment: .top)
        try await capture(view, width: 400, height: 600, name: "Bounded choices one three and one hundred")
        XCTAssertEqual(try XCTUnwrap(measurements.heights[1]), 44, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(measurements.heights[3]), 148, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(measurements.heights[100]), 180, accuracy: 1)
    }

    func testChangedControlsRenderInLightDarkAndLargeText() async throws {
        let date = Date(timeIntervalSince1970: 1_792_728_000)
        for width: CGFloat in [320, 420, 800] {
            for scheme in [ColorScheme.light, .dark] {
                for textSize in [DynamicTypeSize.large, .accessibility3] {
                    let content = ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            Text("Billing email").font(.headline)
                            BillingEmailOptionRow(email: "release.acceptance.and.accessibility@example.test",
                                isSelected: true, select: {})
                            BillingEmailOptionRow(email: "billing@example.test", isSelected: false, select: {})
                            Text("Tag colors").font(.headline)
                            ColorPalettePicker(colorHex: .constant("#0C66E4"))
                            Text("Calendar dates").font(.headline)
                            HStack {
                                CalendarDayCell(date: date, visibleMonth: date, isSelected: true, count: 2, action: {})
                                CalendarDayCell(date: date.addingTimeInterval(86_400), visibleMonth: date,
                                    isSelected: false, count: 0, action: {})
                            }
                            Button {} label: { Text("Done").ktToolbarLabelTarget() }
                            HStack {
                                HeaderAddButton(title: "Add task", action: {})
                                CalendarMonthCollapseButton(action: {})
                            }
                            KoraPromptSuggestionLabel(
                                suggestion: "Find high-priority work that needs attention.", isCompact: true)
                            KoraPromptSuggestionLabel(
                                suggestion: "Plan my week from my current tasks.", isCompact: false)
                        }.padding(20)
                    }
                    .frame(width: width, height: 900)
                    .environment(\.dynamicTypeSize, textSize)
                    .environment(\.colorScheme, scheme)
                    .preferredColorScheme(scheme)
                    .background(Color.ktGroupedBackground)
                    try await capture(content, width: width, height: 900,
                        name: "Client audit controls \(Int(width)) \(scheme) \(textSize)", scheme: scheme)
                }
            }
        }
    }

    private func fittingSize<V: View>(_ view: V) -> CGSize {
        #if os(macOS)
        NSHostingView(rootView: view).fittingSize
        #else
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 1_100, height: 2_000))
        #endif
    }

    private func capture<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String,
                                  scheme: ColorScheme = .light) async throws {
        #if os(macOS)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); window.contentView = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif
        try await Task.sleep(for: .milliseconds(300))
        #if os(macOS)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = NSImage(size: host.bounds.size); image.addRepresentation(rep)
        #else
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        #endif
        let shot = XCTAttachment(image: image)
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }

    private final class Measurements { var heights: [Int: CGFloat] = [:] }
}
