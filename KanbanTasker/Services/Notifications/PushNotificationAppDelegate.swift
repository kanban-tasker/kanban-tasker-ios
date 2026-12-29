#if os(iOS)
import UIKit
import UserNotifications

nonisolated private final class NotificationResponseCompletion: @unchecked Sendable {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    func callAsFunction() {
        handler()
    }
}

@MainActor
final class PushNotificationAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static weak var pushManager: PushNotificationManager?
    static var routingSession: @MainActor () -> NotificationRoutingSession = { .restoring }
    static var notificationTaskHandler: (@MainActor (NotificationTaskDeepLink) -> NotificationTaskRoutingDecision)? {
        didSet { schedulePendingNotificationDelivery() }
    }
    private static var pending = NotificationTaskRouteBuffer()
    private static var foregroundReadiness = NotificationForegroundReadiness()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await Self.pushManager?.didRegisterForRemoteNotifications(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Self.pushManager?.didFailToRegisterForRemoteNotifications(error: error)
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        Self.schedulePendingNotificationDelivery()
    }

    static func invalidateForegroundReadiness() {
        foregroundReadiness.invalidate()
    }

    static func beginForegroundAccessCheck(isSceneActive: Bool) -> UInt? {
        foregroundReadiness.beginCheck(isSceneActive: isSceneActive)
    }

    static var postStoreKitRevision: UInt? {
        foregroundReadiness.postStoreKitRevision
    }

    static func deliveryReadSatisfiesBillingCheck(_ revision: UInt, started: ContinuousClock.Instant?) -> Bool {
        foregroundReadiness.deliveryReadSatisfiesBillingCheck(revision, started: started)
    }

    static func deferForStoreKit() {
        foregroundReadiness.deferForStoreKit()
    }

    static func storeKitOperationBegan() {
        if foregroundReadiness.isChecking || pending.link != nil {
            deferForStoreKit()
        }
    }

    static var isForegroundReady: Bool { foregroundReadiness.isReady }

    static func verifyForegroundAccess(
        ticket: UInt,
        storeKitIsBusy: () -> Bool,
        refresh: (UInt?) async -> Void
    ) async {
        guard foregroundReadiness.ownsCheck(ticket) else { return }
        guard !storeKitIsBusy() else {
            deferForStoreKit()
            return
        }
        await refresh(postStoreKitRevision)
        // The coordinator owns the shared check; closing a window only cancels
        // that waiter. Session and foreground changes invalidate the ticket itself.
        guard foregroundReadiness.ownsCheck(ticket) else { return }
        if storeKitIsBusy() {
            deferForStoreKit()
        } else {
            foregroundReadiness.finishCheck(ticket)
            schedulePendingNotificationDelivery()
        }
    }

    static func retryPendingNotificationDelivery() {
        pending.reconcile(routingSession())
        schedulePendingNotificationDelivery()
    }

    static func clearPendingNotificationDelivery() {
        pending = NotificationTaskRouteBuffer()
        foregroundReadiness.resetSession()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        guard let link = NotificationTaskDeepLink(userInfo: userInfo) else {
            completionHandler()
            return
        }

        // Keep the notification response alive until the route is safely buffered on
        // the main actor. Completing first can suspend a background process before
        // the actor task runs, which launches the app without preserving the route.
        let completion = NotificationResponseCompletion(completionHandler)
        Task { @MainActor in
            Self.handle(link)
            completion()
        }
    }

    private static func handle(_ link: NotificationTaskDeepLink) {
        pending.receive(link, session: routingSession())
        schedulePendingNotificationDelivery()
    }

    private static func schedulePendingNotificationDelivery() {
        Task { @MainActor in
            await Task.yield()
            deliverPendingNotificationIfPossible()
        }
    }

    private static func deliverPendingNotificationIfPossible() {
        let session = routingSession()
        pending.reconcile(session)
        guard case .signedIn = session, isForegroundReady,
              UIApplication.shared.applicationState == .active, let link = pending.link,
              let notificationTaskHandler
        else {
            return
        }
        switch notificationTaskHandler(link) {
        case .deliver, .discard:
            pending = NotificationTaskRouteBuffer()
        case .deferUntilAccessResolves:
            break
        }
    }
}
#endif
