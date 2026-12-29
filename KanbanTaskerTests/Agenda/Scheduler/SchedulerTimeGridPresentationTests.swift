import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class SchedulerTimeGridPresentationTests: XCTestCase {
    func testSchedulerDefaultsToTimeGridAndUsesAvailableHeightWithoutASecondTabInset() async throws {
        let suite = "SchedulerHeightTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertNil(defaults.object(forKey: "scheduler.displayStyle"))
        defer { defaults.removePersistentDomain(forName: suite) }
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://scheduler-layout.invalid")!
        configuration.authMode = .localDevelopment
        let store = WorkspaceStore(configuration: configuration)
        store.showAgendaAcrossWorkspaces = false
        for (width, height): (CGFloat, CGFloat) in [(375, 720), (600, 360), (600, 800), (1024, 720), (1440, 900)] {
            let content = SchedulerView(usesExistingNavigation: true)
                .environment(store).environment(AnnouncementStore())
                .environment(KoraPresentationCoordinator())
                .defaultAppStorage(defaults)
            #if os(macOS)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.close(); window.contentView = nil }
            #else
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let host = SnapshotHostingController(rootView: content)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            #endif
            try await Task.sleep(for: .milliseconds(300))
            #if os(macOS)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = NSImage(size: host.bounds.size); image.addRepresentation(bitmap)
            let capture = XCTAttachment(image: image); capture.name = "Scheduler screen height \(width)x\(height)"; capture.lifetime = .keepAlways; add(capture)
            let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first {
                descendants($0).contains { $0 is NSScrollView }
            })
            let hourly = try XCTUnwrap(descendants(scroll).compactMap { $0 as? NSScrollView }.first)
            let frame = hourly.convert(hourly.bounds, to: host)
            let gap = host.isFlipped ? host.bounds.maxY - frame.maxY : frame.minY - host.bounds.minY
            #else
            try await host.waitForAppearance()
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
            let capture = XCTAttachment(image: image); capture.name = "Scheduler screen height \(width)x\(height)"; capture.lifetime = .keepAlways; add(capture)
            let scroll = try XCTUnwrap(descendants(host.view).compactMap { $0 as? UIScrollView }.first {
                descendants($0).contains { $0 is UIScrollView }
            })
            let hourly = try XCTUnwrap(descendants(scroll).compactMap { $0 as? UIScrollView }.first)
            let frame = hourly.convert(hourly.bounds, to: host.view)
            // Native scroll views may extend under the home indicator while
            // protecting their content with adjusted insets. Measure usable content.
            let gap = host.view.bounds.maxY - host.view.safeAreaInsets.bottom
                - frame.maxY + hourly.adjustedContentInset.bottom
            #endif
            XCTAssertLessThanOrEqual(gap, 40, "The grid must reach the bottom safe area (apart from its compact scroll hint), not reserve another tab-bar-sized gap at \(width)x\(height)")
            XCTAssertGreaterThanOrEqual(gap, -1, "The hourly viewport must not extend below the safe area")
        }
    }

    #if os(macOS)
    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
    #else
    private func descendants(_ view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
    #endif

    func testPopulatedGridRendersAcrossModesWidthsAndAppearances() async throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        func time(_ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(bySettingHour: hour, minute: minute, second: 0, of: today)!
        }
        var entries = [
            SchedulerGridEntry(id: 1, title: "Design review", context: "Product • In progress", start: time(9), end: time(10, 30), priority: .high),
            SchedulerGridEntry(id: 2, title: "Plan next release", start: time(10), end: time(11), priority: .low),
            SchedulerGridEntry(id: 3, title: "Send project update", start: time(12), end: time(12), isDeadline: true),
            SchedulerGridEntry(id: 4, title: "Release preparation", start: today, end: calendar.date(byAdding: .day, value: 1, to: today)!, isAllDay: true),
            SchedulerGridEntry(id: 5, title: "A long task title that should wrap without covering its neighboring task", start: time(9, 30), end: time(10, 15))
        ]
        entries += (6...11).map {
            SchedulerGridEntry(id: $0, title: "All-day task \($0) with a long title that remains available in the full list",
                               context: "Product • Release", start: today,
                               end: calendar.date(byAdding: .day, value: $0 == 11 ? 2 : 1, to: today)!, isAllDay: true)
        }
        for (width, height, typeSize): (CGFloat, CGFloat, DynamicTypeSize) in [(375, 720, .large), (600, 360, .large), (1024, 720, .large), (1440, 720, .large), (375, 720, .accessibility3), (600, 240, .accessibility3), (320, 720, .accessibility5), (1024, 720, .accessibility5)] {
            for (mode, stale) in SchedulerMode.allCases.map({ ($0, false) }) + [(.month, true)] {
                let scheme: ColorScheme = width == 600 ? .dark : .light
                let content = SchedulerTimeGrid(entries: entries, mode: mode, selectedDate: today,
                    dayCountsAreStale: stale, selectDay: { _ in }, open: { _ in })
                    .frame(width: width, height: height)
                    .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    .environment(\.dynamicTypeSize, typeSize)
                    .background(Color.ktGroupedBackground)
                    // This fixture sizes the standalone control, not a full page.
                    // Don't add the test device's status/home insets to its fixed
                    // dimensions; the real screen's safe areas are tested above.
                    .ignoresSafeArea()
                #if os(macOS)
                let host = NSHostingView(rootView: content)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.contentView = host; window.makeKeyAndOrderFront(nil)
                defer { window.close(); window.contentView = nil }
                #else
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let host = SnapshotHostingController(rootView: content)
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: width, height: height)
                window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
                window.rootViewController = host; window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                #endif
                try await Task.sleep(for: .milliseconds(250))
                #if os(macOS)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let image = NSImage(size: host.bounds.size); image.addRepresentation(bitmap)
                XCTAssertEqual(host.bounds.width, width, accuracy: 1)
                #else
                try await host.waitForAppearance()
                host.view.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
                XCTAssertEqual(host.view.bounds.width, width, accuracy: 1)
                #endif
                let capture = XCTAttachment(image: image)
                capture.name = "Scheduler grid \(mode) \(Int(width)) \(scheme) \(typeSize) stale=\(stale)"
                capture.lifetime = .keepAlways; add(capture)
                if mode != .month {
                    #if os(macOS)
                    let outer = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first {
                        descendants($0).contains { $0 is NSScrollView }
                    })
                    let hourly = try XCTUnwrap(descendants(outer).compactMap { $0 as? NSScrollView }.first)
                    #else
                    let outer = try XCTUnwrap(descendants(host.view).compactMap { $0 as? UIScrollView }.first {
                        descendants($0).contains { $0 is UIScrollView }
                    })
                    let hourly = try XCTUnwrap(descendants(outer).compactMap { $0 as? UIScrollView }.first)
                    #endif
                    XCTAssertGreaterThanOrEqual(hourly.bounds.height, 80,
                        "All-day content must leave a usable hourly viewport at \(width)x\(height), \(typeSize)")
                }
            }
        }
    }
}
