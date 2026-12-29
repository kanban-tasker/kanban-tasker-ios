import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct AiAssistantView: View {
    var usesExistingNavigation = false
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @Environment(KoraPresentationCoordinator.self) private var kora
    @Environment(SubscriptionPresentationCoordinator.self) private var subscriptionPresentation
    @Environment(\.ktPlatformContext) private var platform
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var showsDismissButton = false
    @State private var isShowingKoraSettings = false
    @State private var settingsSuggestion: SharingRequest?
    @State private var sharingRequest: SharingRequest?
    @State private var isShowingKoraHistory = false
    @State private var isShowingKoraCapabilities = false
    @State private var copyToastMessage: String?
    @State private var copyToastDismissTask: Task<Void, Never>?
    @State private var koraScrollTask: Task<Void, Never>?
    @State private var ignoredLoadedConversationMessageID: AiChatMessage.ID?
    @State private var loadedConversationScrollRequestID = UUID()
    @State private var transcriptRecoveryScrollRequestID = UUID()
    @State private var boardScopeOwner = TaskEditorCatalogViewport()
    @State private var transcriptScrollID: UUID?
    @State private var historyPresentationID = UUID()
    @State private var historySelectionRequestID = UUID()
    @FocusState private var isComposerFocused: Bool
    private let koraTypingBubbleID = "kora-typing-bubble"
    private let koraBottomAnchorID = "kora-bottom-anchor"

    private var viewModel: AIChatViewModel {
        kora.viewModel
    }

    private let suggestions = [
        "What is due today?",
        "Summarize this board.",
        "Plan my week from my current tasks.",
        "Find high-priority work that needs attention."
    ]

    private var hasConversation: Bool {
        !viewModel.displayedMessages.isEmpty
    }

    private var shouldShowTypingBubble: Bool {
        viewModel.isBusy && viewModel.displayedMessages.last?.role == .user
    }

    private var layoutPolicy: KoraLayoutPolicy {
        KoraLayoutPolicy.resolve(for: platform)
    }

    private var conversationRailMaximumWidth: CGFloat {
        layoutPolicy.conversationRailMaximumWidth ?? .infinity
    }

    var body: some View {
        PageNavigationContainer(usesExistingNavigation: usesExistingNavigation) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: hasConversation ? 14 : 16) {
                        ScreenHeader(title: "Kora", subtitle: contextSubtitle) {
                            koraHeaderActions
                        }
                        .onChange(of: store.selectedWorkspaceId) {
                            Task {
                                await Task.yield()
                                await kora.viewModel.loadConversations(using: store, billing: billing, force: true)
                            }
                        }
                        WorkspaceContextBar()
                        switch billing.aiAccess {
                        case .allowed:
                            koraStatusBar
                                .padding(.horizontal, KTDesign.screenPadding)
                            if viewModel.displayedMessages.isEmpty {
                                pendingRequestNotice
                                if let error = transcriptError {
                                    Text(error).font(.callout).foregroundStyle(.orange)
                                        .padding(.horizontal, KTDesign.screenPadding)
                                }
                            }
                            if viewModel.displayedMessages.isEmpty && viewModel.transcriptWindow == nil {
                                emptyState
                                    .padding(.horizontal, KTDesign.screenPadding)
                                    .frame(maxWidth: conversationRailMaximumWidth)
                                    .frame(maxWidth: .infinity)
                            } else {
                                LazyVStack(spacing: 16) {
                                    if let window = viewModel.transcriptWindow {
                                        transcriptBoundary(window, older: true)
                                    }
                                    ForEach(viewModel.displayedMessages) { message in
                                        ChatBubble(message: message, commerceVisible: billing.commerceVisible, onCopy: copyMessage, onOpenTaskLink: { url in
                                            Task {
                                                await kora.openTaskLink(url, messageID: message.id, using: store,
                                                                        waitsForDismissal: showsDismissButton)
                                            }
                                        })
                                            .id(message.id)
                                    }
                                    if let window = viewModel.transcriptWindow {
                                        transcriptBoundary(window, older: false)
                                    }
                                    pendingRequestNotice
                                    if shouldShowTypingBubble {
                                        KoraTypingBubble()
                                            .id(koraTypingBubbleID)
                                    }
                                    if let error = transcriptError {
                                        Label(error, systemImage: "exclamationmark.triangle.fill")
                                            .font(.callout)
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 10)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    }
                                    Color.clear
                                        .frame(height: 1)
                                        .id(koraBottomAnchorID)
                                }
                                .scrollTargetLayout()
                                .padding(.horizontal, KTDesign.screenPadding)
                                .frame(maxWidth: conversationRailMaximumWidth)
                                .frame(maxWidth: .infinity)
                            }
                        case .requiresPersonal:
                            VStack(spacing: 12) {
                                switch AiRegionalOffer(viewModel.region.decision) {
                                case .available:
                                    PersonalRequiredView(featureKey: "ai_assistant") {
                                        subscriptionPresentation.present(.aiCredits, commerceVisible: billing.commerceVisible)
                                    }
                                case .blocked(let message):
                                    regionNotice(message, identifier: "kora-plan-region-notice")
                                case .checking:
                                    BillingAccessCheckingView(message: "Checking Kora availability.")
                                        .accessibilityIdentifier("kora-plan-region-notice")
                                }
                                KoraPrivacyHistoryCard(
                                    isDeleting: viewModel.isDeletingAllHistory,
                                    statusMessage: viewModel.historyStatusMessage,
                                    errorMessage: viewModel.conversationErrorMessage
                                ) {
                                    Task { await viewModel.deleteAllHistory(using: store) }
                                }
                            }
                            .padding(.horizontal, KTDesign.screenPadding)
                        case .checking:
                            BillingAccessCheckingView(message: "Checking Kora access with Kanban.")
                                .padding(.horizontal, KTDesign.screenPadding)
                        case .unavailable:
                            BillingUnavailableNotice(
                                message: billing.billingAvailabilityIssue?.message
                                    ?? "Kanban could not verify Kora access right now. Your account has not been changed."
                            ) {
                                await billing.refreshAccountBilling(forceRefresh: true)
                                if billing.aiAccess == .allowed {
                                    await viewModel.loadConversations(using: store, billing: billing)
                                }
                            }
                            .padding(.horizontal, KTDesign.screenPadding)
                        }
                    }
                    .padding(.bottom, 14)
                    .contentShape(Rectangle())
                }
                .background(Color.ktGroupedBackground)
                .koraScrollDismissesKeyboard()
                .scrollPosition(id: $transcriptScrollID)
                .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.01) { ids in
                    guard let window = viewModel.transcriptWindow else { return }
                    let visible = Set(ids)
                    for message in viewModel.messages {
                        viewModel.observeTranscript(message.id, visible: visible.contains(message.id), window: window)
                    }
                }
                .onChange(of: viewModel.transcriptPagingRequestID) {
                    guard let window = viewModel.transcriptWindow, let restored = window.restorationID,
                          transcriptScrollID.map({ id in !viewModel.messages.contains { $0.id == id } }) ?? true else { return }
                    transcriptScrollID = viewModel.transcriptPresentationID(for: restored)
                }
                .simultaneousGesture(TapGesture().onEnded {
                    isComposerFocused = false
                })
                .onChange(of: viewModel.displayedMessages.last?.id) {
                    guard let last = viewModel.displayedMessages.last else { return }
                    if viewModel.transcriptWindow != nil, viewModel.recentExchangeMessages.isEmpty,
                       last.id != viewModel.outgoingMessage?.id { return }
                    if ignoredLoadedConversationMessageID == last.id {
                        ignoredLoadedConversationMessageID = nil
                        return
                    }
                    if last.role == .assistant {
                        scheduleKoraScroll(.message(last.id, .top), proxy: proxy)
                    } else if shouldShowTypingBubble {
                        scheduleKoraScroll(.typing, proxy: proxy)
                    } else {
                        scheduleKoraScroll(.message(last.id, .bottom), proxy: proxy)
                    }
                }
                .onChange(of: shouldShowTypingBubble) {
                    guard shouldShowTypingBubble else { return }
                    scheduleKoraScroll(.typing, proxy: proxy)
                }
                .onChange(of: loadedConversationScrollRequestID) {
                    scheduleKoraScroll(.bottom, proxy: proxy, animated: false, layoutPasses: 2)
                }
                .onChange(of: transcriptError) {
                    guard transcriptError != nil else { return }
                    scheduleKoraScroll(.bottom, proxy: proxy, layoutPasses: 2)
                }
                .onChange(of: transcriptRecoveryScrollRequestID) {
                    guard billing.aiAccess == .allowed,
                          let target = currentTranscriptScrollTarget
                    else {
                        return
                    }
                    scheduleKoraScroll(target, proxy: proxy, animated: false, layoutPasses: 2)
                }
            }
            .ktInlineNavigationTitle()
            .toolbar {
                if showsDismissButton {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            isComposerFocused = false
                            kora.dismiss()
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if billing.aiAccess == .allowed {
                    composer
                }
            }
            .overlay(alignment: .bottom) {
                if let copyToastMessage {
                    Label(copyToastMessage, systemImage: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule())
                        .overlay {
                            Capsule()
                                .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
                        }
                        .padding(.bottom, 82)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onChange(of: viewModel.input) {
                viewModel.clearDraftQuote()
            }
            .modifier(KoraRegionObservation(region: viewModel.region))
            .onChange(of: billing.aiAccess) { previousAccess, currentAccess in
                handleAccessTransition(from: previousAccess, to: currentAccess)
            }
            .ktHideTabBar()
            .subscriptionPresentationHost(source: .aiCredits) {
                let workspaceAccess = store.hostedWorkspaceAccessResolution(
                    billingIsEnabled: billing.isEnabled,
                    billingAccess: billing.workspaceAccess,
                    billingIssue: billing.billingAvailabilityIssue,
                    accountVerificationErrorMessage: billing.accountVerificationErrorMessage,
                    billingRevision: billing.workspaceAccessRefreshRevision
                )
                if SubscriptionParentPresentationPolicy
                    .shouldDismissKoraAfterCreditsDismissal(
                        aiAccess: billing.aiAccess,
                        workspaceAccess: workspaceAccess
                    ) {
                    if billing.aiAccess == .requiresPersonal {
                        clearActiveConversationForDeniedAccess()
                    }
                    kora.dismiss()
                }
            }
            .sheet(item: $sharingRequest) { request in
                KoraSharingSheet(permission: request.permission, allowTitle: request.action.allowTitle) {
                    guard isCurrent(request) else { return }
                    request.permission.setAllowed(true)
                    perform(request)
                }
            }
            .sheet(isPresented: $isShowingKoraSettings, onDismiss: {
                if let request = settingsSuggestion {
                    settingsSuggestion = nil
                    presentOrPerform(request)
                }
            }) {
                KoraSettingsSheet(
                    selectedBoardId: Binding(
                        get: { viewModel.selectedBoardId },
                        set: { viewModel.selectedBoardId = $0 }
                    ),
                    boardScopeOwner: boardScopeOwner,
                    suggestions: suggestions,
                    hasConversation: hasConversation,
                    pendingReservedCredits: viewModel.pendingReservedCredits,
                    needsCreditTopUp: viewModel.needsCreditTopUp,
                    region: AiRegionalOffer(viewModel.region.decision),
                    newChat: { viewModel.clearConversation() },
                    sendSuggestion: { suggestion in
                        settingsSuggestion = sharingIntent(for: .suggestion(suggestion))
                    },
                    buyCredits: { subscriptionPresentation.present(.aiCredits, commerceVisible: billing.commerceVisible) }
                )
            }
            .sheet(isPresented: $isShowingKoraHistory) {
                let presentationID = historyPresentationID
                KoraHistorySheet(
                    viewModel: viewModel,
                    store: store,
                    billing: billing,
                    newChat: {
                        guard historyPresentationID == presentationID else { return }
                        historySelectionRequestID = UUID()
                        viewModel.startNewChat()
                        isShowingKoraHistory = false
                    },
                    selectConversation: { summary, window in
                        guard historyPresentationID == presentationID,
                              viewModel.isHistoryWindowCurrent(window, using: store) else { return }
                        let requestID = UUID()
                        historySelectionRequestID = requestID
                        Task {
                            guard historyPresentationID == presentationID, historySelectionRequestID == requestID,
                                  viewModel.isHistoryWindowCurrent(window, using: store) else { return }
                            guard billing.aiAccess == .allowed else {
                                isShowingKoraHistory = false
                                return
                            }
                            let selectionGeneration = viewModel.conversationSelectionGeneration
                            await viewModel.loadConversation(summary, using: store, billing: billing, expectedWindow: window)
                            guard historyPresentationID == presentationID, historySelectionRequestID == requestID,
                                  viewModel.isHistoryWindowCurrent(window, using: store),
                                  viewModel.conversationSelectionGeneration == (selectionGeneration &+ 1),
                                  viewModel.selectedConversation?.id == summary.id else { return }
                            ignoredLoadedConversationMessageID = viewModel.messages.last?.id
                            loadedConversationScrollRequestID = UUID()
                            isShowingKoraHistory = false
                        }
                    },
                    deleteConversation: { summary, window in
                        guard historyPresentationID == presentationID,
                              viewModel.isHistoryWindowCurrent(window, using: store) else { return }
                        Task {
                            guard historyPresentationID == presentationID,
                                  viewModel.isHistoryWindowCurrent(window, using: store) else { return }
                            await viewModel.deleteConversation(summary, using: store, window: window)
                        }
                    }
                )
                .task {
                    await viewModel.loadConversations(using: store, billing: billing, force: true)
                }
            }
            .onChange(of: isShowingKoraHistory) {
                historyPresentationID = UUID()
                historySelectionRequestID = UUID()
            }
            .sheet(isPresented: $isShowingKoraCapabilities) {
                KoraCapabilitiesSheet()
            }
            .task {
                if billing.overviewState == .unresolved {
                    await billing.refreshAccountBilling(forceRefresh: false)
                }
                await reconcileMountedAccess()
            }
            .task(id: boardScopeLoadIdentity) {
                await loadBoardScope()
            }
            .onDisappear {
                koraScrollTask?.cancel()
                koraScrollTask = nil
                copyToastDismissTask?.cancel()
                copyToastDismissTask = nil
            }
        }
    }

    @ViewBuilder
    private var pendingRequestNotice: some View {
        if let pending = viewModel.pendingExchangeMessage {
            Text(pending).font(.callout).foregroundStyle(.secondary)
            if let retry = viewModel.exchangeStatusRetryAt, retry > Date() {
                Text("Status can be checked after \(retry.formatted(date: .omitted, time: .standard)).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Check saved request status") {
                Task { await viewModel.checkPendingExchange(using: store) }
            }
            .frame(minHeight: 44)
            .disabled(viewModel.isCheckingExchange)
        }
    }

    @ViewBuilder
    private func transcriptBoundary(_ window: AiHistoryWindow<AiConversationMessage>, older: Bool) -> some View {
        if older, window.isLoading, window.items.isEmpty { ProgressView("Loading saved messages...") }
        if older ? window.hasMore : window.hasEarlier {
            Button(older ? "Older messages" : "Newer messages") {
                Task { await viewModel.pageTranscript(older: older, window: window, using: store) }
            }
            .frame(minHeight: 44)
            .disabled(window.isLoading || viewModel.isBusy)
        }
        if older, let count = window.totalCount {
            Text("\(window.items.count) of \(count) saved messages")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if older, let error = window.errorMessage {
            Text(error).font(.callout).foregroundStyle(.orange)
            if viewModel.selectedConversation != nil {
                Button("Refresh messages") {
                    Task { await viewModel.refreshTranscript(window: window, using: store) }
                }
                .frame(minHeight: 44)
                .disabled(window.isLoading)
            }
        }
    }

    private var contextSubtitle: String {
        if store.usesBoundedDiscoveryCatalogs, viewModel.selectedBoardId != nil {
            return "Focused on \(boardScopeLabel)"
        }
        if let selected = viewModel.selectedBoardId, let board = store.boards.first(where: { $0.id == selected }) {
            return "Focused on \(board.name)"
        }
        return "AI task assistant for your Kanban workspace."
    }

    @ViewBuilder
    private var koraHeaderActions: some View {
        if billing.aiAccess != .checking,
           billing.aiAccess != .unavailable {
            HStack(spacing: 2) {
                if billing.aiAccess == .allowed {
                    koraHeaderButton(
                        systemImage: "bubble.left.and.bubble.right",
                        accessibilityLabel: "Kora chats"
                    ) {
                        isShowingKoraHistory = true
                    }
                }

                if !dynamicTypeSize.isAccessibilitySize {
                    koraHeaderButton(
                        systemImage: "questionmark.circle",
                        accessibilityLabel: "What Kora can do"
                    ) {
                        isShowingKoraCapabilities = true
                    }
                }

                if billing.aiAccess == .allowed, hasConversation || !viewModel.input.isEmpty {
                    koraHeaderButton(systemImage: "plus.bubble", accessibilityLabel: "New chat") {
                        viewModel.startNewChat()
                    }
                }

                if dynamicTypeSize.isAccessibilitySize {
                    Menu {
                        Button {
                            isShowingKoraCapabilities = true
                        } label: {
                            Label("What Kora can do", systemImage: "questionmark.circle")
                        }
                        Button {
                            isShowingKoraSettings = true
                        } label: {
                            Label("Kora settings", systemImage: "slider.horizontal.3")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.headline)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("More Kora actions")
                } else {
                    koraHeaderButton(systemImage: "slider.horizontal.3", accessibilityLabel: "Kora settings") {
                        isShowingKoraSettings = true
                    }
                }
            }
            .padding(3)
            .background(.regularMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .stroke(.separator.opacity(0.2), lineWidth: 1)
            }
        }
    }

    private func koraHeaderButton(
        systemImage: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.headline)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var koraStatusBar: some View {
        HStack(spacing: 10) {
            boardScopeMenu
            Spacer(minLength: 8)
            if billing.commerceVisible { creditStatusPill }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
        }
    }

    @ViewBuilder
    private var boardScopeMenu: some View {
        if store.usesBoundedDiscoveryCatalogs {
            HostedAiBoardScopeButton(owner: boardScopeOwner, selectedBoardID: Binding(
                get: { viewModel.selectedBoardId },
                set: { viewModel.selectedBoardId = $0 }
            ))
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(.primary)
            .padding(.horizontal, 11)
            .background(Color.ktGroupedBackground, in: Capsule())
            .ktMinimumInteractionTarget()
        } else {
            legacyBoardScopeMenu
        }
    }

    private var legacyBoardScopeMenu: some View {
        Menu {
            Button("All boards") {
                viewModel.selectedBoardId = nil
            }
            ForEach(store.boards) { board in
                Button(board.name) {
                    viewModel.selectedBoardId = board.id
                }
            }
        } label: {
            Label(boardScopeLabel, systemImage: "scope")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(.primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Color.ktGroupedBackground, in: Capsule())
                .ktMinimumInteractionTarget()
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var creditStatusPill: some View {
        if billing.managedPurchaseControlsVisible {
            Button {
                subscriptionPresentation.present(.aiCredits, commerceVisible: billing.commerceVisible)
            } label: {
                creditStatusLabel
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens AI credits and plans")
        } else {
            creditStatusLabel
        }
    }

    private var creditStatusLabel: some View {
        Group {
            if billing.isLoadingUsage {
                Label("Updating credits", systemImage: "hourglass")
            } else if billing.usageSummaryErrorMessage != nil && billing.managedPurchaseControlsVisible {
                Label("Refresh credits", systemImage: "arrow.clockwise")
            } else if billing.usageSummaryErrorMessage == nil, let remaining = billing.creditBalance {
                Label("\(max(remaining - viewModel.pendingReservedCredits, 0)) credits", systemImage: "sparkles")
            } else {
                Label("Credits unavailable", systemImage: "exclamationmark.triangle")
            }
        }
        .font(.caption.weight(.semibold))
        .lineLimit(1)
        .foregroundStyle(billing.creditBalance == nil && !billing.isLoadingUsage ? .orange : .secondary)
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        .contentShape(Capsule())
        .ktMinimumInteractionTarget()
    }

    private var boardScopeLabel: String {
        if store.usesBoundedDiscoveryCatalogs {
            guard viewModel.selectedBoardId != nil else { return "All boards" }
            guard let identity = store.aiBoardScopeIdentity,
                  boardScopeOwner.contextIdentity == "\(identity):\(store.selectedWorkspaceId)",
                  !boardScopeOwner.hasLostAuthority,
                  boardScopeOwner.boards.selected?.id == viewModel.selectedBoardId else { return "Selected board" }
            return boardScopeOwner.boards.selected?.name ?? "Selected board"
        }
        if let selected = viewModel.selectedBoardId,
           let board = store.boards.first(where: { $0.id == selected }) {
            return board.name
        }
        return "All boards"
    }

    private var boardScopeLoadIdentity: String {
        "\(store.aiBoardScopeIdentity ?? "local"):\(viewModel.selectedBoardId ?? 0)"
    }

    private func loadBoardScope() async {
        guard let identity = store.aiBoardScopeIdentity,
              let api = store.aiBoardScopeAPI(matching: identity) else {
            boardScopeOwner.close()
            return
        }
        await boardScopeOwner.loadBoardScope(api: api, workspaceID: store.selectedWorkspaceId,
                                            ownerIdentity: identity, selectedID: viewModel.selectedBoardId,
                                            query: boardScopeOwner.boards.query)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "sparkles")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.blue)
            if case .blocked = AiRegionalOffer(viewModel.region.decision) {
                Text("Kora is unavailable").font(.title2.bold())
            } else {
                Text("What should we plan?")
                    .font(.title2.bold())
            }
            if viewModel.region.decision?.available == true {
                Text("Ask Kora about due work, overloaded columns, next steps, or draft board changes for review.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if !viewModel.isBusy && viewModel.region.decision?.available == true {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button {
                            sendSuggestion(suggestion)
                        } label: {
                            KoraPromptSuggestionLabel(suggestion: suggestion, isCompact: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .padding(.vertical, 24)
    }

    private var composer: some View {
        VStack(spacing: 0) {
            Divider()
                .opacity(0.55)
            if billing.commerceVisible { composerCreditStatus }
            switch AiRegionalOffer(viewModel.region.decision) {
            case .checking:
                ProgressView("Checking Kora availability").controlSize(.small)
            case .blocked(let message):
                regionNotice(message)
                    .padding(.horizontal, KTDesign.screenPadding)
            case .available:
                EmptyView()
            }
            HStack(alignment: .bottom, spacing: 10) {
                composerTextField
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        composerInputBorder
                    }

                KoraSendButton(isBusy: viewModel.isSendingOrCheckingRegion, canSend: canSend) {
                    sendCurrentMessage()
                }
            }
            .padding(.horizontal, KTDesign.screenPadding)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .frame(maxWidth: conversationRailMaximumWidth)
        }
            .frame(maxWidth: .infinity)
            .background {
                Color.ktGroupedBackground
                    .ignoresSafeArea(edges: .bottom)
            }
    }

    @ViewBuilder
    private var composerTextField: some View {
        let field = TextField(
            "Ask Kora...",
            text: Binding(
                get: { viewModel.input },
                set: { viewModel.input = $0 }
            ),
            axis: .vertical
        )
            .lineLimit(1...5)
            .font(.body)
            .focused($isComposerFocused)
            .submitLabel(.send)
            .onSubmit(sendCurrentMessage)

        if platform.isDesktop {
            // AppKit's automatic field bezel would otherwise sit inside the
            // explicit rounded composer well and create a second gray layer.
            field.textFieldStyle(.plain)
        } else {
            field
        }
    }

    @ViewBuilder
    private var composerInputBorder: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if platform.isDesktop, isComposerFocused {
            shape.strokeBorder(Color.accentColor, lineWidth: 2)
        } else if platform.isDesktop, colorSchemeContrast == .increased {
            shape.strokeBorder(Color.primary.opacity(0.42), lineWidth: 1)
        } else if platform.isDesktop {
            shape.strokeBorder(.separator.opacity(0.55), lineWidth: 1)
        } else {
            shape.stroke(.separator.opacity(0.2), lineWidth: 1)
        }
    }

    @ViewBuilder
    private var composerCreditStatus: some View {
        let hasDraft = !viewModel.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let quote = viewModel.usageQuote, hasDraft {
            QuoteSummaryView(quote: quote)
                .padding(.horizontal, KTDesign.screenPadding)
                .padding(.top, 10)
                .frame(maxWidth: conversationRailMaximumWidth)
        } else if hasDraft {
            HStack(spacing: 10) {
                if let remaining = billing.creditBalance {
                    Label("\(remaining) credits available", systemImage: "sparkles")
                        .foregroundStyle(.secondary)
                } else if billing.isLoadingUsage {
                    Label("Checking credits", systemImage: "hourglass")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Credit balance unavailable", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                Spacer(minLength: 8)
                Button {
                    requestSharing(for: .estimate)
                } label: {
                    Text("Estimate")
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isBusy || viewModel.region.decision?.available != true)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, KTDesign.screenPadding)
            .padding(.top, 10)
            .frame(maxWidth: conversationRailMaximumWidth)
        }
    }

    private var canSend: Bool {
        viewModel.region.decision?.available == true && !viewModel.isSendingOrCheckingRegion
            && !viewModel.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendCurrentMessage() {
        guard canSend, billing.aiAccess == .allowed else { return }
        isComposerFocused = false
        requestSharing(for: .message)
    }

    private func sendSuggestion(_ suggestion: String) {
        guard billing.aiAccess == .allowed else {
            isShowingKoraSettings = false
            return
        }
        isComposerFocused = false
        requestSharing(for: .suggestion(suggestion))
    }

    private enum SharingAction {
        case estimate, message, suggestion(String)

        var allowTitle: LocalizedStringKey {
            if case .estimate = self { return "Allow and estimate" }
            return "Allow and send"
        }
    }

    private struct SharingRequest: Identifiable {
        let id = UUID()
        let permission: KoraSharingPermission
        let action: SharingAction
        let accountGeneration: UInt
        let workspaceID: Int
        let boardID: Int?
        let conversationGeneration: UInt
        let draft: String
    }

    private func requestSharing(for action: SharingAction) {
        if let request = sharingIntent(for: action) { presentOrPerform(request) }
    }

    private func sharingIntent(for action: SharingAction) -> SharingRequest? {
        guard viewModel.region.decision?.available == true, let permission = KoraSharingPermission(store: store),
              billing.aiAccess == .allowed else { return nil }
        return SharingRequest(permission: permission, action: action,
                              accountGeneration: store.accountSessionGeneration, workspaceID: store.selectedWorkspaceId,
                              boardID: viewModel.selectedBoardId, conversationGeneration: viewModel.conversationSelectionGeneration,
                              draft: viewModel.input)
    }

    private func presentOrPerform(_ request: SharingRequest) {
        guard isCurrent(request) else { return }
        if request.permission.isAllowed() {
            perform(request)
        } else {
            sharingRequest = request
        }
    }

    private func isCurrent(_ request: SharingRequest) -> Bool {
        viewModel.region.decision?.available == true && KoraSharingPermission(store: store) == request.permission
            && billing.aiAccess == .allowed && store.accountSessionGeneration == request.accountGeneration
            && store.selectedWorkspaceId == request.workspaceID && viewModel.selectedBoardId == request.boardID
            && viewModel.conversationSelectionGeneration == request.conversationGeneration && viewModel.input == request.draft
    }

    private func perform(_ request: SharingRequest) {
        Task {
            guard isCurrent(request), request.permission.isAllowed() else { return }
            switch request.action {
            case .estimate: await viewModel.refreshQuote(using: store, billing: billing)
            case .message: await viewModel.send(using: store, billing: billing)
            case .suggestion(let prompt): await viewModel.send(using: store, billing: billing, prompt: prompt)
            }
        }
    }

    private enum KoraScrollTarget {
        case message(AiChatMessage.ID, UnitPoint)
        case typing
        case bottom
    }

    private var currentTranscriptScrollTarget: KoraScrollTarget? {
        guard let lastMessage = viewModel.displayedMessages.last else { return nil }
        if shouldShowTypingBubble {
            return .typing
        }
        return lastMessage.role == .assistant
            ? .message(lastMessage.id, .top)
            : .message(lastMessage.id, .bottom)
    }

    private func handleAccessTransition(
        from previousAccess: BillingFeatureAccess,
        to currentAccess: BillingFeatureAccess
    ) {
        let isPresentingPlans = SubscriptionParentPresentationPolicy.defersFeatureCleanup(
            whilePresentingPlans: subscriptionPresentation.isPresenting(.aiCredits)
        )
        let resolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: previousAccess,
            currentAccess: currentAccess,
            isPresentingPlans: isPresentingPlans,
            conversationHistoryNeedsInitialLoad: currentAccess == .allowed
                && !viewModel.hasLoadedConversationHistory
        )

        applyAccessResolution(resolution)
    }

    private func reconcileMountedAccess() async {
        let currentAccess = billing.aiAccess
        let resolution = KoraAccessTransitionPolicy.resolve(
            previousAccess: nil,
            currentAccess: currentAccess,
            isPresentingPlans: SubscriptionParentPresentationPolicy
                .defersFeatureCleanup(
                    whilePresentingPlans: subscriptionPresentation.isPresenting(.aiCredits)
                ),
            conversationHistoryNeedsInitialLoad: currentAccess == .allowed
                && !viewModel.hasLoadedConversationHistory
        )

        applyAccessResolution(resolution, startsHistoryLoad: false)
        if billing.aiAccess == .allowed, hasConversation {
            transcriptRecoveryScrollRequestID = UUID()
        }
        if resolution.shouldLoadConversationHistory {
            await viewModel.loadConversations(using: store, billing: billing)
        }
    }

    private func applyAccessResolution(
        _ resolution: KoraAccessTransitionResolution,
        startsHistoryLoad: Bool = true
    ) {
        switch resolution.activeConversationAction {
        case .preserve, .deferCleanup:
            break
        case .clear:
            clearActiveConversationForDeniedAccess()
        }

        if resolution.shouldDismissSecondaryPresentations {
            isShowingKoraSettings = false
            isShowingKoraHistory = false
            isShowingKoraCapabilities = false
        }

        if startsHistoryLoad, resolution.shouldLoadConversationHistory {
            Task { await viewModel.loadConversations(using: store, billing: billing) }
        }

        if resolution.shouldRestoreTranscriptScroll, hasConversation {
            transcriptRecoveryScrollRequestID = UUID()
        }
    }

    private func clearActiveConversationForDeniedAccess() {
        kora.reconcileAccess(.requiresPersonal, defersAuthoritativeCleanup: false)
    }

    private func scheduleKoraScroll(
        _ target: KoraScrollTarget,
        proxy: ScrollViewProxy,
        animated: Bool = true,
        layoutPasses: Int = 1
    ) {
        koraScrollTask?.cancel()
        koraScrollTask = Task { @MainActor in
            for _ in 0..<layoutPasses {
                await Task.yield()
                guard !Task.isCancelled else { return }
            }

            let scroll = {
                switch target {
                case let .message(id, anchor):
                    proxy.scrollTo(id, anchor: anchor)
                case .typing:
                    proxy.scrollTo(koraTypingBubbleID, anchor: .bottom)
                case .bottom:
                    proxy.scrollTo(koraBottomAnchorID, anchor: .bottom)
                }
            }

            if animated && !reduceMotion {
                withAnimation(.easeOut(duration: 0.22), scroll)
            } else {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction, scroll)
            }
        }
    }

    private func copyMessage(_ content: String) {
        MessageClipboard.copy(content)
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        copyToastDismissTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            copyToastMessage = "Copied message"
        }
        copyToastDismissTask = Task {
            try? await Task.sleep(for: .milliseconds(1450))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeIn(duration: 0.18)) {
                    copyToastMessage = nil
                }
            }
        }
    }

    private var transcriptError: String? {
        // The composer already presents the region notice; don't repeat it or
        // scroll the transcript to a second copy when a send is refused.
        let error = viewModel.errorMessage
        if case .blocked(let notice) = AiRegionalOffer(viewModel.region.decision), error == notice {
            return nil
        }
        return error
    }

    private func regionNotice(_ message: String, identifier: String = "kora-region-unavailable") -> some View {
        VStack(spacing: 4) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(identifier)
            Button {
                Task {
                    guard viewModel.region.decision?.available == false else { return }
                    await viewModel.region.refresh(using: store)
                }
            } label: {
                Text("Check again").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Check Kora availability again")
        }
    }
}

private struct HostedAiBoardScopeButton: View {
    @Environment(WorkspaceStore.self) private var store
    let owner: TaskEditorCatalogViewport
    @Binding var selectedBoardID: Int?
    @State private var isShowingPicker = false

    private var label: String {
        guard selectedBoardID != nil else { return "All boards" }
        guard let identity = store.aiBoardScopeIdentity,
              owner.contextIdentity == "\(identity):\(store.selectedWorkspaceId)",
              !owner.hasLostAuthority, owner.boards.selected?.id == selectedBoardID else { return "Selected board" }
        return owner.boards.selected?.name ?? "Selected board"
    }

    var body: some View {
        Button { isShowingPicker = true } label: {
            Label(label, systemImage: "scope")
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Board scope: \(label)")
        .sheet(isPresented: $isShowingPicker) {
            if let identity = store.aiBoardScopeIdentity {
                AiBoardScopePicker(owner: owner, selectedBoardID: $selectedBoardID,
                                   identity: identity, workspaceID: store.selectedWorkspaceId)
            }
        }
    }
}

private struct AiBoardScopePicker: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let owner: TaskEditorCatalogViewport
    @Binding var selectedBoardID: Int?
    let identity: String
    let workspaceID: Int
    @State private var query = ""
    @State private var scrollID: Int?

    private var isCurrent: Bool {
        store.aiBoardScopeIdentity == identity
            && owner.contextIdentity == "\(identity):\(workspaceID)"
    }

    var body: some View {
        let renderedOwner = owner.selectionOwner
        let renderedWindow = owner.boards.window
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if isCurrent {
                        Button("All boards") {
                            choose(nil, window: renderedWindow, renderedOwner: renderedOwner)
                        }
                        .frame(minHeight: 44)
                        if let selected = owner.boards.selected {
                            Text("Selected: \(selected.name)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let window = renderedWindow {
                            if window.hasEarlier {
                                pageButton("Previous options", window: window, renderedOwner: renderedOwner, forward: false)
                            }
                            ForEach(window.items) { board in
                                Button {
                                    choose(board, window: window, renderedOwner: renderedOwner)
                                } label: {
                                    HStack {
                                        Text(board.name).frame(maxWidth: .infinity, alignment: .leading)
                                        if selectedBoardID == board.id { Image(systemName: "checkmark.circle.fill") }
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(board.id)
                            }
                            if window.hasMore {
                                pageButton("More options", window: window, renderedOwner: renderedOwner, forward: true)
                            }
                            if window.isLoading || owner.isLoading { ProgressView("Loading options") }
                            if !window.isLoading, !owner.isLoading, window.items.isEmpty, owner.errorMessage == nil {
                                ContentUnavailableView.search(text: query)
                            }
                        }
                        if let error = owner.errorMessage ?? owner.boards.window?.errorMessage {
                            Text(error).foregroundStyle(.secondary)
                            Button("Try again") { Task { await reload(force: true) } }
                                .frame(minHeight: 44)
                        }
                    } else {
                        ProgressView("Loading options")
                    }
                }
                .scrollTargetLayout()
                .padding(24)
            }
            .scrollPosition(id: $scrollID)
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
                guard let window = renderedWindow, admits(window, renderedOwner: renderedOwner) else { return }
                let visible = Set(ids)
                let items = window.items
                let indices = items.indices.filter { visible.contains(items[$0].id) }
                window.visibleTaskID = indices.first.map { items[$0].id }
                window.pinnedTaskIDs = visible
                guard let first = indices.first, let last = indices.last else { return }
                Task {
                    guard admits(window, renderedOwner: renderedOwner) else { return }
                    if first < 10, window.hasEarlier { await window.loadPrevious() }
                    else if last >= items.count - 15, window.hasMore { await window.loadNext() }
                    if admits(window, renderedOwner: renderedOwner) { owner.synchronizeFailures() }
                }
            }
            .searchable(text: $query, prompt: "Search boards")
            .navigationTitle("Board scope")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.frame(minWidth: 44, minHeight: 44)
                }
            }
            .task(id: query) { await reload(force: false) }
            .onChange(of: store.aiBoardScopeIdentity) {
                if store.aiBoardScopeIdentity != identity { dismiss() }
            }
        }
        .ktAdaptiveSheetSizing()
    }

    private func admits(_ window: AgendaItemWindow<Board>, renderedOwner: UUID) -> Bool {
        isCurrent && owner.ownsSelection(renderedOwner) && owner.boards.window === window
    }

    private func choose(_ board: Board?, window: AgendaItemWindow<Board>?, renderedOwner: UUID) {
        guard isCurrent, owner.selectBoardScope(board, from: window, owner: renderedOwner) else { return }
        selectedBoardID = board?.id
        dismiss()
    }

    private func pageButton(_ title: String, window: AgendaItemWindow<Board>, renderedOwner: UUID, forward: Bool) -> some View {
        Button(title) {
            Task {
                guard admits(window, renderedOwner: renderedOwner) else { return }
                if forward { await window.loadNext() } else { await window.loadPrevious() }
                if admits(window, renderedOwner: renderedOwner) { owner.synchronizeFailures() }
            }
        }
        .frame(minHeight: 44)
    }

    private func reload(force: Bool) async {
        guard let api = store.aiBoardScopeAPI(matching: identity) else { return }
        await owner.loadBoardScope(api: api, workspaceID: workspaceID, ownerIdentity: identity,
                                   selectedID: selectedBoardID, query: query, force: force)
    }
}

struct KoraSettingsSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @Environment(\.dismiss) private var dismiss

    @Binding var selectedBoardId: Int?
    let boardScopeOwner: TaskEditorCatalogViewport
    let suggestions: [String]
    let hasConversation: Bool
    let pendingReservedCredits: Int
    let needsCreditTopUp: Bool
    let region: AiRegionalOffer
    let newChat: () -> Void
    let sendSuggestion: (String) -> Void
    let buyCredits: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SectionPanel(title: "Context", subtitle: store.selectedWorkspaceName) {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Kora will answer from this board scope.", systemImage: "scope")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)

                            if store.usesBoundedDiscoveryCatalogs {
                                HostedAiBoardScopeButton(owner: boardScopeOwner, selectedBoardID: $selectedBoardId)
                            } else {
                                Picker("Board scope", selection: Binding(get: { selectedBoardId ?? 0 }, set: { selectedBoardId = $0 == 0 ? nil : $0 })) {
                                    Text("All boards").tag(0)
                                    ForEach(store.boards) { board in
                                        Text(board.name).tag(board.id)
                                    }
                                }
                                .pickerStyle(.menu)
                            }
                        }
                    }

                    if billing.commerceVisible {
                        SectionPanel(title: "AI credits", subtitle: "Account balance") {
                            AICreditSummaryView(
                                style: .compact,
                                pendingReservedCredits: pendingReservedCredits,
                                showTopUpAction: billing.shouldShowCreditTopUp(region: region, needsTopUp: needsCreditTopUp),
                                onBuyCredits: {
                                    dismiss()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        buyCredits()
                                    }
                                }
                            )
                        }

                    }
                    SectionPanel(title: "Conversation", subtitle: hasConversation ? "Current chat" : "Starter prompts") {
                        VStack(alignment: .leading, spacing: 12) {
                            if hasConversation {
                                Button {
                                    newChat()
                                    dismiss()
                                } label: {
                                    Label("New chat", systemImage: "plus.bubble")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.bordered)
                            }

                            switch region {
                            case .checking:
                                ProgressView("Checking Kora availability")
                            case .blocked(let message):
                                Text(message).foregroundStyle(.secondary)
                            case .available:
                                Text("Prompt ideas")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)

                                VStack(spacing: 8) {
                                    ForEach(suggestions, id: \.self) { suggestion in
                                        Button {
                                            dismiss()
                                            sendSuggestion(suggestion)
                                        } label: {
                                            KoraPromptSuggestionLabel(suggestion: suggestion, isCompact: false)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(KTDesign.screenPadding)
            }
            .background(Color.ktGroupedBackground)
            .navigationTitle("Kora settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 460, idealWidth: 560, maximumWidth: 700,
                               minimumHeight: 420, idealHeight: 620, maximumHeight: 820)
    }
}

struct KoraHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    var viewModel: AIChatViewModel
    var store: WorkspaceStore
    var billing: BillingStore
    var newChat: () -> Void
    var selectConversation: (AiConversationSummary, AiHistoryWindow<AiConversationSummary>?) -> Void
    var deleteConversation: (AiConversationSummary, AiHistoryWindow<AiConversationSummary>?) -> Void
    private struct DeleteTarget: Identifiable {
        let id = UUID()
        let conversation: AiConversationSummary
        let window: AiHistoryWindow<AiConversationSummary>?
    }
    @State private var pendingDelete: DeleteTarget?
    @State private var scrollID: Int64?

    var body: some View {
        let renderedWindow = viewModel.historyWindow
        let renderedOwner = viewModel.historyCallbackOwner(using: store)
        let renderedDeleteTarget = pendingDelete
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Section {
                        Button {
                            guard viewModel.isHistoryCallbackCurrent(renderedOwner, window: renderedWindow, using: store) else { return }
                            newChat()
                        } label: {
                            Label("New chat", systemImage: "plus.bubble")
                        }
                    }

                    Section("Recent chats") {
                        if let window = viewModel.historyWindow {
                            historyBoundary(window, older: false)
                            if let count = window.totalCount {
                                Text("\(count) \(count == 1 ? "chat" : "chats")").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if (viewModel.isLoadingConversations || viewModel.historyWindow?.isLoading == true) && viewModel.conversations.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Loading chats...")
                                    .foregroundStyle(.secondary)
                            }
                        } else if viewModel.conversations.isEmpty && viewModel.conversationErrorMessage == nil {
                            ContentUnavailableView(
                                "No Kora chats yet",
                                systemImage: "bubble.left.and.bubble.right",
                                description: Text("Start a chat and it will appear here.")
                            )
                        } else {
                            ForEach(viewModel.conversations) { conversation in
                                KoraConversationRow(
                                    conversation: conversation,
                                    isSelected: viewModel.selectedConversation?.id == conversation.id,
                                    isDeleting: viewModel.deletingConversationId == conversation.id,
                                    select: {
                                        guard viewModel.isHistoryWindowCurrent(renderedWindow, using: store) else { return }
                                        selectConversation(conversation, renderedWindow)
                                    },
                                    delete: {
                                        guard viewModel.isHistoryWindowCurrent(renderedWindow, using: store) else { return }
                                        pendingDelete = DeleteTarget(conversation: conversation, window: renderedWindow)
                                    }
                                )
                                .id(conversation.id)
                                .onScrollVisibilityChange(threshold: 0.01) { visible in
                                    guard let window = renderedWindow,
                                          viewModel.isHistoryWindowCurrent(window, using: store),
                                          window.items.contains(where: { $0.id == conversation.id }) else { return }
                                    if visible { window.visibleIDs.insert(conversation.id) }
                                    else { window.visibleIDs.remove(conversation.id) }
                                    window.visibleID = window.items.first(where: { window.visibleIDs.contains($0.id) })?.id
                                }
                            }
                        }
                        if let window = viewModel.historyWindow { historyBoundary(window, older: true) }
                    }

                    if let error = viewModel.conversationErrorMessage {
                        Section {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Button("Refresh chats") {
                                guard viewModel.isHistoryCallbackCurrent(renderedOwner, window: renderedWindow, using: store) else { return }
                                Task {
                                    guard viewModel.isHistoryCallbackCurrent(renderedOwner, window: renderedWindow, using: store) else { return }
                                    await viewModel.loadConversations(using: store, billing: billing, force: true)
                                }
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(KTDesign.screenPadding)
            }
            .scrollPosition(id: $scrollID)
            .onChange(of: viewModel.historyPagingRequestID) {
                guard let window = viewModel.historyWindow, let restored = window.restorationID,
                      scrollID.map({ id in !window.items.contains { $0.id == id } }) ?? true else { return }
                scrollID = restored
            }
            .onChange(of: store.accountSessionGeneration) { pendingDelete = nil }
            .onChange(of: store.selectedWorkspaceId) { pendingDelete = nil }
            .navigationTitle("Kora chats")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog(
                "Delete chat?",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: {
                        if !$0, pendingDelete?.id == renderedDeleteTarget?.id { pendingDelete = nil }
                    }
                ),
                presenting: renderedDeleteTarget
            ) { target in
                Button("Delete Chat", role: .destructive) {
                    guard pendingDelete?.id == target.id,
                          viewModel.isHistoryWindowCurrent(target.window, using: store) else { return }
                    deleteConversation(target.conversation, target.window)
                    pendingDelete = nil
                }
            } message: { target in
                Text("\"\(target.conversation.title)\" will be removed from your Kora history.")
            }
        }
        .ktAdaptiveSheetSizing(
            minimumWidth: 460, idealWidth: 560, maximumWidth: 700,
            minimumHeight: 360, idealHeight: 520, maximumHeight: 720
        )
    }

    @ViewBuilder
    private func historyBoundary(_ window: AiHistoryWindow<AiConversationSummary>, older: Bool) -> some View {
        if older ? window.hasMore : window.hasEarlier {
            Button(older ? "Older chats" : "Newer chats") {
                Task { await viewModel.pageHistory(older: older, window: window, using: store) }
            }
            .frame(minHeight: 44)
            .disabled(window.isLoading)
        }
    }
}

struct KoraConversationRow: View {
    var conversation: AiConversationSummary
    var isSelected: Bool
    var isDeleting: Bool
    var select: () -> Void
    var delete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: select) {
                HStack(spacing: 12) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "bubble.left")
                        .foregroundStyle(isSelected ? .green : .blue)
                        .frame(width: 28)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(conversation.title.isEmpty ? "Kora chat" : conversation.title)
                            .font(.headline)
                            .lineLimit(2)
                        Text(conversation.lastMessageAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(conversation.title.isEmpty ? "Kora chat" : conversation.title)
            .accessibilityValue(conversation.lastMessageAt.formatted(date: .abbreviated, time: .shortened))
            .accessibilityHint("Open conversation")
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if isDeleting {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 44, height: 44)
            } else {
                Menu {
                    Button(role: .destructive) {
                        delete()
                    } label: {
                        Label("Delete chat", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Chat actions")
            }
        }
    }
}

struct KoraCapabilitiesSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    KoraCapabilityGroup(
                        title: "Understand work",
                        icon: "magnifyingglass",
                        items: ["Summarize boards", "Find due work", "Find high-priority tasks", "Plan next steps"]
                    )
                    KoraCapabilityGroup(
                        title: "Update tasks",
                        icon: "checklist",
                        items: ["Create tasks", "Move tasks", "Archive tasks", "Add checklist steps", "Mark steps complete"]
                    )
                    KoraCapabilityGroup(
                        title: "Activity",
                        icon: "text.bubble",
                        items: ["Post task activity updates as Kora", "Delete activity updates when the target entry is clear"]
                    )
                    KoraCapabilityGroup(
                        title: "Context",
                        icon: "scope",
                        items: ["Use all boards or a specific board as the working context", "Ask a short follow-up when a task or activity target is unclear"]
                    )
                }
                .padding(KTDesign.screenPadding)
            }
            .background(Color.ktGroupedBackground)
            .navigationTitle("What can Kora do?")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 460, idealWidth: 560, maximumWidth: 700,
                               minimumHeight: 420, idealHeight: 620, maximumHeight: 820)
    }
}

private struct KoraCapabilityGroup: View {
    var title: String
    var icon: String
    var items: [String]

    var body: some View {
        SectionPanel(title: title) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(items, id: \.self) { item in
                    Label(item, systemImage: icon)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                }
            }
        }
    }
}

private struct KoraPrivacyHistoryCard: View {
    var isDeleting: Bool
    var statusMessage: String?
    var errorMessage: String?
    var deleteAll: () -> Void
    @State private var isConfirming = false

    var body: some View {
        SectionPanel(title: "Kora privacy", subtitle: "Conversation history") {
            VStack(alignment: .leading, spacing: 12) {
                Text(AppConfiguration.independent
                    ? "You can still delete saved Kora prompts and responses."
                    : "You can delete saved Kora prompts and responses even without the Personal plan.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let statusMessage {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                Button(role: .destructive) {
                    isConfirming = true
                } label: {
                    if isDeleting {
                        HStack {
                            ProgressView()
                                .controlSize(.small)
                            Text("Deleting history...")
                        }
                    } else {
                        Label("Delete Kora conversation history", systemImage: "trash")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isDeleting)
            }
        }
        .confirmationDialog("Delete Kora history?", isPresented: $isConfirming) {
            Button("Delete History", role: .destructive) {
                deleteAll()
            }
        } message: {
            Text("This removes saved Kora prompts and responses from your account.")
        }
    }
}

private struct QuoteSummaryView: View {
    var quote: BillingUsageQuoteResponse

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: quote.allowed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(quote.allowed ? .green : .orange)
            Text("Estimated—up to \(quote.estimatedQuantity) credits")
                .fontWeight(.semibold)
            Text("\u{00b7}")
                .foregroundStyle(.tertiary)
            Text(quote.allowed ? "At least \(max(quote.availableQuantity - quote.estimatedQuantity, 0)) remaining" : "\(quote.insufficientQuantity ?? 0) more credits needed")
                .foregroundStyle(quote.allowed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

struct ChatBubble: View {
    @Environment(\.ktPlatformContext) private var platform
    var message: AiChatMessage
    var commerceVisible = false
    var displayedCharge: Int? { commerceVisible ? message.chargedCredits : nil }
    var onCopy: (String) -> Void
    var onOpenTaskLink: (URL) -> Void

    private var isUser: Bool {
        message.role == .user
    }

    private var layoutPolicy: KoraLayoutPolicy {
        KoraLayoutPolicy.resolve(for: platform)
    }

    var body: some View {
        Group {
            if isUser {
                userMessage
            } else {
                assistantMessage
            }
        }
    }

    private var userMessage: some View {
        Group {
            switch layoutPolicy.userBubbleWidthBehavior {
            case .legacyPhone:
                legacyPhoneUserMessage
            case .contentHugging:
                contentHuggingUserMessage
            }
        }
    }

    private var legacyPhoneUserMessage: some View {
        HStack(alignment: .top) {
            Spacer(minLength: 48)
            VStack(alignment: .leading, spacing: 0) {
                userMessageText(expandsHorizontally: true)
                copyButton(label: "Copy your message")
            }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 2)
                .frame(maxWidth: layoutPolicy.userBubbleMaximumWidth, alignment: .leading)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    private var contentHuggingUserMessage: some View {
        HStack(alignment: .top) {
            Spacer(minLength: 48)
            ViewThatFits(in: .horizontal) {
                userBubble(expandsHorizontally: false)
                    .fixedSize(horizontal: true, vertical: false)

                userBubble(expandsHorizontally: true)
                    .frame(maxWidth: layoutPolicy.userBubbleMaximumWidth, alignment: .leading)
            }
            .frame(maxWidth: layoutPolicy.userBubbleMaximumWidth, alignment: .trailing)
        }
    }

    private func userBubble(expandsHorizontally: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            userMessageText(expandsHorizontally: expandsHorizontally)
            copyButton(label: "Copy your message")
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 2)
        .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func userMessageText(expandsHorizontally: Bool) -> some View {
        KoraUserMessageText(content: message.content, onCopy: onCopy)
            .frame(maxWidth: expandsHorizontally ? .infinity : nil, alignment: .leading)
    }

    private var assistantMessage: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.14))
                Image(systemName: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                Text("Kora")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if !displayedAssistantContent.isEmpty {
                    MarkdownText(displayedAssistantContent)
                        .font(.body)
                        .textSelection(.enabled)
                        .copyMessageContextMenu(displayedAssistantContent, onCopy: onCopy)
                        .environment(\.openURL, OpenURLAction { url in
                            if url.scheme == nil {
                                onOpenTaskLink(url)
                                return .handled
                            }
                            return ["https", "http"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
                        })
                }

                if !remainingActions.isEmpty {
                    KoraActionResultsView(actions: remainingActions)
                }

                if let chargedCredits = displayedCharge {
                    Text(CountLabelText.creditsUsed(chargedCredits))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                if !displayedAssistantContent.isEmpty {
                    #if os(macOS)
                    HStack(spacing: 12) {
                        copyButton(label: "Copy Kora message")
                        KoraTaskReferenceActions(references: KoraReadResult.taskReferences(in: message),
                                                 onOpenTaskLink: onOpenTaskLink)
                    }
                    #else
                    copyButton(label: "Copy Kora message")
                    #endif
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    private var displayedAssistantContent: String {
        KoraReadResult.content(message.actions) ?? message.content
    }

    private var remainingActions: [AiConversationAction] {
        message.actions.filter { !KoraReadResult.isFinishedRead($0) }
    }

    private func copyButton(label: String) -> some View {
        Button {
            onCopy(message.role == .user ? message.content : displayedAssistantContent)
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .ktMinimumInteractionTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Keep the native selectable text's accessibility label on macOS. Overriding it
/// causes SwiftUI/AppKit to recurse resolving AXDescription on macOS 27. A hint
/// preserves speaker context without replacing that label or disabling selection.
struct KoraUserMessageText: View {
    let content: String
    let onCopy: (String) -> Void

    var body: some View {
        #if os(macOS)
        selectableText.accessibilityHint("Your message")
        #else
        selectableText.accessibilityLabel("You said: \(content)")
        #endif
    }

    private var selectableText: some View {
        Text(content)
            .font(.body)
            .textSelection(.enabled)
            .copyMessageContextMenu(content, onCopy: onCopy)
    }
}

private struct KoraTypingBubble: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.14))
                Image(systemName: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Kora")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Thinking through the board...")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct KoraActionResultsView: View {
    var actions: [AiConversationAction]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(actions) { action in
                KoraActionResultRow(action: action)
            }
        }
    }
}

private struct KoraActionResultRow: View {
    var action: AiConversationAction

    private var normalizedStatus: String {
        action.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isPending: Bool {
        ["pending", "running", "in_progress"].contains(normalizedStatus)
    }

    private var isSuccessful: Bool {
        action.success == true || ["applied", "completed", "succeeded", "success"].contains(normalizedStatus)
    }

    private var isFailed: Bool {
        action.success == false || ["failed", "error"].contains(normalizedStatus)
    }

    private var title: String {
        let description = action.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty { return description }
        return action.name
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }

    private var detail: String? {
        let result = action.resultContent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !result.isEmpty { return result }
        let status = normalizedStatus.replacingOccurrences(of: "_", with: " ")
        return status.isEmpty ? nil : status.capitalized
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if isPending {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: isSuccessful ? "checkmark.circle.fill" : isFailed ? "exclamationmark.triangle.fill" : "circle.dotted")
                        .foregroundStyle(isSuccessful ? .green : isFailed ? .red : .secondary)
                }
            }
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

private enum MessageClipboard {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

private struct MarkdownText: View {
    let content: String

    init(_ content: String) {
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(MarkdownBlock.parse(content).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let text):
                    Text(Self.inlineMarkdown(text))
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                case .paragraph(let text):
                    Text(Self.inlineMarkdown(text))
                        .fixedSize(horizontal: false, vertical: true)
                case .bullet(let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(Self.inlineMarkdown(text))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                case .numbered(let ordinal, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(ordinal).")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(Self.inlineMarkdown(text))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private static func inlineMarkdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }
}

private enum MarkdownBlock {
    case heading(String)
    case paragraph(String)
    case bullet(String)
    case numbered(Int, String)

    static func parse(_ content: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraphLines: [String] = []

        func flushParagraph() {
            let paragraph = paragraphLines
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph))
            }
            paragraphLines.removeAll()
        }

        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                flushParagraph()
                continue
            }

            if let heading = markdownHeading(trimmed) ?? boldOnlyHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(heading))
            } else if let bullet = bulletText(trimmed) {
                flushParagraph()
                blocks.append(.bullet(bullet))
            } else if let numbered = numberedText(trimmed) {
                flushParagraph()
                blocks.append(.numbered(numbered.ordinal, numbered.text))
            } else if looksLikePlainHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(trimmed))
            } else {
                paragraphLines.append(trimmed)
            }
        }

        flushParagraph()
        return blocks
    }

    private static func markdownHeading(_ line: String) -> String? {
        guard line.hasPrefix("#") else { return nil }
        let stripped = line.drop(while: { $0 == "#" || $0 == " " })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    private static func boldOnlyHeading(_ line: String) -> String? {
        guard line.hasPrefix("**"), line.hasSuffix("**"), line.count > 4 else { return nil }
        return String(line.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func bulletText(_ line: String) -> String? {
        for marker in ["- ", "* ", "• "] where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func numberedText(_ line: String) -> (ordinal: Int, text: String)? {
        guard let markerIndex = line.firstIndex(where: { $0 == "." || $0 == ")" }) else { return nil }
        let prefix = line[..<markerIndex]
        guard !prefix.isEmpty, prefix.allSatisfy(\.isNumber), let ordinal = Int(prefix) else { return nil }
        let remainder = line[line.index(after: markerIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? nil : (ordinal, remainder)
    }

    private static func looksLikePlainHeading(_ line: String) -> Bool {
        guard line.count <= 48,
              !line.hasSuffix("."),
              !line.hasSuffix(","),
              !line.contains(" — "),
              !line.contains(": ") else {
            return false
        }
        let words = line.split(separator: " ")
        return (1...5).contains(words.count)
    }
}

private extension View {
    @ViewBuilder
    func koraScrollDismissesKeyboard() -> some View {
        #if os(iOS)
        self.scrollDismissesKeyboard(.interactively)
        #else
        self
        #endif
    }

    func copyMessageContextMenu(_ content: String, onCopy: @escaping (String) -> Void) -> some View {
        contextMenu {
            Button {
                onCopy(content)
            } label: {
                Label("Copy Message", systemImage: "doc.on.doc")
            }
        }
    }

    @ViewBuilder
    func ktHideTabBar() -> some View {
        #if os(iOS)
        self.toolbar(.hidden, for: .tabBar)
        #else
        self
        #endif
    }
}
