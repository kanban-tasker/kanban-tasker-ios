import Foundation
import Observation

protocol AnnouncementAPIProviding: Sendable {
    func getActiveAnnouncements() async throws -> [AppAnnouncement]
    func dismissAnnouncement(_ announcementId: Int64) async throws
}

@MainActor
@Observable
final class AnnouncementStore {
    var activeAnnouncements: [AppAnnouncement] = []
    var dismissalMessage: String?

    @ObservationIgnored private var api: (any AnnouncementAPIProviding)?
    @ObservationIgnored private var owner: String?
    @ObservationIgnored private var currentGeneration: @MainActor () -> UInt64? = { nil }
    @ObservationIgnored private var pollingTask: Task<Void, Never>?
    @ObservationIgnored private var automaticRead: (generation: UInt64, task: Task<Void, Never>)?
    @ObservationIgnored private var readID = UUID()
    @ObservationIgnored private var sessionID = UUID()
    @ObservationIgnored private var dismissing: Set<Int64> = []
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var hasActivated = false

    var currentAnnouncement: AppAnnouncement? {
        activeAnnouncements.first
    }

    func configure(api: any AnnouncementAPIProviding, owner: String? = nil,
                   currentGeneration: @escaping @MainActor () -> UInt64? = { 0 }) {
        guard owner == nil || self.owner != owner else { return }
        clear()
        self.api = api
        self.owner = owner
        self.currentGeneration = currentGeneration
    }

    // The first authenticated poll covers cold activation in either order.
    // All windows observe the same application phase and share this store.
    @discardableResult
    func sceneActivityChanged(isActive active: Bool) -> Task<Void, Never>? {
        guard active != isActive else { return nil }
        isActive = active
        guard active else { return nil }
        defer { hasActivated = true }
        guard hasActivated, pollingTask != nil else { return nil }
        return refreshAutomatically()
    }

    @discardableResult
    func startPolling() -> Task<Void, Never>? {
        guard pollingTask == nil, currentGeneration() != nil else { return nil }
        let first = refreshAutomatically()
        pollingTask = Task { [weak self] in
            await first?.value
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(600))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                await self.refreshAutomatically()?.value
            }
        }
        return first
    }

    private func refreshAutomatically() -> Task<Void, Never>? {
        guard let generation = currentGeneration() else { return nil }
        if let automaticRead, automaticRead.generation == generation, !automaticRead.task.isCancelled {
            return automaticRead.task
        }
        automaticRead?.task.cancel()
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            if self.currentGeneration() == generation { await self.refresh(isSignedIn: true) }
            if !Task.isCancelled { self.automaticRead = nil }
        }
        automaticRead = (generation, task)
        return task
    }

    func clear() {
        pollingTask?.cancel()
        pollingTask = nil
        automaticRead?.task.cancel()
        automaticRead = nil
        readID = UUID()
        sessionID = UUID()
        dismissing = []
        owner = nil
        api = nil
        currentGeneration = { nil }
        activeAnnouncements = []
        dismissalMessage = nil
    }

    func refresh(isSignedIn: Bool) async {
        guard !Task.isCancelled else { return }
        guard isSignedIn else {
            clear()
            return
        }
        guard let api, let generation = currentGeneration() else { return }
        let request = UUID()
        readID = request
        do {
            let rows = try await api.getActiveAnnouncements()
            guard readID == request, !Task.isCancelled, currentGeneration() == generation else { return }
            activeAnnouncements = rows.filter { !dismissing.contains($0.id) }
        } catch {
            guard readID == request, !Task.isCancelled, currentGeneration() == generation,
                  !WorkspaceStore.isCancellation(error) else { return }
            activeAnnouncements = []
            #if DEBUG
            print("Announcement refresh failed: \(APIError.userFacingMessage(for: error))")
            #endif
        }
    }

    func dismiss(_ announcement: AppAnnouncement) async {
        guard let api, !Task.isCancelled, let generation = currentGeneration(), activeAnnouncements.contains(announcement),
              dismissing.insert(announcement.id).inserted else { return }
        let session = sessionID
        defer {
            if sessionID == session {
                dismissing.remove(announcement.id)
                // A response started before the dismissal settled can still contain the old row.
                if currentGeneration() == generation { readID = UUID() }
            }
        }
        activeAnnouncements.removeAll { $0.id == announcement.id }
        do {
            try await api.dismissAnnouncement(announcement.id)
        } catch {
            guard sessionID == session, !Task.isCancelled, currentGeneration() == generation,
                  !WorkspaceStore.isCancellation(error) else { return }
            dismissalMessage = "Could not dismiss announcement. It may reappear later."
        }
    }

    func clearDismissalMessage() {
        dismissalMessage = nil
    }
}
