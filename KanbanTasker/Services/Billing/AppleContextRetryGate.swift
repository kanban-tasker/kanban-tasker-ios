import Foundation

/// The purchase-context quota survives a process restart. Persist only an expiry
/// under an account/deployment digest. No proof, context or credential is cached.
actor AppleContextRetryGate {
    static let shared = AppleContextRetryGate()

    private func key(_ deployment: URL, _ account: Int) -> String {
        "kt.apple.context.retry.v1." + AppleBindingRejectionCache.hash([deployment.absoluteString, String(account)])
    }

    func check(deployment: URL, account: Int, now: Date = Date()) throws {
        let name = key(deployment, account)
        guard let deadline = UserDefaults.standard.object(forKey: name) as? Date else { return }
        guard deadline <= now else {
            throw APIError.requestFailed(429, "Please wait a moment and try again.", path: "api/v1/billing/apple/purchase-context")
        }
        UserDefaults.standard.removeObject(forKey: name)
    }

    func record(deployment: URL, account: Int, retryAfter: String?, now: Date = Date()) {
        let name = key(deployment, account)
        let deadline = PagingRetryAfterGate.deadline(retryAfter, now: now) ?? now.addingTimeInterval(5)
        guard deadline > now else { return }
        if let existing = UserDefaults.standard.object(forKey: name) as? Date, existing >= deadline { return }
        UserDefaults.standard.set(deadline, forKey: name)
    }
}
