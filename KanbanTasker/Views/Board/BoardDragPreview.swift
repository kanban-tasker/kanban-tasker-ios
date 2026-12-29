import SwiftUI

#if os(macOS)
import AppKit

/// Captures the mounted card, including its local expansion state. No second
/// SwiftUI card is created and no metadata/checklist requests run for the ghost.
@MainActor
final class BoardCardCapture {
    weak var view: NSView?

    func snapshot() -> NSImage? {
        guard let view, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(bitmap)
        return image
    }
}

struct BoardMacCardHost<Content: View>: NSViewRepresentable {
    var content: Content
    var capture: BoardCardCapture

    func makeCoordinator() -> NSHostingController<AnyView> {
        let controller = NSHostingController(rootView: AnyView(content))
        // The representable owns sizing. Avoid competing native intrinsic-size
        // constraints when a lazy column repositions a mounted card.
        controller.sizingOptions = []
        return controller
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.rootView = AnyView(content.environment(\.self, context.environment)
            .fixedSize(horizontal: false, vertical: true))
        let view = context.coordinator.view
        capture.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.rootView = AnyView(content.environment(\.self, context.environment)
            .fixedSize(horizontal: false, vertical: true))
        capture.view = view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        // Ask for the minimum content-fitting height at the column's width.
        // Do not propagate the scroll viewport's height into an individual card.
        context.coordinator.sizeThatFits(in: CGSize(width: proposal.width ?? 280, height: 0))
    }
}

struct BoardMacDragSource<Content: View>: View {
    var content: Content
    var payload: KanbanTaskDragPayload
    var began: (NSImage?) -> Void
    var ended: () -> Void
    @State private var capture = BoardCardCapture()

    var body: some View {
        BoardMacCardHost(content: content, capture: capture)
            .onDrag {
                // Freeze before hiding/collapsing the source for the placeholder.
                began(capture.snapshot())
                return KanbanTaskMacDragProvider.make(for: payload)
            } preview: {
                // The destination owns the ghost so accepted drops remove it
                // immediately rather than waiting for AppKit's fade animation.
                Color.primary.opacity(0.001).frame(width: 1, height: 1)
            }
            .dragConfiguration(.init(
                operationsWithinApp: .init(allowCopy: false, allowMove: true),
                operationsOutsideApp: .init(allowCopy: false)))
            .onDragSessionUpdated { session in
                if case .ended = session.phase { ended() }
            }
    }
}
#endif

/// A slot in the confirmed bounded window, never a synthetic task or rank.
enum BoardDragSlot: Equatable {
    case before(Int)
    case end

    var beforeID: Int? {
        if case let .before(id) = self { return id }
        return nil
    }
}

enum BoardDragPreviewGeometry {
    static let spacing: CGFloat = 9

    /// Frames are native layout frames *after source removal*. Do not undo that
    /// displacement: the rows exposed by a tall source are real hit targets.
    static func slot(ids: [Int], sourceID: Int, frames: [Int: CGRect], y: CGFloat,
                     hasEarlier: Bool, hasMore: Bool, current: BoardDragSlot?,
                     placeholder: CGRect?) -> BoardDragSlot? {
        let remaining = ids.filter { $0 != sourceID }
        if let current, let placeholder, placeholder.minY <= y, y <= placeholder.maxY {
            return current
        }
        guard !remaining.isEmpty else { return !hasEarlier && !hasMore ? .end : nil }
        for (index, id) in remaining.enumerated() {
            guard let frame = frames[id], frame.height > 0 else { continue }
            if y < frame.midY {
                // Missing mounted predecessors cannot be replaced with an
                // invented start-of-collection boundary.
                guard index == 0 ? !hasEarlier : frames[remaining[index - 1]] != nil else { return nil }
                return .before(id)
            }
        }
        guard !hasMore, let last = remaining.last, let frame = frames[last], y >= frame.midY else { return nil }
        return .end
    }

    static func isNoOp(sourceColumn: Int, destinationColumn: Int, sourceID: Int,
                       ids: [Int], slot: BoardDragSlot) -> Bool {
        guard sourceColumn == destinationColumn, let index = ids.firstIndex(of: sourceID) else { return false }
        return ids.dropFirst(index + 1).first == slot.beforeID
    }
}

struct BoardDragPlaceholder: View {
    var height: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
            .fill(Color.accentColor.opacity(0.08))
            .overlay {
                RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
            .frame(height: height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

#if os(iOS)
import UIKit

/// iOS26 has no SwiftUI drag-session completion callback. A native source owns
/// its lifecycle, including cancellation outside the board. It hosts only the
/// already-realized card; taps/context menus remain in its SwiftUI content.
struct BoardTouchDragSource<Content: View>: UIViewRepresentable {
    var content: Content
    var provider: () -> NSItemProvider
    var began: () -> Void
    var ended: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> UIView {
        let view = UIHostingConfiguration {
            content.environment(\.self, context.environment)
        }.margins(.all, 0).makeContentView()
        let interaction = UIDragInteraction(delegate: context.coordinator)
        interaction.isEnabled = true
        view.addInteraction(interaction)
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        (view as? any UIContentView)?.configuration = UIHostingConfiguration {
            content.environment(\.self, context.environment)
        }.margins(.all, 0)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        uiView.systemLayoutSizeFitting(CGSize(width: proposal.width ?? 280, height: 0),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
    }
    final class Coordinator: NSObject, UIDragInteractionDelegate {
        var parent: BoardTouchDragSource
        init(parent: BoardTouchDragSource) { self.parent = parent }
        func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
            let item = UIDragItem(itemProvider: parent.provider())
            // Capture before sessionWillBegin collapses the source. UIKit must
            // not reconstruct a reduced card or lose expanded checklist rows.
            if let view = interaction.view, view.bounds.width > 0, view.bounds.height > 0 {
                let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                    view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
                }
                item.previewProvider = {
                    let parameters = UIDragPreviewParameters()
                    parameters.backgroundColor = .clear
                    return UIDragPreview(view: UIImageView(image: image), parameters: parameters)
                }
            }
            return [item]
        }
        func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: any UIDragSession) {
            // A lazy board may recycle the source view during edge scrolling.
            // UIKit's delegate is weak; keep its end callback alive for the session.
            session.localContext = self
            parent.began()
        }
        func dragInteraction(_ interaction: UIDragInteraction, session: any UIDragSession,
                             didEndWith operation: UIDropOperation) {
            parent.ended()
            session.localContext = nil
        }
        func dragInteraction(_ interaction: UIDragInteraction, sessionAllowsMoveOperation session: any UIDragSession) -> Bool { true }
        func dragInteraction(_ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication session: any UIDragSession) -> Bool { true }
    }
}
#endif
