import CryptoKit
import Foundation

nonisolated struct SubscriptionDeliveryNotice: Sendable, Equatable {
    var unconfirmed = false
    var ownership: AppleResolutionIssue?
}

nonisolated struct AppleResolutionReadDelay: Error, Sendable {
    let seconds: TimeInterval
    let commandRejectedBeforeProcessing: Bool
    var isResolverRateLimit = false
    var isStatusReadUnavailable = false
}

// In-memory presentation identity, never an entitlement or permission to recover.
nonisolated struct AppleSubscriptionPeriod: Equatable, Sendable {
    let account, environment, product, chain, transaction: String
    let start, end: Date

    func precedes(_ current: Self, now: Date) -> Bool {
        account == current.account && environment == current.environment && product == current.product &&
        chain == current.chain && transaction != current.transaction &&
        end <= current.start && current.start <= now && now < current.end
    }
}

nonisolated struct AppleRecoveryOffer: Equatable, Identifiable, Sendable {
    let id: UUID
    let period: AppleSubscriptionPeriod
    var account: String { period.account }
    let resume: Bool
    var isMissedPurchase = false

    // Sandbox can announce the next authorized period just before its start,
    // then replay the previous period. Do not roll the visible link backward.
    func supersedes(_ other: Self, now: Date = Date()) -> Bool {
        !isMissedPurchase && period.end > now && account == other.account &&
        period.environment == other.period.environment && period.product == other.period.product &&
        period.chain == other.period.chain && period.transaction != other.period.transaction &&
        other.period.end <= period.start
    }
}

nonisolated enum AppleResolutionIssue: Error, LocalizedError, Equatable, Sendable {
    enum EndedReason: Equatable, Sendable {
        case recoveryPeriodEnded, unconfirmedDelivery, unconfirmedDeliveryOnExpiredChain
    }
    case earlier, expired, differentOwner, unknownOwner, review, pending, unavailable, revoked, unsupported, retryLater
    case offer(AppleRecoveryOffer)
    case endedPeriod(AppleSubscriptionPeriod, EndedReason)

    var isDeliveryNotice: Bool {
        if case .endedPeriod(_, let reason) = self { return reason != .recoveryPeriodEnded }
        return [.unsupported, .expired, .earlier, .pending].contains(self)
    }

    static let ownershipGuidancePriority: [Self] = [.review, .unknownOwner, .differentOwner]
    var requiresOwnershipGuidance: Bool { Self.ownershipGuidancePriority.contains(self) }

    var errorDescription: String? {
        switch self {
        case .earlier: "The App Store returned an earlier subscription period. We couldn’t confirm a new purchase. Check your Apple subscriptions or contact support before trying again."
        case .expired: "This subscription period has ended. Its delivery could not be confirmed. Contact support if you need help."
        case .endedPeriod(_, let reason): reason != .recoveryPeriodEnded
            ? "An earlier subscription period ended. Its delivery could not be confirmed. Contact support if you need help."
            : "This subscription period has ended. Check purchase status for a newer period."
        case .differentOwner: "This purchase belongs to another Kanban account. Sign in to the account used for the purchase or contact support."
        case .unknownOwner: "We couldn’t link this purchase to your Kanban account. Check again or contact support."
        case .review: "Support needs to verify ownership before this subscription can move to your account."
        case .pending: "Your purchase is still being checked. Check its status again later; you don’t need to buy it again."
        case .unavailable: "This subscription cannot be recovered right now. Your current plan is shown separately."
        case .revoked: "The App Store reports that this purchase was revoked."
        case .unsupported: "Kanban couldn’t confirm delivery for an App Store purchase. Check its status or contact support."
        case .retryLater: "The App Store purchase check is temporarily unavailable. Please check again later."
        case .offer(let offer): offer.isMissedPurchase
            ? "An earlier purchase wasn’t applied to your account. You can claim the missed Personal time and credits. No new subscription has started."
            : (offer.resume ? "Linking is already in progress. Review the account to continue." : "Review which Kanban account will receive the remaining Personal access. You don’t need to subscribe again.")
        }
    }
}

// A per-account defaults key, not an entitlement or delivery receipt. No JWS, account
// token, email, or recoverable proof is written. All callers are coordinator-isolated.
nonisolated struct AppleBindingRejectionCache {
    struct Entry: Codable { let key: String; let expires: Date }
    let defaults: UserDefaults
    let namespace: String
    init(deployment: URL, bundle: String, scope: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var components = URLComponents(url: deployment, resolvingAgainstBaseURL: false)
        let scheme = components?.scheme?.lowercased()
        components?.scheme = scheme
        let host = components?.host?.lowercased()
        components?.host = host
        let base = (components?.string ?? deployment.absoluteString).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        namespace = "kt.apple.binding.v1." + Self.hash([base, bundle, scope])
    }
    static func hash(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.map { "\($0.utf8.count):\($0)" }.joined().utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func contains(_ key: String, now: Date = Date()) -> Bool {
        entries(now).contains { $0.key == key }
    }
    func insert(_ key: String, now: Date = Date()) {
        var rows = entries(now).filter { $0.key != key }
        rows.append(Entry(key: key, expires: now.addingTimeInterval(86400)))
        defaults.set(try? JSONEncoder().encode(Array(rows.suffix(128))), forKey: namespace)
    }
    func purge() { defaults.removeObject(forKey: namespace) }
    // Separate from rejection suppression: an interrupted write is neither a rejection
    // nor a receipt. Preserve the fence across process death; always allow resolve.
    func verifyWasIssued(_ transaction: String) -> Bool {
        defaults.bool(forKey: namespace + ".verify." + transaction)
    }
    func markVerifyIssued(_ transaction: String) {
        defaults.set(true, forKey: namespace + ".verify." + transaction)
    }
    func clearVerifyIssued(_ transaction: String) {
        defaults.removeObject(forKey: namespace + ".verify." + transaction)
    }
    private func entries(_ now: Date) -> [Entry] {
        guard let data = defaults.data(forKey: namespace),
              let rows = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        let live = rows.filter { $0.expires > now }
        if live.count != rows.count {
            if live.isEmpty { purge() }
            else { defaults.set(try? JSONEncoder().encode(live), forKey: namespace) }
        }
        return live
    }
}
