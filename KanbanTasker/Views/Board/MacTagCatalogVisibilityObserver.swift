#if os(macOS)
import AppKit
import SwiftUI

/// macOS List is backed by NSTableView; its clip view, rather than SwiftUI's
/// scroll-target callbacks, owns actual row visibility. Observe without changing
/// the table delegate, selection, ordering or native scrolling behavior.
struct MacTagCatalogVisibilityObserver: NSViewRepresentable {
    let tagIDs: [Int]
    let onVisibleIDs: ([Int]) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.tagIDs = tagIDs
        view.onVisibleIDs = onVisibleIDs
        view.scheduleObservation()
    }

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.stopObserving()
    }

    final class Probe: NSView {
        var tagIDs: [Int] = []
        var onVisibleIDs: (([Int]) -> Void)?
        private weak var table: NSTableView?
        private weak var clip: NSClipView?
        private var scheduled = false
        private var lastVisibleIDs: [Int]?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stopObserving() }
            else { scheduleObservation() }
        }

        override func layout() {
            super.layout()
            scheduleObservation()
        }

        func stopObserving() {
            NotificationCenter.default.removeObserver(self)
            table = nil
            clip = nil
            lastVisibleIDs = nil
        }

        func scheduleObservation() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                guard window != nil else { return }
                bindTableIfNeeded()
                publishVisibility()
            }
        }

        private func bindTableIfNeeded() {
            guard table == nil else { return }
            var ancestor = superview
            while let candidate = ancestor {
                if let found = matchingTable(in: candidate), let clip = found.enclosingScrollView?.contentView {
                    table = found
                    self.clip = clip
                    clip.postsBoundsChangedNotifications = true
                    NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                        name: NSView.boundsDidChangeNotification, object: clip)
                    break
                }
                ancestor = candidate.superview
            }
        }

        private func matchingTable(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView,
               let scroll = table.enclosingScrollView,
               TagCatalogRowVisibility.isVisible(convert(bounds, to: nil),
                    in: scroll.convert(scroll.bounds, to: nil)) { return table }
            for child in view.subviews {
                if let found = matchingTable(in: child) { return found }
            }
            return nil
        }

        @objc private func boundsChanged(_ notification: Notification) {
            scheduleObservation()
        }

        private func publishVisibility() {
            guard let table, let clip else { return }
            let range = table.rows(in: table.convert(clip.bounds, from: clip))
            guard range.location != NSNotFound else { return }
            let lower = min(range.location, tagIDs.count)
            let upper = min(tagIDs.count, lower + min(range.length, tagIDs.count - lower))
            let visible = Array(tagIDs[lower..<upper])
            guard lastVisibleIDs != visible else { return }
            lastVisibleIDs = visible
            onVisibleIDs?(visible)
        }
    }
}
#endif
