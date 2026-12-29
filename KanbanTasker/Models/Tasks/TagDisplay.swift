import Foundation

/// Read-only metadata scoped to the response and workspace that supplied it.
nonisolated struct TagDisplay: Codable, Hashable, Sendable {
    let workspaceId: Int
    let rawName: String
    let tagId: Int?
    let name: String
    let colorHex: String?
}

nonisolated enum TagDisplayHydration {
    static func containsInlineMetadata<Item>(_ items: [Item]) -> Bool {
        items.contains { item in
            switch item {
            case let task as KanbanTask: task.tagDisplay != nil
            case let item as TaskListItem: item.tagDisplay != nil
            case let occurrence as SchedulerOccurrence: occurrence.tagDisplay != nil
            case let row as TaskCollectionItem: row.metadata?.tagDisplay != nil
            default: false
            }
        }
    }

    static func reconcile(_ current: inout KanbanTask, from receipt: KanbanTask) {
        // A placement receipt must not replace tag text edited while it was pending.
        let currentBytes = current.tags.map { Data($0.utf8) }
        let receiptBytes = receipt.tags.map { Data($0.utf8) }
        guard currentBytes == receiptBytes, let display = receipt.tagDisplay else { return }
        current.tagDisplay = display
    }

    static func select(_ display: [TagDisplay], workspaceID: Int?, tags: String?) throws -> [TagDisplay] {
        try Resolver(display).select(workspaceID: workspaceID, tags: tags)
    }

    static func items<Item>(_ items: [Item], display: [TagDisplay]?) throws -> [Item] {
        guard let display else { return items }
        let resolver = try Resolver(display)
        return try items.map { item in
            let hydrated: Any
            switch item {
            case var task as KanbanTask:
                task.tagDisplay = try resolver.select(workspaceID: task.workspaceId, tags: task.tags)
                hydrated = task
            case var item as TaskListItem:
                item.tagDisplay = try resolver.select(workspaceID: item.workspaceId, tags: item.tags)
                hydrated = item
            case var occurrence as SchedulerOccurrence:
                occurrence.tagDisplay = try resolver.select(workspaceID: occurrence.workspaceId, tags: occurrence.tags)
                hydrated = occurrence
            case var row as TaskCollectionItem:
                if var task = row.metadata {
                    task.tagDisplay = try resolver.select(workspaceID: task.workspaceId, tags: task.tags)
                    row.metadata = task
                }
                hydrated = row
            default:
                return item
            }

            guard let result = hydrated as? Item else {
                throw APIError.requestFailed(502, "The tag display response is unavailable.")
            }
            return result
        }
    }

    private struct Resolver {
        let entries: [Int: [Data: TagDisplay]]
        let defaultWorkspace: Int?

        init(_ display: [TagDisplay]) throws {
            var result: [Int: [Data: TagDisplay]] = [:]
            for entry in display {
                let key = Data(entry.rawName.utf8)
                guard entry.workspaceId > 0, entry.tagId.map({ $0 > 0 }) != false,
                      !entry.rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !entry.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      result[entry.workspaceId]?[key] == nil else {
                    throw APIError.requestFailed(502, "The tag display response is invalid.")
                }
                result[entry.workspaceId, default: [:]][key] = entry
            }
            entries = result
            defaultWorkspace = result.count == 1 ? result.keys.first : nil
        }

        func select(workspaceID: Int?, tags: String?) throws -> [TagDisplay] {
            let workspace = workspaceID ?? defaultWorkspace
            var seen = Set<Data>()
            return try TagFormatting.split(tags).filter { seen.insert(Data($0.utf8)).inserted }.map { name in
                guard let workspace, let entry = entries[workspace]?[Data(name.utf8)] else {
                    throw APIError.requestFailed(502, "The tag display response does not match its rows.")
                }
                return entry
            }
        }
    }
}
