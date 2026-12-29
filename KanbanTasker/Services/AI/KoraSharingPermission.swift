import Foundation

/// A local decision for one Kanban account, API environment and disclosure version.
/// It is not a server entitlement and is never sent to Kanban or OpenAI.
struct KoraSharingPermission: Equatable, Identifiable {
    let id: String

    init(origin: URL, account: String) {
        id = "Kora.openAISharing.v1.\(origin.absoluteString)|\(account)"
    }

    @MainActor
    init?(store: WorkspaceStore) {
        let auth = store.authService
        guard auth.isAuthenticated else { return nil }
        if let id = auth.currentUser?.id {
            self.init(origin: store.configuration.apiBaseURL, account: "user:\(id)")
        } else if auth is LocalDevAuthService {
            self.init(origin: store.configuration.apiBaseURL, account: "dev:\(auth.accountName)")
        } else {
            return nil
        }
    }

    func isAllowed(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: id)
    }

    func setAllowed(_ allowed: Bool, in defaults: UserDefaults = .standard) {
        if allowed {
            defaults.set(true, forKey: id)
        } else {
            defaults.removeObject(forKey: id)
        }
    }
}
