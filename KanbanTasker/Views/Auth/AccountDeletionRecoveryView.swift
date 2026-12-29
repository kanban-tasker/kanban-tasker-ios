import SwiftUI

/// This view never authenticates, starts deletion or clears another account's data.
struct AccountDeletionRecoveryView: View {
    let baseURL: URL
    @Environment(\.dismiss) private var dismiss
    @Environment(WorkspaceStore.self) private var store
    @State private var text = "This device saved an earlier account deletion request. Checking its status does not start another deletion or sign you in."
    @State private var isChecking = false
    @State private var needsSupport = false
    @State private var isComplete = false
    @State private var checkingTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section { Text(text) }
                if !isComplete {
                    Section {
                        Button("Check deletion status") { checkingTask = Task { await check() } }
                            .disabled(isChecking)
                            .frame(maxWidth: .infinity, minHeight: 44)
                        if isChecking {
                            ProgressView().frame(maxWidth: .infinity)
                        }
                    }
                }
                if needsSupport {
                    Section { AccountDeletionSupportLink() }
                }
            }
            .ktInsetDesktopForm()
            .navigationTitle("Account deletion")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                               minimumHeight: 260, idealHeight: 340, maximumHeight: 520)
        .onDisappear { checkingTask?.cancel() }
    }

    private func check() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            let generation = store.accountSessionGeneration
            let indexedOwner = try await AccountDeletionReceiptStore.latestAccountID(baseURL: baseURL)
            guard !Task.isCancelled, generation == store.accountSessionGeneration,
                  store.authService.currentUser == nil, store.configuration.apiBaseURL == baseURL else { return }
            guard let owner = indexedOwner else {
                text = "There is no saved deletion request for this environment on this device."
                return
            }
            let ownsContext: @MainActor @Sendable () -> Bool = {
                store.authService.currentUser == nil && store.accountSessionGeneration == generation
                    && store.configuration.apiBaseURL == baseURL
            }
            let saved = try await ScopedDeletionRecoveryStore(
                inner: AccountDeletionReceiptStore(baseURL: baseURL, accountID: owner, requiresIndex: true), ownsIndex: ownsContext)
            let record = try await saved.read()
            if record?.completedOperationID != nil {
                isComplete = true
                needsSupport = false
                text = (["The previous account deletion is complete."] + (record?.completionWarnings ?? [])).joined(separator: " ")
                return
            }
            guard record?.receipt != nil else {
                needsSupport = true
                text = "Sign in to the original account to recover its deletion status. Do not start another deletion."
                return
            }
            let coordinator = AccountDeletionCoordinator(
                api: AccountDeletionAPI(baseURL: baseURL, headers: [:], ownsContext: ownsContext),
                persistence: saved, ownsContext: ownsContext, acknowledgePending: false)
            await coordinator.restore()
            let currentOwner = try await AccountDeletionReceiptStore.latestAccountID(baseURL: baseURL)
            try Task.checkCancellation()
            guard ownsContext(), currentOwner == owner else { return }
            guard let result = coordinator.operation else {
                needsSupport = true
                text = coordinator.message ?? "The deletion status could not be verified. Check later; do not start another deletion."
                return
            }
            if result.isComplete {
                isComplete = true
                needsSupport = false
                text = result.completionNotice
            } else if result.needsAppleAuthorization {
                text = "Sign in to the original account and confirm with Apple again to continue."
            } else if result.state == "reconciliation_required" {
                needsSupport = true
                text = "The deletion needs support review. Do not start another deletion."
            } else {
                text = "The deletion is still pending. Check again later."
            }
        } catch is CancellationError { }
        catch AccountDeletionClientError.ownershipChanged { }
        catch {
            needsSupport = true
            text = "Status could not be verified. The receipt may have expired or the service may be unavailable. Sign in to the original account or contact support; do not start another deletion."
        }
    }
}
