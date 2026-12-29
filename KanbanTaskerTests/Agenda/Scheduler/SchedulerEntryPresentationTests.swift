import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class SchedulerEntryPresentationTests: XCTestCase {
    func testDateHeadingsFollowDisplayTimeZoneAcrossCivilDayBoundary() throws {
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-12T05:00:00Z"))
        let style = Date.FormatStyle.dateTime.day().locale(Locale(identifier: "en_US_POSIX"))
        for (identifier, expectedDay) in [("America/Detroit", "12"), ("America/Los_Angeles", "11"), ("Europe/Berlin", "12")] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: identifier))
            XCTAssertEqual(SchedulerEntryPresentation.dateLabel(instant, style: style, calendar: calendar), expectedDay)
        }
    }

    func testDateLabelsOverrideStaleFormatterCalendarAndTimeZone() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Detroit"))
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T04:00:00Z"))
        let end = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-01T05:00:00Z"))
        var staleStyle = Date.FormatStyle.dateTime.month(.wide).year().locale(Locale(identifier: "en_US_POSIX"))
        staleStyle.calendar = Calendar(identifier: .buddhist)
        staleStyle.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        XCTAssertEqual(SchedulerEntryPresentation.dateLabel(start, style: staleStyle, calendar: calendar), "November 2026")
        XCTAssertEqual(SchedulerEntryPresentation.dateLabel(end, style: staleStyle, calendar: calendar), "December 2026")
    }

    func testCountCopyUsesSingularAndLocalizedNumbers() {
        XCTAssertEqual(SchedulerEntryPresentation.countLabel(0), "0 scheduled entries")
        XCTAssertEqual(SchedulerEntryPresentation.countLabel(1), "1 scheduled entry")
        XCTAssertEqual(SchedulerEntryPresentation.countLabel(7), "7 scheduled entries")
        XCTAssertEqual(SchedulerEntryPresentation.countLabel(1_234), "\(1_234.formatted()) scheduled entries")
    }

    func testKindCopyIsReadableAndUnknownKindsDoNotExposeRawCodes() {
        XCTAssertEqual(SchedulerEntryPresentation.kindLabel("WorkBlock", isRecurring: false), "Work block")
        XCTAssertEqual(SchedulerEntryPresentation.kindLabel("Due", isRecurring: true), "Due · Repeats")
        XCTAssertEqual(SchedulerEntryPresentation.kindLabel("FutureWireKind", isRecurring: false), "Scheduled task")
    }

    func testFormattingDoesNotChangeOccurrenceIdentityOrWireKind() {
        let occurrence = fixture
        _ = SchedulerEntryPresentation.kindLabel(occurrence.kind, isRecurring: occurrence.isRecurring)
        XCTAssertEqual(occurrence.kind, "WorkBlock")
        XCTAssertEqual(occurrence.id, 11)
        XCTAssertEqual(occurrence.taskId, 42)
    }

    func testOpeningKeepsCardGeometryAtCompactAndWideWidths() {
        for width: CGFloat in [320, 760] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                let ready = fittingSize(row(opening: false, width: width, typeSize: typeSize))
                let opening = fittingSize(row(opening: true, width: width, typeSize: typeSize))
                XCTAssertEqual(ready.width, width, accuracy: 1)
                XCTAssertGreaterThanOrEqual(ready.height, 44)
                XCTAssertEqual(ready.width, opening.width, accuracy: 1)
                XCTAssertEqual(ready.height, opening.height, accuracy: 1)
            }
        }
    }

    func testAccessibilityCardFitsCompactWidthAndRetainsMinimumTarget() {
        let normal = fittingSize(row(opening: false, width: 320, typeSize: .large))
        let accessible = fittingSize(row(opening: false, width: 320, typeSize: .accessibility3))
        #if os(iOS)
        XCTAssertGreaterThan(accessible.height, normal.height)
        #else
        // AppKit uses its own semantic font sizes, not UIKit's AX point sizes.
        XCTAssertGreaterThanOrEqual(accessible.height, 44)
        XCTAssertGreaterThanOrEqual(normal.height, 44)
        #endif
        XCTAssertEqual(accessible.width, 320, accuracy: 1)
    }

    func testCardsRenderAcrossAppearancesAndTextSizes() async throws {
        for width: CGFloat in [320, 760] {
            for scheme in [ColorScheme.light, .dark] {
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    let content = ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(SchedulerEntryPresentation.countLabel(1)).font(.caption)
                            row(opening: false, width: width - 32, typeSize: typeSize)
                            row(opening: true, width: width - 32, typeSize: typeSize)
                        }.padding(16)
                    }
                    .frame(width: width, height: 1_100)
                    .background(Color.ktGroupedBackground)
                    .environment(\.colorScheme, scheme)
                    .preferredColorScheme(scheme)
                    #if os(macOS)
                    let host = NSHostingView(rootView: content)
                    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 1_100),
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
                    window.frame = CGRect(x: 0, y: 0, width: width, height: 1_100)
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
                    capture.name = "Scheduler cards \(Int(width)) \(scheme) \(typeSize)"
                    capture.lifetime = .keepAlways
                    add(capture)
                }
            }
        }
    }

    private func row(opening: Bool, width: CGFloat, typeSize: DynamicTypeSize) -> some View {
        HostedScheduleRow(occurrence: fixture, showsDateContext: true, isOpening: opening, open: {})
            .environment(\.dynamicTypeSize, typeSize)
            .frame(width: width)
    }

    private var fixture: SchedulerOccurrence {
        let start = Date(timeIntervalSince1970: 1_792_080_000)
        return SchedulerOccurrence(occurrenceID: "display-fixture", projectionOrdinal: 11,
            sourceType: "Task", taskId: 42, boardId: 3, workspaceId: 7,
            title: "Review cross-platform release planning and remaining acceptance checks",
            workspaceName: "Team planning", boardName: "Product release", columnName: "In progress",
            priority: "High", colorKey: "High", kind: "WorkBlock", startsAt: start,
            endsAt: start.addingTimeInterval(3_600), taskStartAt: start, taskDueAt: nil,
            taskEndAt: nil, isAllDay: false, isCompleted: false, isArchived: false,
            isRecurring: true, recurrenceKind: "Weekly", recurrenceInterval: 1)
    }

    private func fittingSize<V: View>(_ view: V) -> CGSize {
        // Match a vertical lazy stack's intrinsic-height proposal. A finite tall
        // proposal otherwise lets the decorative priority stripe fill that height.
        let content = view.fixedSize(horizontal: false, vertical: true)
        #if os(macOS)
        return NSHostingView(rootView: content).fittingSize
        #else
        return UIHostingController(rootView: content).sizeThatFits(in: CGSize(width: 1_100, height: 2_000))
        #endif
    }
}
