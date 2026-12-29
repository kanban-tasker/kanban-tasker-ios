import Foundation

nonisolated struct NotificationPushConfig: Codable, Equatable, Sendable {
    var webPushEnabled: Bool
    var webPushPublicKey: String?
    var serviceWorkerPath: String?
    var apnsEnabled: Bool
}

nonisolated struct NotificationPushEndpoint: Codable, Identifiable, Equatable, Sendable {
    var id: Int64
    var provider: String
    var deviceType: String
    var deviceId: String
    var status: String
    var createdAt: Date
    var updatedAt: Date
    var lastDeliveryAt: Date?
    var lastFailureAt: Date?
}

nonisolated struct RegisterNotificationPushEndpointRequest: Encodable, Equatable, Sendable {
    var provider: String
    var deviceType: String
    var deviceId: String
    var token: String
    var subscriptionJson: String?
    var userAgent: String?
    var metadata: [String: String]
}

nonisolated struct UnregisterNotificationPushEndpointRequest: Encodable, Equatable, Sendable {
    var provider: String
    var deviceId: String
}

nonisolated struct NotificationPreferences: Codable, Equatable, Sendable {
    var dueRemindersPushEnabled: Bool
    var updatedAt: Date?
}

nonisolated struct UpdateNotificationPreferencesRequest: Encodable, Equatable, Sendable {
    var dueRemindersPushEnabled: Bool?
}

/// Only the latest foreground access check may release a buffered tap.
nonisolated struct NotificationForegroundReadiness {
    private var generation: UInt = 0
    private(set) var isChecking = false
    private(set) var isReady = false
    private(set) var postStoreKitRevision: UInt?
    private var deferredBillingCutoff: ContinuousClock.Instant?

    mutating func invalidate() {
        if postStoreKitRevision != nil { deferredBillingCutoff = .now }
        invalidateTicket()
    }

    private mutating func invalidateTicket() {
        generation &+= 1
        isChecking = false
        isReady = false
    }

    mutating func beginCheck(isSceneActive: Bool) -> UInt? {
        guard isSceneActive else { return nil }
        invalidateTicket()
        isChecking = true
        return generation
    }

    mutating func deferForStoreKit() {
        invalidate()
        postStoreKitRevision = generation
        deferredBillingCutoff = .now
    }

    func deliveryReadSatisfiesBillingCheck(_ revision: UInt, started: ContinuousClock.Instant?) -> Bool {
        guard revision == postStoreKitRevision, let started, let deferredBillingCutoff else { return false }
        return started >= deferredBillingCutoff
    }

    mutating func resetSession() {
        invalidate()
        postStoreKitRevision = nil
    }

    func ownsCheck(_ ticket: UInt) -> Bool { isChecking && generation == ticket }

    mutating func finishCheck(_ ticket: UInt) {
        guard ownsCheck(ticket) else { return }
        isChecking = false
        postStoreKitRevision = nil
        isReady = true
    }
}

nonisolated enum NotificationRoutingSession: Equatable {
    case restoring
    case signedOut
    case signedIn(UInt)
}

/// Cold-launch taps may wait for session restoration, but never for a new login.
nonisolated struct NotificationTaskRouteBuffer {
    private var owner: NotificationRoutingSession = .restoring
    private(set) var link: NotificationTaskDeepLink?

    mutating func receive(_ link: NotificationTaskDeepLink, session: NotificationRoutingSession) {
        owner = session
        self.link = session == .signedOut ? nil : link
    }

    mutating func reconcile(_ session: NotificationRoutingSession) {
        guard link != nil else { return }
        if session == .signedOut || (owner != .restoring && owner != session) {
            link = nil
        } else if owner == .restoring {
            owner = session
        }
    }
}

nonisolated struct NotificationTaskDeepLink: Equatable, Sendable {
    var taskId: Int
    var workspaceId: Int?

    nonisolated init?(taskId: Int?, workspaceId: Int?) {
        guard let taskId, taskId > 0 else { return nil }
        self.taskId = taskId
        self.workspaceId = workspaceId
    }

    nonisolated init?(userInfo: [AnyHashable: Any]) {
        let data = Self.dictionaryValue(userInfo["data"])
        let taskValue = data?["taskId"] ?? userInfo["taskId"]
        let workspaceValue = data?["workspaceId"] ?? userInfo["workspaceId"]
        self.init(
            taskId: Self.intValue(taskValue),
            workspaceId: Self.intValue(workspaceValue)
        )
    }

    private nonisolated static func dictionaryValue(_ value: Any?) -> [AnyHashable: Any]? {
        if let dictionary = value as? [AnyHashable: Any] {
            return dictionary
        }
        if let dictionary = value as? [String: Any] {
            return dictionary.reduce(into: [AnyHashable: Any]()) { result, entry in
                result[entry.key] = entry.value
            }
        }
        return nil
    }

    private nonisolated static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let int as Int:
            int
        case let int64 as Int64:
            Int(int64)
        case let number as NSNumber:
            number.intValue
        case let string as String:
            Int(string)
        default:
            nil
        }
    }
}
