import Foundation
import Observation

/// One app-wide presentation owner; acknowledgement is local to this install,
/// not the signed-in account. No network, entitlement, or authentication writes.
@MainActor @Observable
final class WhatsNewStore {
    private(set) var presentedRelease: WhatsNewRelease?
    private(set) var presentationOwner: UUID?
    private(set) var didConsiderAutomaticPresentation = false
    let release: WhatsNewRelease
    private let defaults: UserDefaults
    private let acknowledgedKey = "whatsNew.acknowledgedAnnouncementIDs"
    private let baselineKey = "whatsNew.hasEstablishedBaseline"

    init(defaults: UserDefaults = .standard, release: WhatsNewRelease = WhatsNewCatalog.current) {
        self.defaults = defaults
        self.release = release
        // A missing preference is not proof of an update. First adoption/fresh
        // installs establish a baseline silently, but Settings is always usable.
        if !defaults.bool(forKey: baselineKey) {
            acknowledge(release)
            defaults.set(true, forKey: baselineKey)
        }
    }

    func considerAutomaticPresentation(isSafeToPresent: Bool, owner: UUID? = nil) {
        guard !didConsiderAutomaticPresentation else { return }
        didConsiderAutomaticPresentation = true
        guard isSafeToPresent, release.showAutomatically,
              !acknowledgedIDs.contains(release.id), presentedRelease == nil else { return }
        presentedRelease = release
        presentationOwner = owner
    }

    func showFromSettings(owner: UUID? = nil) {
        guard presentedRelease == nil else { return }
        presentedRelease = release
        presentationOwner = owner
    }

    /// Done, Escape, and swipe dismissal all acknowledge the actual shown entry.
    func dismiss() {
        if let presentedRelease { acknowledge(presentedRelease) }
        presentedRelease = nil
        presentationOwner = nil
    }

    /// Sign-out/account deletion must not count as reading an announcement.
    func cancelPresentation() {
        presentedRelease = nil
        presentationOwner = nil
    }

    private var acknowledgedIDs: Set<String> {
        Set(defaults.stringArray(forKey: acknowledgedKey) ?? [])
    }

    private func acknowledge(_ release: WhatsNewRelease) {
        var ids = acknowledgedIDs
        ids.insert(release.id)
        defaults.set(ids.sorted(), forKey: acknowledgedKey)
    }
}
