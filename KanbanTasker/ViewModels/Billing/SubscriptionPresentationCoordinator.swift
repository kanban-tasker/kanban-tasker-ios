import Observation
import SwiftUI
#if os(iOS)
import UIKit
#endif

enum SubscriptionPresentationSource: String, Equatable, Hashable, Sendable {
    case workspaceGate
    case microsoftTodo
    case attachments
    case aiCredits
    case workspaceLimit
}

enum SubscriptionPresentationStyle: Equatable, Sendable {
    case sheet
    case fullScreen
}

struct SubscriptionPresentationStylePolicy {
    static func resolve(
        source: SubscriptionPresentationSource,
        isPhone: Bool
    ) -> SubscriptionPresentationStyle {
        source == .workspaceGate && isPhone ? .fullScreen : .sheet
    }
}

struct SubscriptionParentPresentationPolicy {
    static func shouldCloseTaskEditorAfterAttachmentsDismissal(
        workspaceAccess: HostedWorkspaceAccessResolution
    ) -> Bool {
        TaskEditorAccessPolicy.shouldDiscardEditor(for: workspaceAccess.presentation)
    }

    static func shouldDismissKoraAfterCreditsDismissal(
        aiAccess: BillingFeatureAccess,
        workspaceAccess: HostedWorkspaceAccessResolution
    ) -> Bool {
        aiAccess != .allowed || !workspaceAccess.permitsWorkspaceOperations
    }

    static func defersFeatureCleanup(whilePresentingPlans isPresentingPlans: Bool) -> Bool {
        isPresentingPlans
    }
}

struct SubscriptionPresentationRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let source: SubscriptionPresentationSource

    init(source: SubscriptionPresentationSource, id: UUID = UUID()) {
        self.id = id
        self.source = source
    }
}

@MainActor
@Observable
final class SubscriptionPresentationCoordinator {
    // Avoid synthesized isolated teardown on early iOS 26 runtimes (swift#88036).
    nonisolated deinit {}

    private(set) var request: SubscriptionPresentationRequest?

    func present(_ source: SubscriptionPresentationSource, commerceVisible: Bool) {
        guard commerceVisible else {
            reset()
            return
        }
        guard request?.source != source else { return }
        request = SubscriptionPresentationRequest(source: source)
    }

    func dismiss(_ source: SubscriptionPresentationSource? = nil) {
        guard source == nil || request?.source == source else { return }
        request = nil
    }

    func isPresenting(_ source: SubscriptionPresentationSource) -> Bool {
        request?.source == source
    }

    func reset() {
        request = nil
    }
}

private struct SubscriptionPresentationHost: ViewModifier {
    @Environment(SubscriptionPresentationCoordinator.self) private var coordinator
    let source: SubscriptionPresentationSource
    let onDismiss: @MainActor () -> Void

    private var request: Binding<SubscriptionPresentationRequest?> {
        Binding(
            get: {
                guard coordinator.request?.source == source else { return nil }
                return coordinator.request
            },
            set: { request in
                if request == nil {
                    coordinator.dismiss(source)
                }
            }
        )
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if SubscriptionPresentationStylePolicy.resolve(
            source: source,
            isPhone: UIDevice.current.userInterfaceIdiom == .phone
        ) == .fullScreen {
            content
                .fullScreenCover(item: request, onDismiss: onDismiss) { _ in
                    SubscriptionModalView()
                }
        } else {
            content
                .sheet(item: request, onDismiss: onDismiss) { _ in
                    SubscriptionModalView()
                }
        }
        #else
        content
            .sheet(item: request, onDismiss: onDismiss) { _ in
                SubscriptionModalView()
            }
        #endif
    }
}

extension View {
    func subscriptionPresentationHost(
        source: SubscriptionPresentationSource,
        onDismiss: @escaping @MainActor () -> Void = {}
    ) -> some View {
        modifier(
            SubscriptionPresentationHost(
                source: source,
                onDismiss: onDismiss
            )
        )
    }
}
