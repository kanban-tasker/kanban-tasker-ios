import SwiftUI

#if os(iOS)
import UIKit

/// Adds an attempted-swipe notification to SwiftUI's dismissal guard. Forward
/// Apple's existing delegate callbacks and restore it only while we still own it.
struct SheetDismissAttemptObserver: UIViewControllerRepresentable {
    var isEnabled: Bool
    var onAttempt: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> ObserverController {
        let controller = ObserverController()
        controller.install = { [weak coordinator = context.coordinator, weak controller] in
            guard let controller else { return }
            coordinator?.install(from: controller)
        }
        return controller
    }

    func updateUIViewController(_ controller: ObserverController, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onAttempt = onAttempt
        controller.install?()
    }

    static func dismantleUIViewController(_ controller: ObserverController, coordinator: Coordinator) {
        controller.install = nil
        coordinator.uninstall()
        coordinator.onAttempt = {}
    }

    final class ObserverController: UIViewController {
        nonisolated deinit {}
        var install: (() -> Void)?

        override func loadView() {
            let view = UIView()
            view.isUserInteractionEnabled = false
            self.view = view
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            install?()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            install?()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            install?()
        }
    }

    final class Coordinator: NSObject, UIAdaptivePresentationControllerDelegate {
        nonisolated deinit {}
        var isEnabled = false
        var onAttempt: () -> Void = {}
        private weak var presentation: UIPresentationController?
        nonisolated private let previousDelegate = PresentationDelegateReference()

        func install(from controller: UIViewController) {
            var ancestor = controller.parent
            while let current = ancestor {
                if current.presentingViewController != nil, let presentation = current.presentationController {
                    install(on: presentation)
                    return
                }
                ancestor = current.parent
            }
        }

        func install(on presentation: UIPresentationController) {
            if self.presentation !== presentation { uninstall(); self.presentation = presentation }
            guard presentation.delegate !== self else { return }
            previousDelegate.set(presentation.delegate)
            presentation.delegate = self
        }

        func uninstall() {
            if presentation?.delegate === self { presentation?.delegate = previousDelegate.get() }
            presentation = nil
            previousDelegate.set(nil)
        }

        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
            !isEnabled && (previousDelegate.get()?.presentationControllerShouldDismiss?(presentationController) ?? true)
        }

        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            previousDelegate.get()?.presentationControllerDidAttemptToDismiss?(presentationController)
            if isEnabled { onAttempt() }
        }

        // Preserve optional-method discovery exactly; supplying a made-up
        // adaptive style here can change native sheet/popover behavior.
        nonisolated override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || previousDelegate.respondingDelegate(to: selector) != nil
        }

        nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
            previousDelegate.respondingDelegate(to: selector) ?? super.forwardingTarget(for: selector)
        }
    }
}

/// NSObject selector discovery is nonisolated. Synchronize only its weak
/// delegate reference; all presentation state and delegate callbacks stay on
/// UIKit's main actor. No UI work is performed by this reference container.
nonisolated private final class PresentationDelegateReference: @unchecked Sendable {
    private let lock = NSLock()
    private weak var delegate: (any UIAdaptivePresentationControllerDelegate)?

    func set(_ delegate: (any UIAdaptivePresentationControllerDelegate)?) {
        lock.withLock { self.delegate = delegate }
    }

    func get() -> (any UIAdaptivePresentationControllerDelegate)? {
        lock.withLock { delegate }
    }

    func respondingDelegate(to selector: Selector) -> (any UIAdaptivePresentationControllerDelegate)? {
        let delegate = get()
        return delegate?.responds(to: selector) == true ? delegate : nil
    }
}
#else
struct SheetDismissAttemptObserver: View {
    var isEnabled: Bool
    var onAttempt: () -> Void
    var body: some View { EmptyView() }
}
#endif
