import Foundation

/// A board can disappear before an accepted move finishes. Keep just those
/// viewports until their existing writers finish; never start a second write.
@MainActor
final class DepartingBoardMoves {
    private struct Departure {
        let boardID: Int
        let viewport: BoardViewport
        let completion: Task<Void, Never>
    }

    private var departures: [ObjectIdentifier: Departure] = [:]

    func finish(_ viewport: BoardViewport, boardID: Int, reportFailure: @escaping (String) -> Void) {
        let id = ObjectIdentifier(viewport)
        guard departures[id] == nil else { return }
        // The optimistic rows may already be gone while conflict recovery is reading.
        guard viewport.hasPendingMoveWork else { viewport.close(); return }

        let completion = Task {
            let current = await viewport.waitForPendingMoves()
            guard departures.removeValue(forKey: id) != nil else { return }
            if current, let message = viewport.moveConflictNotice ?? viewport.errorMessage { reportFailure(message) }
            viewport.close()
        }
        departures[id] = Departure(boardID: boardID, viewport: viewport, completion: completion)
    }

    /// A replacement search or reopened board must not read the pre-move order.
    func wait(for boardID: Int) async {
        while !Task.isCancelled, let pending = departures.values.first(where: { $0.boardID == boardID }) {
            await pending.completion.value
        }
    }

    func invalidate() {
        let retired = departures
        departures.removeAll()
        for entry in retired.values {
            entry.viewport.close()
            entry.completion.cancel()
        }
    }
}
