import Observation

@MainActor
@Observable
final class MyPlateOwnedPresentation {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    var taskToMove: KanbanTask?
    var scrollID: String?
    var selectedBoardChoice: MyPlateBoardChoice?
    var isFilterPresented = false

    func clear() {
        taskToMove = nil; scrollID = nil; selectedBoardChoice = nil; isFilterPresented = false
    }

    func reconcileAuthority(_ viewport: MyPlateAgendaViewport) {
        if viewport.hasLostAuthority { clear() }
    }
}
