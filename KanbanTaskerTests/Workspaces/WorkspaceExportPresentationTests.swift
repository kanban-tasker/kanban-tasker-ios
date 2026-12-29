import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
@testable import KanbanTasker

#if os(iOS) || os(macOS)
final class WorkspaceExportPresentationTests: XCTestCase {
    func testLongExportNameKeepsZipExtensionAndFitsFileSystem() {
        let name = WorkspaceExportDownloadClient.sanitizedFileName(String(repeating: "界", count: 200) + ".zip")
        XCTAssertTrue(name.hasSuffix(".zip"))
        XCTAssertLessThanOrEqual(name.utf8.count, 255)
    }

    #if os(macOS)
    @MainActor
    func testSaveButtonUsesItsOwnWindowAndAllowsRetry() throws {
        var presentedFrom: [NSWindow] = []
        let host = NSHostingView(rootView: WorkspaceZipSaveButton { presentedFrom.append($0) })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()

        func findButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton { return button }
            for child in view.subviews {
                if let button = findButton(in: child) { return button }
            }
            return nil
        }
        let button = try XCTUnwrap(findButton(in: host))
        XCTAssertEqual(button.title, "Save ZIP…")
        button.performClick(nil)
        button.performClick(nil)
        XCTAssertEqual(presentedFrom, [window, window])
    }

    func testSaveAndReplacePreservesBackupOnFailedCopy() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.zip")
        let backup = directory.appendingPathComponent("backup.zip")
        try Data("one".utf8).write(to: source)
        try WorkspaceExportFileSaver.save(from: source, to: backup)
        XCTAssertEqual(try Data(contentsOf: backup), Data("one".utf8))
        try Data("two".utf8).write(to: source)
        try WorkspaceExportFileSaver.save(from: source, to: backup)
        try FileManager.default.removeItem(at: source)
        XCTAssertThrowsError(try WorkspaceExportFileSaver.save(from: source, to: backup))
        XCTAssertEqual(try Data(contentsOf: backup), Data("two".utf8))
    }
    #endif

    @MainActor
    func testRenderActiveWorkspaceExportAction() throws {
        var workspace = Workspace.blank
        workspace.name = "Studio Planning"
        workspace.description = "Sample workspace for the export preview."
        workspace.boardCount = 1
        let row = WorkspaceRow(
            workspace: workspace, isSelected: true, isBusy: false,
            select: {}, edit: {}, archive: {}, restore: nil, export: {}, delete: nil
        )
        .padding(16)
        .frame(width: 375)
        .background(Color.ktSecondaryGroupedBackground)
        .environment(\.colorScheme, .dark)
        #if os(macOS)
        let host = NSHostingView(rootView: row)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: representation)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(representation)
        let snapshot = XCTAttachment(image: image)
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: row)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.frame.size = host.sizeThatFits(in: CGSize(width: 375, height: 800))
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let snapshot = XCTAttachment(image: image)
        #endif
        snapshot.name = "Workspace export action"
        snapshot.lifetime = .keepAlways
        add(snapshot)
    }
}
#endif
