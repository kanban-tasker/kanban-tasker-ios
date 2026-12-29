import XCTest
@testable import KanbanTasker

@MainActor
final class SubscriptionStoreKitPresentationPolicyTests: XCTestCase {
    func testComplimentaryAccessAlwaysUsesStatusOnlyPresentation() {
        for isManagedOutsideApple in [false, true] {
            for hasActiveSubscription in [false, true] {
                for planResolution in [BillingPlanResolution.unknown, .freeCloud, .personal] {
                    XCTAssertEqual(
                        SubscriptionStoreKitPresentationPolicy.resolveSubscriptionSection(
                            isComplimentaryAccess: true,
                            isManagedOutsideApple: isManagedOutsideApple,
                            hasActiveSubscription: hasActiveSubscription,
                            planResolution: planResolution
                        ),
                        .complimentaryAccess
                    )
                }
            }
        }

        XCTAssertFalse(
            SubscriptionStoreKitPresentationPolicy.showsPurchaseRecoverySection(
                isComplimentaryAccess: true
            )
        )
    }

    func testOrdinaryStoreKitAndExternalManagementPresentationsRemainDistinct() {
        XCTAssertEqual(
            SubscriptionStoreKitPresentationPolicy.resolveSubscriptionSection(
                isComplimentaryAccess: false,
                isManagedOutsideApple: true,
                hasActiveSubscription: true,
                planResolution: .personal
            ),
            .externallyManaged
        )
        XCTAssertEqual(
            SubscriptionStoreKitPresentationPolicy.resolveSubscriptionSection(
                isComplimentaryAccess: false,
                isManagedOutsideApple: false,
                hasActiveSubscription: true,
                planResolution: .unknown
            ),
            .unrecognizedActivePlan
        )
        XCTAssertEqual(
            SubscriptionStoreKitPresentationPolicy.resolveSubscriptionSection(
                isComplimentaryAccess: false,
                isManagedOutsideApple: false,
                hasActiveSubscription: false,
                planResolution: .freeCloud
            ),
            .products
        )
        XCTAssertTrue(
            SubscriptionStoreKitPresentationPolicy.showsPurchaseRecoverySection(
                isComplimentaryAccess: false
            )
        )
    }

    func testComplimentaryStoreCannotStartOrRestoreAStoreKitSubscription() async {
        let service = ComplimentaryBillingServiceSpy()
        let store = BillingStore(
            configuration: AppConfiguration(
                apiBaseURL: URL(string: "https://kanban.example.test")!,
                authMode: .microsoft,
                localDevUser: "review@example.test",
                microsoftClientId: "client-id",
                microsoftAuthorityURL: "https://login.microsoftonline.com/common",
                microsoftRedirectURI: "msauth.test://auth",
                microsoftScopes: ["scope"],
                localDevAuthEnabled: false,
                billing: BillingConfiguration(
                    isEnabled: true,
                    mode: .appleBackend,
                    entitlementId: "workspace_access",
                    subscriptionProductIds: ["com.example.personal.monthly"],
                    creditProductIds: ["com.example.credits.500"]
                )
            ),
            service: service
        )
        store.apply(overview: BillingOverview(
            plans: [],
            status: BackendBillingStatus(
                productCode: "kanban_tasker",
                accountId: "review-account",
                planCode: "personal_monthly",
                subscriptionStatus: "active",
                currentPeriodEnd: nil,
                cancelAtPeriodEnd: false,
                provider: nil,
                pendingPlanCode: nil,
                pendingProductId: nil,
                pendingEffectiveDate: nil,
                managementMode: "complimentary",
                managementMessage: nil,
                accessSource: "complimentary",
                accessGrantType: "store_review",
                accessExpiresAt: Date(timeIntervalSince1970: 1_800_000_000)
            ),
            entitlements: BackendBillingEntitlements(
                productCode: "kanban_tasker",
                accountId: "review-account",
                planCode: "personal_monthly",
                subscriptionStatus: "active",
                features: ["workspace_access": .bool(true)]
            ),
            usageSummary: nil,
            storageUsage: nil,
            aiCredits: nil
        ))
        let product = BillingProduct(
            id: "com.example.personal.monthly",
            displayName: "Personal Monthly",
            description: "Monthly Personal access",
            displayPrice: "$7.99",
            periodLabel: "Every month"
        )

        XCTAssertTrue(store.isComplimentaryAccess)
        XCTAssertFalse(store.canStartSubscriptionPurchase)
        XCTAssertFalse(store.canRestoreAppStorePurchases)
        XCTAssertFalse(store.isCurrentSubscriptionProduct(product))

        await store.purchase(product)
        await store.restorePurchases()

        let calls = service.calls()
        XCTAssertEqual(calls.purchase, 0)
        XCTAssertEqual(calls.restore, 0)
        if AppConfiguration.independent {
            // The server client never enters the App Store restore flow.
            XCTAssertNil(store.statusMessage)
        } else {
            XCTAssertEqual(store.statusMessage, "Complimentary review access has no App Store subscription to restore.")
        }
    }
}

@MainActor
private final class ComplimentaryBillingServiceSpy: BillingService {
    struct Calls: Equatable, Sendable {
        var purchase = 0
        var restore = 0
    }

    private var recordedCalls = Calls()

    func loadProducts(productIds: [String]) async throws -> [BillingProduct] {
        []
    }

    func purchase(productId: String, entitlementId: String) async throws -> BillingPurchaseOutcome {
        recordedCalls.purchase += 1
        return .userCancelled
    }

    func purchaseCreditPack(productId: String) async throws -> BillingCreditPurchaseOutcome {
        BillingCreditPurchaseOutcome(productId: productId, planCode: nil, credits: 500, transactionId: nil)
    }

    func restorePurchases() async throws {
        recordedCalls.restore += 1
    }

    func retryActivation(productIds: [String], entitlementId: String) async throws -> BillingEntitlement? {
        nil
    }

    func currentEntitlement(
        productIds: [String],
        entitlementId: String,
        forceRefresh: Bool
    ) async throws -> BillingEntitlement? {
        nil
    }

    nonisolated func transactionUpdates(
        productIds: [String],
        entitlementId: String
    ) -> AsyncStream<BillingTransactionUpdate> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }

    func calls() -> Calls {
        recordedCalls
    }
}
