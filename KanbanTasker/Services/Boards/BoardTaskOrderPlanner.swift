import Foundation

nonisolated struct BoardTaskOrderIntent: Equatable, Sendable {
    let taskID: Int
    let beforeID: Int?
    let afterID: Int?
}

nonisolated enum BoardTaskOrderPlanner {
    static func insertionBeforeID(taskID: Int, requestedBeforeID: Int?, visibleIDs: [Int]) -> Int? {
        guard requestedBeforeID == taskID else { return requestedBeforeID }
        guard let index = visibleIDs.firstIndex(of: taskID) else { return visibleIDs.first }
        return visibleIDs.dropFirst(index + 1).first { $0 != taskID }
    }

    static func intents(currentIDs: [Int], desiredIDs: [Int]) throws -> [BoardTaskOrderIntent] {
        guard currentIDs.count <= 300, currentIDs.count == desiredIDs.count,
              Set(currentIDs).count == currentIDs.count,
              Set(currentIDs) == Set(desiredIDs), currentIDs.allSatisfy({ $0 > 0 }) else {
            throw APIError.requestFailed(400, "This task order is unavailable.")
        }
        var working = currentIDs
        var result: [BoardTaskOrderIntent] = []
        for index in desiredIDs.indices {
            guard working[index] != desiredIDs[index] else { continue }
            guard let currentIndex = working.firstIndex(of: desiredIDs[index]) else {
                throw APIError.requestFailed(400, "This task order is unavailable.")
            }
            let movedID = working.remove(at: currentIndex)
            working.insert(movedID, at: index)
            result.append(BoardTaskOrderIntent(taskID: working[index],
                beforeID: index + 1 < working.count ? working[index + 1] : nil,
                afterID: index > 0 ? working[index - 1] : nil))
        }
        return result
    }
}
