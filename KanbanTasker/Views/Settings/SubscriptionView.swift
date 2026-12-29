import SwiftUI
import StoreKit
#if os(iOS)
import UIKit
#endif

private enum BillingManagementLinks {
    static let googlePlaySubscriptions = URL(string: "https://play.google.com/store/account/subscriptions")!
}

enum SubscriptionPresentationContext: Equatable, Sendable {
    case standalone
    case modal
}

enum SubscriptionInitialLoadStrategy: Equatable, Sendable {
    case productsOnly
    case refreshBillingAndWorkspaceAccess
    case forceBillingAndWorkspaceAccess
}

struct SubscriptionInitialLoadPolicy {
    static func resolve(
        presentationContext: SubscriptionPresentationContext,
        overviewState: BillingOverviewState,
        startupWorkspaceAccess: BillingFeatureAccess? = nil
    ) -> SubscriptionInitialLoadStrategy {
        if startupWorkspaceAccess == .requiresPersonal {
            return .forceBillingAndWorkspaceAccess
        }
        if presentationContext == .modal, overviewState == .current {
            return .productsOnly
        }
        return .refreshBillingAndWorkspaceAccess
    }
}

/// Request current storefront prices once per visit and account, not once per
/// background workspace check. A new visit can retry even a previously empty catalog.
struct PlansCatalogVisit {
    private var requestedSession: UInt?

    mutating func beginIfReady(_ session: UInt?) -> Bool {
        guard let session, requestedSession != session else { return false }
        requestedSession = session
        return true
    }
}

enum SubscriptionStoreKitSectionPresentation: Equatable, Sendable {
    case complimentaryAccess
    case externallyManaged
    case unrecognizedActivePlan
    case products
}

struct SubscriptionStoreKitPresentationPolicy {
    static func resolveSubscriptionSection(
        isComplimentaryAccess: Bool,
        isManagedOutsideApple: Bool,
        hasActiveSubscription: Bool,
        planResolution: BillingPlanResolution
    ) -> SubscriptionStoreKitSectionPresentation {
        if isComplimentaryAccess {
            return .complimentaryAccess
        }
        if isManagedOutsideApple {
            return .externallyManaged
        }
        if hasActiveSubscription, planResolution == .unknown {
            return .unrecognizedActivePlan
        }
        return .products
    }

    static func showsPurchaseRecoverySection(isComplimentaryAccess: Bool) -> Bool {
        !isComplimentaryAccess
    }
}

struct SubscriptionModalView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SubscriptionView(presentationContext: .modal)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .ktAdaptiveSheetSizing(
            minimumWidth: 600,
            idealWidth: 720,
            maximumWidth: 820,
            minimumHeight: 560,
            idealHeight: 740,
            maximumHeight: 820
        )
    }
}

/// A background regional read must not unmount the cards or swallow a tap.
/// The purchase service checks availability independently before opening StoreKit.
struct CreditPackOfferContent<Content: View>: View {
    let catalog: PresentedCreditPacks
    let presentation: AICreditSectionPresentation
    @ViewBuilder let content: () -> Content
    @State private var displayed: PresentedCreditPacks?

    var body: some View {
        if catalog.shouldShow(for: presentation, previous: displayed) {
            content()
                .onChange(of: catalog, initial: true) { _, current in displayed = current }
                .onDisappear { displayed = nil }
        }
    }
}

struct SubscriptionView: View {
    @Environment(BillingStore.self) private var billing
    @Environment(WorkspaceStore.self) private var store
    @Environment(WorkspaceAccessRefreshCoordinator.self) private var workspaceAccessRefreshCoordinator
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.ktPlatformContext) private var platform
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @State private var isManagingSubscriptions = false
    @State private var catalogVisit = PlansCatalogVisit()
    @State private var region = AiRegionalAvailabilityState()
    @State private var creditPurchaseToastMessage: String?
    @State private var creditPurchaseToastDismissTask: Task<Void, Never>?
    var presentationContext: SubscriptionPresentationContext = .standalone

    private var isCompact: Bool {
        horizontalSizeClass == .compact
    }

    private var contentMaximumWidth: CGFloat {
        if presentationContext == .modal {
            return 760
        }
        if platform.isDesktop {
            return 1_040
        }
        if platform.deviceClass == .tablet, platform.layoutWidth == .regular {
            return 1_100
        }
        return 720
    }

    private var workspaceAccessPresentation: HostedWorkspaceAccessPresentation {
        workspacePresentation(access: billing.workspaceAccess)
    }

    private func workspacePresentation(access: BillingFeatureAccess) -> HostedWorkspaceAccessPresentation {
        store.hostedWorkspaceAccessResolution(
            billingIsEnabled: billing.isEnabled,
            billingAccess: access,
            billingIssue: billing.billingAvailabilityIssue,
            accountVerificationErrorMessage: billing.accountVerificationErrorMessage,
            billingRevision: billing.workspaceAccessRefreshRevision
        ).presentation
    }

    // Plans is account-level. A repeat workspace check may temporarily block
    // actions, but shouldn't unmount a verified plan, credits, or product cards.
    private var plansWorkspacePresentation: HostedWorkspaceAccessPresentation {
        let display = workspacePresentation(access: billing.plansDisplayAccess(for: "workspace_access"))
        guard display.isChecking, billing.plansOverviewState == .current,
              store.isAuthenticated, store.hasCompletedInitialAccessCheck,
              store.workspaceBootstrapState == .ready, case .available = store.workspaceAccessState,
              store.hostedWorkspaceValidationRevision == billing.workspaceAccessRefreshRevision,
              billing.plansDisplayAccess(for: "workspace_access") == .allowed else { return display }
        return .available
    }

    @ViewBuilder
    var body: some View {
        if billing.commerceVisible {
            if AppConfiguration.independent {
                Form {
                    IndependentPlanDetails(billing: billing, showFeatures: true)
                }
            } else {
                hostedCatalog
            }
        }
    }

    @ViewBuilder
    private var hostedCatalog: some View {
        let catalogSession = billing.productCatalogLoadKey(for: workspaceAccessPresentation)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ScreenHeader(
                    title: pageTitle,
                    subtitle: pageSubtitle,
                    subtitleStyle: AnyShapeStyle(BillingSecondaryTextStyle())
                ) {
                    Button {
                        Task { await refreshBillingAndWorkspaceAccess() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.headline)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .frame(width: 44, height: 44)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(billing.isPerformingStoreKitOperation)
                    .accessibilityLabel("Refresh subscription")
                }

                VStack(alignment: .leading, spacing: 16) {
                    switch billing.plansOverviewState {
                    case .accountDeletionPending:
                        Text("Account deletion is being checked. Wait for confirmed completion.")
                    case .disabled:
                        disabledNotice
                    case .unresolved, .refreshing:
                        BillingAccessCheckingView(message: "Checking plans and billing with Kanban.")
                    case .unavailable(let issue):
                        VStack(alignment: .leading, spacing: 12) {
                            BillingUnavailableNotice(message: issue.message) {
                                await refreshBillingAndWorkspaceAccess()
                            }
                            if billing.configuration.mode == .appleBackend,
                               KTStoreKitUI.canManageSubscriptions {
                                manageAppleSubscriptionButton(title: "Manage Apple Subscriptions")
                            }
                        }
                    case .current:
                        currentBillingContent
                            .disabled(billing.overviewState == .refreshing || workspaceAccessPresentation.isChecking)
                    }
                }
                .frame(maxWidth: isCompact ? .infinity : contentMaximumWidth)
                .padding(.horizontal, KTDesign.screenPadding)
            }
            .frame(maxWidth: isCompact ? .infinity : contentMaximumWidth + (KTDesign.screenPadding * 2))
            .frame(maxWidth: .infinity, alignment: .top)
            .padding(.bottom, isCompact ? 36 : 52)
        }
        .background(Color.ktGroupedBackground.ignoresSafeArea())
        .tint(BillingControlColors.tint(for: colorScheme))
        .navigationTitle(pageTitle)
        .ktInlineNavigationTitle()
        .ktHideTabBarOnPhone()
        .ktManageSubscriptionsSheet(isPresented: $isManagingSubscriptions)
        .modifier(KoraRegionObservation(region: region))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The offer card can disappear before the post-link plan refresh finishes.
            if billing.isLinkingSubscription {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Linking subscription…")
                        .font(.subheadline.weight(.semibold))
                }
                .padding()
                .frame(maxWidth: .infinity)
                .background(.regularMaterial)
                .accessibilityIdentifier("subscriptionLinkProgress")
            }
        }
        .overlay(alignment: .bottom) {
            if let creditPurchaseToastMessage {
                Label(creditPurchaseToastMessage, systemImage: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay {
                        Capsule()
                            .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
                    }
                    .padding(.bottom, 28)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task {
            await prepareInitialPresentation()
        }
        .task(id: catalogSession) {
            guard !Task.isCancelled, catalogSession == billing.productCatalogLoadKey(for: workspaceAccessPresentation),
                  catalogVisit.beginIfReady(catalogSession) else { return }
            await billing.loadProducts()
        }
        .onDisappear { catalogVisit = PlansCatalogVisit() }
        .task(id: billing.supportGrantAccount) {
            if billing.supportGrantAccount != nil { await billing.refreshSupportGrantAppleStatus() }
        }
        .task(id: billing.overview?.aiCredits?.nextIncludedCreditExpiryAt) {
            guard let expiry = billing.overview?.aiCredits?.nextIncludedCreditExpiryAt else { return }
            let session = store.accountSessionGeneration
            let delay = expiry.timeIntervalSinceNow
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, session == store.accountSessionGeneration,
                  expiry == billing.overview?.aiCredits?.nextIncludedCreditExpiryAt else { return }
            await billing.refreshAtIncludedCreditExpiry(expiry)
        }
        .onChange(of: isManagingSubscriptions) { _, isPresented in
            guard !isPresented, billing.isEnabled else { return }
            Task {
                try? await Task.sleep(for: .seconds(1))
                await refreshBillingAndWorkspaceAccess()
                if billing.supportGrantAccount != nil { await billing.refreshSupportGrantAppleStatus() }
            }
        }
        .onChange(of: billing.creditPurchaseSuccessEvent?.id) {
            guard let event = billing.creditPurchaseSuccessEvent else { return }
            showCreditPurchaseToast(event.message)
        }
    }

    @ViewBuilder
    private var currentBillingContent: some View {
        switch plansWorkspacePresentation {
        case .checking:
            BillingAccessCheckingView(
                message: "Checking workspace access with Kanban."
            )
        case .billingUnavailable(let message):
            temporaryBillingAccessNotice(
                title: "Billing temporarily unavailable",
                message: message
            )
        case .workspaceUnavailable(let message):
            temporaryBillingAccessNotice(
                title: "Workspace temporarily unavailable",
                message: message
            )
        case .workspaceLimitReached:
            WorkspaceLimitNotice()
        case .available, .subscriptionRequired:
            BillingStatusCard()
            AttachmentStorageUsageView()
            planComparisonSection
            appStoreSubscriptionSection
            creditSection
            if SubscriptionStoreKitPresentationPolicy.showsPurchaseRecoverySection(
                isComplimentaryAccess: billing.isComplimentaryAccess
            ) {
                restoreSection
            }
            #if DEBUG
            diagnosticsSection
            #endif
            #if KT_INTERNAL_PURCHASE_CAPTURE && os(iOS)
            if InternalPurchaseCapture.permits(host: store.configuration.apiBaseURL.host, account: store.authService.currentUser?.id) {
                InternalPurchaseCaptureView()
            }
            #endif
        }
    }

    private func temporaryBillingAccessNotice(
        title: String,
        message: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            BillingUnavailableNotice(
                title: title,
                message: message
            ) {
                await refreshBillingAndWorkspaceAccess()
            }
            if billing.configuration.mode == .appleBackend,
               KTStoreKitUI.canManageSubscriptions {
                manageAppleSubscriptionButton(title: "Manage Apple Subscriptions")
            }
        }
    }

    private func refreshBillingAndWorkspaceAccess(force: Bool = true) async {
        let refreshCatalog = force && billing.productCatalogState != .idle
        workspaceAccessRefreshCoordinator.align(
            toAccountSessionGeneration: store.accountSessionGeneration
        )
        _ = await workspaceAccessRefreshCoordinator.refresh(
            trigger: force ? .explicit : .foreground,
            isSuppressed: !force && billing.isPerformingStoreKitOperation
        ) {
            let didRevalidate = await store.retryHostedWorkspaceAccess(
                billingIsEnabled: billing.isEnabled,
                force: force
            ) {
                await billing.refreshAccountBilling(forceRefresh: force)
                guard billing.overviewState == .current,
                      billing.workspaceAccess == .allowed
                else {
                    return .notAllowed
                }
                return .allowed(revision: billing.workspaceAccessRefreshRevision)
            }
            return didRevalidate
                || (billing.overviewState == .current
                    && billing.workspaceAccess == .requiresPersonal)
                || workspaceAccessPresentation.showsSubscriptionActions
        }
        if refreshCatalog, billing.productCatalogLoadKey(for: workspaceAccessPresentation) != nil {
            await billing.loadProducts()
        }
    }

    private func prepareInitialPresentation() async {
        switch SubscriptionInitialLoadPolicy.resolve(
            presentationContext: presentationContext,
            overviewState: billing.overviewState,
            startupWorkspaceAccess: billing.startupWorkspaceAccess
        ) {
        case .productsOnly:
            // A modal can only be launched from an already-presented feature
            // or access gate. Keep that authoritative Billing snapshot stable
            // so the presenter is not replaced by a transient workspace check.
            break // The readiness task owns the initial catalog lookup.
        case .refreshBillingAndWorkspaceAccess:
            await refreshBillingAndWorkspaceAccess(force: false)
        case .forceBillingAndWorkspaceAccess:
            // A fresh workspace denial is not a fresh plan or product catalog.
            // An explicit visit must bypass foreground-refresh coalescing.
            await refreshBillingAndWorkspaceAccess(force: true)
        }
    }

    private func showCreditPurchaseToast(_ message: String) {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        creditPurchaseToastDismissTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            creditPurchaseToastMessage = message
        }
        creditPurchaseToastDismissTask = Task {
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeIn(duration: 0.18)) {
                    creditPurchaseToastMessage = nil
                }
            }
        }
    }

    @ViewBuilder
    private var planComparisonSection: some View {
        SectionPanel(
            title: "Plan comparison",
            subtitle: planComparisonSubtitle,
            subtitleStyle: AnyShapeStyle(BillingSecondaryTextStyle())
        ) {
            BillingPlanComparisonView()
        }
    }

    @ViewBuilder
    private var appStoreSubscriptionSection: some View {
        SectionPanel(
            title: billing.isComplimentaryAccess ? "Complimentary access" : "App Store subscription",
            subtitle: appStoreSubscriptionSubtitle,
            subtitleStyle: AnyShapeStyle(BillingSecondaryTextStyle())
        ) {
            switch SubscriptionStoreKitPresentationPolicy.resolveSubscriptionSection(
                isComplimentaryAccess: billing.isComplimentaryAccess,
                isManagedOutsideApple: billing.isActiveSubscriptionManagedOutsideApple,
                hasActiveSubscription: billing.subscriptionState.isActive,
                planResolution: billing.plansDisplayPlan
            ) {
            case .complimentaryAccess:
                ComplimentaryAccessNotice(detail: billing.statusDetail(forPlans: true))
            case .externallyManaged:
                WebManagedSubscriptionNotice()
            case .unrecognizedActivePlan:
                VStack(alignment: .leading, spacing: 12) {
                    Text("Your subscription is active, but this app version does not recognize its plan details. No new subscription can be started here.")
                        .font(.footnote)
                        .foregroundStyle(BillingSecondaryTextStyle())
                        .fixedSize(horizontal: false, vertical: true)
                    if billing.isActiveSubscriptionManagedByApple,
                       billing.configuration.mode == .appleBackend,
                       KTStoreKitUI.canManageSubscriptions {
                        manageAppleSubscriptionButton(title: "Manage Apple Subscription")
                    }
                }
            case .products:
                if billing.supportGrantAccount != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(billing.statusDetail(forPlans: true)).font(.footnote)
                        if !billing.hasPersonalAccessWithExpiredAppleSubscription {
                            Button("Check Apple subscription status") {
                                Task { await billing.refreshSupportGrantAppleStatus() }
                            }
                        }
                        if KTStoreKitUI.canManageSubscriptions {
                            manageAppleSubscriptionButton(title: "Manage Apple Subscriptions")
                        }
                    }
                }
                if billing.subscriptionProducts.isEmpty {
                    catalogPlaceholder(loading: "Loading subscription options…", unavailable: "Subscription options are temporarily unavailable.")
                    #if DEBUG
                    if let productLoadDebugMessage = billing.productLoadDebugMessage {
                        Text(productLoadDebugMessage)
                            .font(.caption.monospaced())
                            .foregroundStyle(BillingSecondaryTextStyle())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    #endif
                } else {
                    VStack(spacing: 12) {
                        ForEach(billing.subscriptionProducts) { product in
                            BillingProductCard(product: product)
                        }
                        if billing.showsEarlierPurchaseGuidance {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("New subscription unconfirmed. Review your Apple subscriptions before retrying. See Purchases below for help.")
                                    .font(.subheadline)
                                    .fixedSize(horizontal: false, vertical: true)
                                if KTStoreKitUI.canManageSubscriptions {
                                    manageAppleSubscriptionButton(title: "Manage Apple Subscriptions")
                                        .frame(minHeight: 44)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Subscriptions renew automatically unless canceled in your Apple Account.")
                                .font(.footnote)
                                .foregroundStyle(BillingSecondaryTextStyle())
                            AppLegalLinks()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var creditSection: some View {
        SectionPanel(title: "AI credits", subtitle: creditSectionSubtitle, subtitleStyle: AnyShapeStyle(BillingSecondaryTextStyle())) {
            let presentation = aiCreditSectionPresentation
            RegionalCreditSummary(style: .full, presentation: presentation, displayAccess: billing.plansDisplayAccess(for: "ai_assistant"))
            switch presentation {
            case .checkingRegion, .regionUnavailable, .allowedWithoutProducts, .allowedWithProducts:
                EmptyView()
            case .checking:
                BillingAccessCheckingView(message: "Checking AI credit access with Kanban.")
            case .unavailable:
                BillingUnavailableNotice(
                    message: billing.billingAvailabilityIssue?.message
                        ?? "Kanban could not verify AI credit access right now. Your account has not been changed."
                ) {
                    await refreshBillingAndWorkspaceAccess()
                }
            case .requiresPersonal:
                // This is also shown while availability is unchecked. Describe
                // the plan requirement without promising regional access.
                Label("AI credits require the Personal plan", systemImage: "crown")
                    .font(.subheadline)
                    .foregroundStyle(BillingSecondaryTextStyle())
            }
            let catalog = PresentedCreditPacks(
                accountGeneration: store.accountSessionGeneration,
                productIDs: billing.plansCreditProducts.map(\.id)
            )
            CreditPackOfferContent(catalog: catalog, presentation: presentation) {
                creditPackOffers
            }
            if let issue = billing.creditPurchaseIssue {
                CreditPurchaseIssueNotice(issue: issue)
            }
        }
    }

    private var creditPackOffers: some View {
        VStack(alignment: .leading, spacing: 14) {
            if billing.plansCreditProducts.isEmpty {
                catalogPlaceholder(loading: "Loading credit packs…", unavailable: "Credit packs are temporarily unavailable.")
            } else {
                VStack(spacing: 10) {
                    ForEach(billing.plansCreditProducts) { product in
                        CreditPackCard(product: product, onRegionDenial: region.recordDenial)
                    }
                }
            }

            #if DEBUG
            let missingCreditProducts = billing.missingProductIds.filter {
                billing.configuration.creditProductIds.contains($0)
            }
            if !missingCreditProducts.isEmpty {
                Text("Missing from StoreKit: \(missingCreditProducts.joined(separator: ", "))")
                    .font(.caption.monospaced())
                    .foregroundStyle(BillingSecondaryTextStyle())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .background(
                        Color.ktSecondaryGroupedBackground,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
            }
            #endif
        }
    }

    private var aiCreditSectionPresentation: AICreditSectionPresentation {
        AICreditSectionPresentation.resolve(
            access: billing.plansDisplayAccess(for: "ai_assistant"),
            hasProducts: !billing.plansCreditProducts.isEmpty,
            region: region.decision
        )
    }

    private var restoreSection: some View {
        SectionPanel(title: "Purchases", subtitle: restoreSubtitle, subtitleStyle: AnyShapeStyle(BillingSecondaryTextStyle())) {
            if billing.isCheckingEarlierPurchases {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Checking earlier App Store transactions…")
                        .font(.footnote)
                }
            }
            if let issue = billing.subscriptionPurchaseNotice {
                ActivationIssueCard(issue: issue)
            }
            if billing.isActiveSubscriptionManagedOutsideApple {
                WebManagedSubscriptionNotice(compact: true)

                if billing.isActiveSubscriptionManagedOnWeb {
                    Button {
                        openBillingPortal()
                    } label: {
                        HStack(spacing: 10) {
                            if billing.isOpeningBillingPortal {
                                ProgressView()
                            } else {
                                Image(systemName: "safari")
                            }
                            Text(billing.isOpeningBillingPortal ? "Opening Billing Portal" : "Open Billing Portal")
                            Spacer()
                            Image(systemName: "arrow.up.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .font(.headline)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .disabled(billing.isOpeningBillingPortal)
                }

                if let statusMessage = billing.statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(BillingSecondaryTextStyle())
                }
            } else if billing.subscriptionState.isActive && billing.isActiveSubscriptionManagedByApple {
                if billing.configuration.mode == .appleBackend && KTStoreKitUI.canManageSubscriptions {
                    manageAppleSubscriptionButton(title: "Manage Apple Subscription")
                }

                if billing.subscriptionPurchaseNotice == nil {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 10) {
                            restorePurchasesButton(style: .recovery)
                            RestorePurchasesHelpText()
                        }
                        .padding(.top, 8)
                    } label: {
                        Label("Having trouble?", systemImage: "questionmark.circle")
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(.secondary)
                }

                if let statusMessage = billing.statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(BillingSecondaryTextStyle())
                }
            } else {
                if billing.subscriptionPurchaseNotice == nil { restorePurchasesButton(style: .primary) }
                RestorePurchasesHelpText()

                if let statusMessage = billing.statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(BillingSecondaryTextStyle())
                }
            }
        }
    }

    private enum RestoreButtonStyle {
        case primary
        case recovery
    }

    private func restorePurchasesButton(style: RestoreButtonStyle) -> some View {
        Button {
            Task { await billing.restorePurchases() }
        } label: {
            HStack(spacing: 10) {
                if billing.isRestoring {
                    ProgressView()
                } else {
                    Image(systemName: "arrow.clockwise.circle")
                }
                Text(restoreButtonTitle(style: style))
                Spacer()
            }
            .font(style == .primary ? .headline : .subheadline.weight(.semibold))
            .padding(.vertical, style == .primary ? 6 : 2)
        }
        .buttonStyle(.plain)
        .disabled(billing.isPerformingStoreKitOperation)
    }

    private func restoreButtonTitle(style: RestoreButtonStyle) -> String {
        if billing.isRestoring {
            return "Restoring"
        }
        switch style {
        case .primary:
            return "Restore Purchases"
        case .recovery:
            return "Restore App Store purchases"
        }
    }

    private func manageAppleSubscriptionButton(title: String) -> some View {
        Button {
            isManagingSubscriptions = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "creditcard")
                Text(title)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .font(.headline)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }

    private func openBillingPortal() {
        Task {
            guard let returnURL = URL(string: "kanbantasker://billing/portal/return") else { return }
            if let portalURL = await billing.createBillingPortalURL(returnURL: returnURL) {
                await MainActor.run {
                    openURL(portalURL)
                }
            } else if billing.requiresSignIn {
                await store.signOut()
            }
        }
    }

    #if DEBUG
    private var diagnosticsSection: some View {
        SectionPanel(title: "Debug diagnostics", subtitle: "Visible only in Debug builds.", subtitleStyle: AnyShapeStyle(BillingSecondaryTextStyle())) {
            DisclosureGroup {
                let diagnostics = billing.diagnostics
                VStack(alignment: .leading, spacing: 8) {
                    diagnosticRow("Enabled", diagnostics.isEnabled ? "YES" : "NO")
                    diagnosticRow("Mode", diagnostics.mode)
                    diagnosticRow("Bundle", diagnostics.bundleIdentifier)
                    diagnosticRow("API", diagnostics.apiBaseURL)
                    diagnosticRow("Requested", diagnostics.requestedProductIds.joined(separator: "\n"))
                    diagnosticRow("Returned", diagnostics.returnedProductIds.isEmpty ? "[]" : diagnostics.returnedProductIds.joined(separator: "\n"))
                    if !diagnostics.missingProductIds.isEmpty {
                        diagnosticRow("Missing", diagnostics.missingProductIds.joined(separator: "\n"))
                    }
                    diagnosticRow("Count", "\(diagnostics.returnedProductCount)")
                    diagnosticRow("Last event", diagnostics.lastEvent)
                    if let lastError = diagnostics.lastError {
                        diagnosticRow("Last error", lastError)
                    }
                }
                .padding(.top, 8)
            } label: {
                HStack {
                    Label("Billing environment", systemImage: "ladybug")
                    Spacer()
                    Text("\(billing.diagnostics.returnedProductCount) products")
                        .foregroundStyle(BillingSecondaryTextStyle())
                }
                .font(.subheadline.weight(.semibold))
            }
        }
    }

    private func diagnosticRow(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(BillingSecondaryTextStyle())
            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    #endif

    private var disabledNotice: some View {
        SectionPanel(title: "Billing disabled", subtitle: "Release builds hide purchase UI until backend verification is ready.") {
            Text("Debug builds can enable StoreKit local testing from configuration. This build is currently running without billing.")
                .font(.subheadline)
                .foregroundStyle(BillingSecondaryTextStyle())
        }
    }

    @ViewBuilder
    private func catalogPlaceholder(loading: LocalizedStringKey, unavailable: LocalizedStringKey) -> some View {
        if billing.productCatalogState.isAwaitingResult {
            HStack(spacing: 10) {
                ProgressView().accessibilityHidden(true)
                Text(loading)
            }
            .foregroundStyle(BillingSecondaryTextStyle())
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(unavailable).foregroundStyle(BillingSecondaryTextStyle())
                Button("Try again") { Task { await billing.loadProducts() } }
                    .frame(minHeight: 44)
            }
        }
    }

    private var restoreSubtitle: String {
        switch billing.configuration.mode {
        case .storekitLocal:
            "Restore checks local StoreKit purchases and refreshes the test entitlement."
        case .appleBackend:
            "Restore checks App Store purchases, verifies them through Kanban, and refreshes Personal."
        case .disabled:
            "Purchases are hidden in this build."
        }
    }

    private var creditSectionSubtitle: String {
        aiCreditSectionPresentation.subtitle
    }

    private var pageTitle: String {
        switch billing.plansOverviewState {
        case .accountDeletionPending:
            return "Account deletion"
        case .unavailable:
            return "Billing"
        case .unresolved, .refreshing:
            return "Billing"
        case .disabled:
            return "Billing"
        case .current:
            break
        }
        if plansWorkspacePresentation.isChecking
            || plansWorkspacePresentation.isTemporarilyUnavailable || plansWorkspacePresentation == .workspaceLimitReached {
            return "Billing"
        }

        if billing.hasPersonalAccessWithExpiredAppleSubscription { return "Personal" }
        if isSubscriptionExpired {
            return "Renew Personal"
        }
        switch billing.plansDisplayPlan {
        case .personal:
            return "Personal"
        case .freeCloud:
            return "Plans"
        case .unknown:
            return "Billing"
        }
    }

    private var pageSubtitle: String {
        switch billing.plansOverviewState {
        case .accountDeletionPending:
            return "Wait for confirmed completion before using this account."
        case .unavailable:
            return "Account billing is temporarily unavailable."
        case .unresolved, .refreshing:
            return "Checking account billing with Kanban."
        case .disabled:
            return "Billing is unavailable in this build."
        case .current:
            break
        }
        if plansWorkspacePresentation.isChecking {
            return "Checking workspace access with Kanban."
        }
        if workspaceAccessPresentation.isBillingUnavailable {
            return "Account billing is temporarily unavailable."
        }
        if case .workspaceUnavailable = workspaceAccessPresentation {
            return "Workspace access is temporarily unavailable."
        }
        if workspaceAccessPresentation == .workspaceLimitReached {
            return BillingFeatureGate(featureKey: "max_workspaces").title
        }

        if billing.hasPersonalAccessWithExpiredAppleSubscription { return billing.statusDetail(forPlans: true) }
        if isSubscriptionExpired {
            return "Renew the Personal plan to restore paid features."
        }
        switch billing.plansDisplayPlan {
        case .personal:
            if billing.isComplimentaryAccess {
                return "Your Personal plan has complimentary review access. No provider subscription is attached."
            }
            return "Your Personal plan is active. Manage billing and account benefits here."
        case .freeCloud:
            return "Free Cloud is active. Upgrade to the Personal plan when you need more."
        case .unknown:
            return "Your current plan details are not available in this app version."
        }
    }

    private var planComparisonSubtitle: String {
        if billing.plansDisplayPlan == .personal {
            return "Compare what is included with Free Cloud and your Personal plan."
        }
        return "Free Cloud is included. Personal unlocks more capacity and paid features."
    }

    private var appStoreSubscriptionSubtitle: String {
        if billing.hasPersonalAccessWithExpiredAppleSubscription {
            return "Your Apple subscription has expired. You can subscribe again while your Personal access is available."
        }
        if billing.supportGrantAccount != nil {
            return "Your Personal time is separate from an App Store subscription. Check Apple’s status before subscribing."
        }
        if billing.isComplimentaryAccess {
            return "Personal is active through complimentary review access. No App Store subscription is attached."
        }
        if billing.isActiveSubscriptionManagedOutsideApple {
            if billing.isActiveSubscriptionManagedByGooglePlay {
                return billing.plansDisplayPlan == .personal
                    ? "Your current Personal plan is managed by Google Play."
                    : "Your current subscription is managed by Google Play."
            }
            return billing.plansDisplayPlan == .personal
                ? "Your current Personal plan is managed outside the App Store."
                : "Your current subscription is managed outside the App Store."
        }
        if billing.plansDisplayPlan == .personal {
            return "Your App Store Personal subscription is active."
        }
        if billing.plansDisplayPlan == .unknown, billing.subscriptionState.isActive {
            return "Your subscription is active."
        }
        if billing.subscriptionProducts.isEmpty {
            return "View Personal subscription options from the App Store."
        }
        return "Upgrade to the Personal plan through the App Store."
    }

    private var isSubscriptionExpired: Bool {
        if case .expired = billing.subscriptionState {
            return true
        }
        return false
    }
}

private struct BillingStatusCard: View {
    @Environment(BillingStore.self) private var billing

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: billing.subscriptionState.isActive ? "checkmark.seal.fill" : "cloud")
                .font(.title2.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityHidden(true)
                .foregroundStyle(billing.subscriptionState.isActive ? .green : .secondary)
                .frame(width: 42, height: 42)
                .background(Color.ktSecondaryGroupedBackground, in: Circle())

            VStack(alignment: .leading, spacing: 5) {
                Text(billing.statusTitle(forPlans: true))
                    .font(.headline)
                Text(billing.statusDetail(forPlans: true))
                    .font(.subheadline)
                    .foregroundStyle(BillingSecondaryTextStyle())
                    .fixedSize(horizontal: false, vertical: true)
                #if DEBUG
                if billing.configuration.mode == .appleBackend {
                    if let provider = billing.activeSubscriptionProviderDisplayName {
                        Text("Managed by \(provider).")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(BillingSecondaryTextStyle())
                    }
                }
                #endif
            }

            Spacer(minLength: 8)
        }
        .padding(16)
        // This is reading content, not a floating control. An opaque surface
        // keeps the account description's contrast stable behind system chrome.
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(.separator.opacity(0.22), lineWidth: 1)
        }
    }
}

private struct WebManagedSubscriptionNotice: View {
    @Environment(BillingStore.self) private var billing
    var compact = false

    private var title: String {
        if billing.isActiveSubscriptionManagedByGooglePlay {
            return "Managed by Google Play"
        }
        return billing.isActiveSubscriptionManagedOnWeb ? "Managed on web" : "Managed outside the App Store"
    }

    private var detail: String {
        if billing.isActiveSubscriptionManagedByGooglePlay {
            return compact
                ? "Manage or cancel this subscription in Google Play."
                : "This Personal subscription was started through Google Play. Manage or cancel it there before choosing another subscription."
        }
        return compact
            ? "Use the billing portal or original billing channel to manage this subscription."
            : "This Personal subscription was started outside the App Store. Use the billing portal or original billing channel to change, cancel, or update billing for this plan."
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: billing.isActiveSubscriptionManagedByGooglePlay ? "play.rectangle.fill" : "globe")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.blue)
                .frame(width: 34, height: 34)
                .background(.blue.opacity(0.14), in: Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(BillingSecondaryTextStyle())
                    .fixedSize(horizontal: false, vertical: true)
                if billing.isActiveSubscriptionManagedByGooglePlay {
                    Link(destination: BillingManagementLinks.googlePlaySubscriptions) {
                        Label("Manage in Google Play", systemImage: "arrow.up.forward")
                            .font(.footnote.weight(.semibold))
                    }
                    .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.separator.opacity(0.20), lineWidth: 1)
        }
    }
}

private struct ComplimentaryAccessNotice: View {
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "gift.fill")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.blue)
                .frame(width: 34, height: 34)
                .background(.blue.opacity(0.14), in: Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text("Personal review access is active")
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(BillingSecondaryTextStyle())
                    .fixedSize(horizontal: false, vertical: true)
                Text("No App Store subscription is attached, so subscription purchase, management, and restore controls are not needed for this account.")
                    .font(.footnote)
                    .foregroundStyle(BillingSecondaryTextStyle())
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.separator.opacity(0.20), lineWidth: 1)
        }
    }
}

private struct RestorePurchasesHelpText: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Restore uses the Apple account signed into the App Store on this device.")
        }
        .font(.caption)
        .foregroundStyle(BillingSecondaryTextStyle())
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CreditPurchaseIssueNotice: View {
    let issue: BillingActivationIssue

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
                .frame(width: 30, height: 30)
                .background(.orange.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text("Credits weren’t added")
                    .font(.subheadline.weight(.semibold))
                Text(issue.message)
                    .font(.footnote)
                    .foregroundStyle(BillingSecondaryTextStyle())
                    .fixedSize(horizontal: false, vertical: true)
                #if DEBUG
                if let traceId = issue.traceId {
                    Text("Trace ID: \(traceId)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
                #endif
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.orange.opacity(0.24), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ActivationIssueCard: View {
    @Environment(BillingStore.self) private var billing
    @Environment(WorkspaceStore.self) private var store
    @State private var confirmation: AppleRecoveryOffer?
    let issue: BillingActivationIssue
    private var canCheckApplePurchases: Bool {
        billing.canRestoreAppStorePurchases && !billing.isActiveSubscriptionManagedOutsideApple
    }

    private var actionableOffer: AppleRecoveryOffer? {
        guard canCheckApplePurchases, issue.needsOwnershipRecovery,
              let offer = issue.recoveryOffer, let user = store.authService.currentUser,
              String(user.id) == offer.account, offer.isMissedPurchase || offer.period.end > Date() else { return nil }
        return offer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                    .frame(width: 30, height: 30)
                    .background(.orange.opacity(0.12), in: Circle())

                VStack(alignment: .leading, spacing: 4) {
                    Text(actionableOffer?.isMissedPurchase == true ? "Earlier purchase available" : (actionableOffer == nil ? "Purchase needs attention" : "Link your subscription to this account"))
                        .font(.subheadline.weight(.semibold))
                    Text(issue.purchaseMessage(for: billing.plansDisplayPlan))
                        .font(.footnote)
                        .foregroundStyle(BillingSecondaryTextStyle())
                        .fixedSize(horizontal: false, vertical: true)
                    #if DEBUG
                    if let traceId = issue.traceId {
                        Text("Trace ID: \(traceId)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                    #endif
                }
            }

            if let offer = actionableOffer, let user = store.authService.currentUser {
                Button {
                    confirmation = offer
                } label: {
                    if offer.isMissedPurchase && billing.confirmingRecoveryOffer?.id == offer.id {
                        HStack {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text("Applying earlier purchase…")
                        }
                    } else {
                        Text(offer.isMissedPurchase ? "Apply earlier purchase" : "Review account")
                    }
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(billing.isPerformingStoreKitOperation || (offer.isMissedPurchase && billing.isCheckingEarlierPurchases))
                    .confirmationDialog(offer.isMissedPurchase ? "Apply the earlier purchase to this account?" : "Link your Personal subscription to this account?",
                        isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
                        titleVisibility: .visible, presenting: confirmation) { ticket in
                        Button(ticket.isMissedPurchase ? "Apply earlier purchase" : (ticket.resume ? "Continue linking" : "Link subscription")) {
                            Task { await billing.confirmSubscriptionRecovery(ticket) }
                        }
                        Button("Cancel", role: .cancel) { }
                    } message: { ticket in
                        let destination = user.signInEmail.isEmpty ? user.displayName : user.signInEmail
                        if ticket.isMissedPurchase {
                            Text("Kanban will apply any missed Personal time and credits to \(destination). The replacement time won’t renew. This won’t charge you or restart your Apple subscription.")
                        } else {
                            Text("Remaining Personal access will belong to \(destination). This won’t start another purchase or restore deleted workspace data or old credit balances.")
                        }
                    }
            } else {
                purchaseStatusActions
            }

            if issue.needsOwnershipRecovery, let url = ManagedServiceLinks.current?.purchase {
                Link(destination: url) {
                    Label("Contact support", systemImage: "envelope")
                        .frame(minHeight: 44)
                }
                .font(.subheadline)
            }
        }
        .padding(14)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.orange.opacity(0.24), lineWidth: 1)
        }
        .task(id: issue.recoveryOffer?.id) {
            guard let offer = issue.recoveryOffer, !offer.isMissedPurchase else { return }
            let remaining = offer.period.end.timeIntervalSinceNow
            if remaining > 0 {
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            billing.expireRecoveryOfferIfNeeded(offer)
        }
    }

    private var purchaseStatusActions: some View {
        HStack(spacing: 10) {
            Button {
                #if KT_INTERNAL_PURCHASE_CAPTURE && os(iOS)
                if InternalPurchaseCapture.permits(host: store.configuration.apiBaseURL.host, account: store.authService.currentUser?.id) {
                    InternalPurchaseCapture.shared.tapped()
                }
                Task { await PurchaseCaptureOrigin.$statusTap.withValue(true) { await billing.retryActivation() } }
                #else
                Task { await billing.retryActivation() }
                #endif
            } label: {
                HStack(spacing: 7) {
                    if billing.isRetryingActivation {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(billing.isRetryingActivation ? "Checking…" : "Check purchase status")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(billing.isPerformingStoreKitOperation)

            Button {
                Task { await billing.restorePurchases() }
            } label: {
                HStack(spacing: 7) {
                    if billing.isRestoring {
                        ProgressView()
                    } else {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    Text(billing.isRestoring ? "Restoring" : "Restore")
                }
            }
            .buttonStyle(.bordered)
            .disabled(billing.isPerformingStoreKitOperation)
        }
        .font(.caption.weight(.semibold))
        .disabled(!canCheckApplePurchases)
    }
}

private struct BillingProductCard: View {
    @Environment(BillingStore.self) private var billing
    var product: BillingProduct

    private var isActive: Bool {
        billing.isCurrentSubscriptionProduct(product)
    }

    private var isExpired: Bool {
        billing.isExpiredSubscriptionProduct(product)
    }

    private var isScheduled: Bool {
        billing.isScheduledSubscriptionProduct(product)
    }

    private var isPurchasing: Bool {
        billing.purchasingProductId == product.id
    }

    private var actionTitle: String {
        if billing.supportGrantAccount != nil || billing.hasPersonalAccessWithExpiredAppleSubscription { return "Subscribe" }
        if isActive {
            return "Current Plan"
        }
        if isExpired {
            return "Renew"
        }
        if isScheduled {
            return "Scheduled"
        }
        if billing.hasActiveSubscription {
            if !billing.canStartSubscriptionPurchase {
                return "Subscription Active"
            }
            return "Switch Plan"
        }
        return "Subscribe"
    }

    private var actionIcon: String {
        if isActive {
            return "checkmark"
        }
        if isExpired {
            return "arrow.clockwise"
        }
        if isScheduled {
            return "calendar.badge.clock"
        }
        if billing.hasActiveSubscription {
            if !billing.canStartSubscriptionPurchase {
                return "checkmark"
            }
            return "arrow.triangle.2.circlepath"
        }
        return "cart"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(product.displayName)
                            .font(.headline)
                        if isActive {
                            Text("Active")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.green.opacity(0.12), in: Capsule())
                        } else if isScheduled {
                            Text("Scheduled")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.blue)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.blue.opacity(0.12), in: Capsule())
                        } else if isExpired {
                            Text("Expired")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.orange.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(product.description)
                        .font(.subheadline)
                        .foregroundStyle(BillingSecondaryTextStyle())
                        .fixedSize(horizontal: false, vertical: true)
                    if isScheduled {
                        Text(scheduledDetail)
                            .font(.caption)
                            .foregroundStyle(BillingSecondaryTextStyle())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(product.displayPrice)
                        .font(.title3.weight(.bold))
                    Text(product.periodLabel)
                        .font(.caption)
                        .foregroundStyle(BillingSecondaryTextStyle())
                }
            }

            Button {
                Task { await billing.purchase(product) }
            } label: {
                HStack(spacing: 8) {
                    if isPurchasing {
                        ProgressView()
                    } else {
                        Image(systemName: actionIcon)
                    }
                    Text(actionTitle)
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background((isActive || isScheduled) ? Color.green.opacity(0.16) : BillingControlColors.filledBackground, in: Capsule())
                .foregroundStyle((isActive || isScheduled) ? Color.primary : Color.white)
            }
            .buttonStyle(.plain)
            .disabled(
                isActive
                    || isScheduled
                    || billing.isPerformingStoreKitOperation
                    || !billing.canStartSubscriptionPurchase
            )
            .opacity(!billing.isPerformingStoreKitOperation || isPurchasing ? 1 : 0.56)
        }
        .padding(16)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke((isActive || isScheduled) ? Color.green.opacity(0.34) : Color.secondary.opacity(0.14), lineWidth: 1)
        }
    }

    private var scheduledDetail: String {
        if let date = billing.scheduledEffectiveDate {
            return "Starts \(date.formatted(date: .abbreviated, time: .shortened))."
        }
        return "Starts at the next renewal."
    }
}

private struct CreditPackCard: View {
    @Environment(BillingStore.self) private var billing
    var product: BillingProduct
    let onRegionDenial: (AiAvailability) -> Void

    private var isPurchasing: Bool {
        billing.purchasingProductId == product.id
    }

    private var isDisabled: Bool {
        !billing.canStartCreditPackPurchase
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(product.displayName)
                        .font(.headline)
                    Text("\(product.creditAmount ?? 0) AI credits")
                        .font(.subheadline)
                        .foregroundStyle(BillingSecondaryTextStyle())
                }
                Spacer()
                Text(product.displayPrice)
                    .font(.title3.weight(.bold))
            }

            Button {
                Task { await billing.purchase(product, onCreditRegionDenial: onRegionDenial) }
            } label: {
                HStack(spacing: 8) {
                    if isPurchasing {
                        ProgressView()
                    } else {
                        Image(systemName: "bolt.fill")
                    }
                    Text(billing.plansDisplayAccess(for: "ai_assistant") == .allowed || billing.configuration.mode == .storekitLocal ? "Buy Credits" : "Personal required")
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(isDisabled ? Color.secondary.opacity(0.18) : BillingControlColors.filledBackground, in: Capsule())
                .foregroundStyle(isDisabled ? Color.secondary : Color.white)
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
        }
        .padding(14)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
        }
    }
}

#Preview {
    NavigationStack {
        SubscriptionView()
            .environment(WorkspaceStore())
            .environment(BillingStore())
            .environment(WorkspaceAccessRefreshCoordinator())
    }
}

enum KTStoreKitUI {
    static var canManageSubscriptions: Bool {
        #if os(iOS) || os(visionOS)
        true
        #else
        false
        #endif
    }
}

extension View {
    @ViewBuilder
    func ktManageSubscriptionsSheet(isPresented: Binding<Bool>) -> some View {
        #if os(iOS) || os(visionOS)
        self.manageSubscriptionsSheet(isPresented: isPresented)
        #else
        self
        #endif
    }

    @ViewBuilder
    func ktHideTabBarOnPhone() -> some View {
        #if os(iOS)
        self.toolbar(.hidden, for: .tabBar)
        #else
        self
        #endif
    }
}
