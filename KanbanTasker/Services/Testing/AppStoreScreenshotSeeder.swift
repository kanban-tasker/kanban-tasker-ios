#if DEBUG
import CryptoKit
import Foundation

private struct AppStoreDemoSeedContext {
    let operationID: UUID
    let accountGeneration: UInt
    let api: any KanbanAPIProviding
}

private struct AppStoreDemoOwnedWorkspace {
    let workspace: Workspace
    let ownershipMarker: String
}

private enum AppStoreDemoSeedError: Error {
    case ownershipCouldNotBeVerified
}

enum AppStoreScreenshotSeedOwnership {
    nonisolated static let workspaceName = "App Store Demo"
    nonisolated private static let markerPrefix = "[kanban-tasker-app-store-demo:v1:"
    nonisolated private static let markerSuffix = "]"
    nonisolated private static let collisionName = "App Store Demo (Screenshots)"

    nonisolated static func ownershipMarker(
        apiBaseURL: URL,
        accountID: Int?,
        accountName: String
    ) -> String {
        let components = URLComponents(url: apiBaseURL, resolvingAgainstBaseURL: false)
        let environment = [
            components?.scheme?.lowercased(),
            components?.host?.lowercased(),
            components?.port.map(String.init)
        ]
        .compactMap { $0 }
        .joined(separator: ":")
        let account = accountID.map { "id:\($0)" }
            ?? "name:\(accountName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        let digest = SHA256.hash(data: Data("\(environment)|\(account)".utf8))
        let fingerprint = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(markerPrefix)\(fingerprint)\(markerSuffix)"
    }

    nonisolated static func owns(_ workspace: Workspace, marker: String) -> Bool {
        workspace.description
            .split(whereSeparator: \Character.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains(marker)
    }

    nonisolated static func availableWorkspaceName(
        among workspaces: [Workspace],
        excludingWorkspaceID: Int? = nil
    ) -> String {
        let occupied = Set(
            workspaces
                .filter { $0.id != excludingWorkspaceID }
                .map { normalizedName($0.name) }
        )
        if !occupied.contains(normalizedName(workspaceName)) {
            return workspaceName
        }
        if !occupied.contains(normalizedName(collisionName)) {
            return collisionName
        }

        var suffix = 2
        while occupied.contains(normalizedName("App Store Demo (Screenshots \(suffix))")) {
            suffix += 1
        }
        return "App Store Demo (Screenshots \(suffix))"
    }

    nonisolated static func workspaceDescription(marker: String) -> String {
        "A polished sample workspace for App Store screenshots and product demonstrations.\n\n\(marker)"
    }

    nonisolated private static func normalizedName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

enum AppStoreScreenshotSeedDates {
    nonisolated static func date(
        dayOffset: Int,
        hour: Int,
        minute: Int = 0,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        let day = calendar.date(byAdding: .day, value: dayOffset, to: startOfToday) ?? startOfToday
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
    }
}

extension WorkspaceStore {
    nonisolated static let appStoreDemoWorkspaceName = AppStoreScreenshotSeedOwnership.workspaceName

    func seedAppStoreDemoWorkspace() async {
        guard !isSeedingAppStoreDemo, !isSeedingLoadTestData else { return }

        let operationID = UUID()
        let context = AppStoreDemoSeedContext(
            operationID: operationID,
            accountGeneration: captureAccountOperationGeneration(),
            api: api
        )
        activeAppStoreDemoSeedID = operationID
        isSeedingAppStoreDemo = true
        appStoreDemoSeedMessage = "Preparing polished App Store demo data..."
        defer {
            if activeAppStoreDemoSeedID == operationID {
                activeAppStoreDemoSeedID = nil
                isSeedingAppStoreDemo = false
            }
        }

        do {
            let ownedWorkspace = try await upsertAppStoreDemoWorkspace(context: context)
            let workspace = ownedWorkspace.workspace
            try ensureAppStoreDemoContextIsCurrent(context)
            let seededTagIDs = try await seedAppStoreDemoTags(
                ownedWorkspace: ownedWorkspace,
                context: context
            )

            var boards = try await context.api.getBoards(workspaceId: workspace.id)
            try ensureAppStoreDemoContextIsCurrent(context)
            var preferredBoardID = 0
            var seededBoardIDs: Set<Int> = []

            for boardSpec in AppStoreDemoBoardSpec.all {
                try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
                let board = try await upsertAppStoreDemoBoard(
                    boardSpec,
                    workspaceID: workspace.id,
                    existingBoards: boards,
                    context: context
                )
                seededBoardIDs.insert(board.id)
                let columns = try await upsertAppStoreDemoColumns(
                    boardID: board.id,
                    workspaceID: workspace.id,
                    context: context
                )
                try await upsertAppStoreDemoTasks(
                    boardSpec.tasks,
                    board: board,
                    columns: columns,
                    ownedWorkspace: ownedWorkspace,
                    context: context
                )
                try await reconcileAppStoreDemoColumns(
                    columns,
                    boardID: board.id,
                    ownedWorkspace: ownedWorkspace,
                    context: context
                )
                if preferredBoardID == 0 {
                    preferredBoardID = board.id
                }
                boards = try await context.api.getBoards(workspaceId: workspace.id)
                try ensureAppStoreDemoContextIsCurrent(context)
            }

            try await reconcileAppStoreDemoBoards(
                keeping: seededBoardIDs,
                ownedWorkspace: ownedWorkspace,
                context: context
            )
            try await upsertAppStoreDemoLists(
                ownedWorkspace: ownedWorkspace,
                context: context
            )
            try await reconcileAppStoreDemoTags(
                keeping: seededTagIDs,
                ownedWorkspace: ownedWorkspace,
                context: context
            )
            try ensureAppStoreDemoContextIsCurrent(context)

            try await selectAppStoreDemoWorkspace(
                workspace,
                forceBoardId: preferredBoardID
            )
            try ensureAppStoreDemoContextIsCurrent(context)
            try await refreshWorkspaceCatalog()
            try ensureAppStoreDemoContextIsCurrent(context)
            appStoreDemoSeedMessage = "App Store Demo is ready. Open Today, Boards, My Plate, Calendar, Task Details, or Kora to capture."
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentWorkspaceLoad(accountGeneration: context.accountGeneration),
                  activeAppStoreDemoSeedID == operationID else {
                return
            }
            appStoreDemoSeedMessage = appStoreDemoSeedFailureMessage(for: error)
        }
    }

    private func upsertAppStoreDemoWorkspace(
        context: AppStoreDemoSeedContext
    ) async throws -> AppStoreDemoOwnedWorkspace {
        try ensureAppStoreDemoContextIsCurrent(context)
        let workspaces = try await context.api.getWorkspaces(includeArchived: true)
        try ensureAppStoreDemoContextIsCurrent(context)

        let ownershipMarker = AppStoreScreenshotSeedOwnership.ownershipMarker(
            apiBaseURL: configuration.apiBaseURL,
            accountID: authService.currentUser?.id,
            accountName: authService.accountName
        )

        let matching = workspaces
            .filter { AppStoreScreenshotSeedOwnership.owns($0, marker: ownershipMarker) }
            .sorted { $0.id < $1.id }
        var workspace: Workspace
        if let active = matching.first(where: { $0.archivedAt == nil }) {
            workspace = active
        } else if let archived = matching.first {
            workspace = try await context.api.restoreWorkspace(archived.id)
            try ensureAppStoreDemoContextIsCurrent(context)
        } else {
            workspace = .blank
        }

        workspace.name = AppStoreScreenshotSeedOwnership.availableWorkspaceName(
            among: workspaces,
            excludingWorkspaceID: workspace.id == 0 ? nil : workspace.id
        )
        workspace.description = AppStoreScreenshotSeedOwnership.workspaceDescription(
            marker: ownershipMarker
        )
        let saved = try await context.api.saveWorkspace(workspace)
        try ensureAppStoreDemoContextIsCurrent(context)
        let ownedWorkspace = AppStoreDemoOwnedWorkspace(
            workspace: saved,
            ownershipMarker: ownershipMarker
        )
        try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
        return ownedWorkspace
    }

    private func seedAppStoreDemoTags(
        ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws -> Set<Int> {
        let workspaceID = ownedWorkspace.workspace.id
        try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
        var existing = try await context.api.getTags(workspaceId: workspaceID)
        try ensureAppStoreDemoContextIsCurrent(context)
        var seededIDs: Set<Int> = []

        for spec in AppStoreDemoTagSpec.all {
            let matchingIndex = existing.firstIndex {
                normalizedSeedKey($0.name) == normalizedSeedKey(spec.name)
            }
            var tag = matchingIndex.map { existing[$0] } ?? TaskTag(
                id: 0,
                workspaceId: workspaceID,
                name: spec.name,
                normalizedName: normalizedSeedKey(spec.name),
                colorHex: spec.colorHex,
                createdAt: nil,
                updatedAt: nil
            )
            tag.name = spec.name
            tag.normalizedName = normalizedSeedKey(spec.name)
            tag.colorHex = spec.colorHex
            let saved = try await context.api.saveTag(tag, workspaceId: workspaceID)
            try ensureAppStoreDemoContextIsCurrent(context)
            seededIDs.insert(saved.id)
            if let matchingIndex {
                existing[matchingIndex] = saved
            } else {
                existing.append(saved)
            }
        }
        return seededIDs
    }

    private func upsertAppStoreDemoBoard(
        _ spec: AppStoreDemoBoardSpec,
        workspaceID: Int,
        existingBoards: [Board],
        context: AppStoreDemoSeedContext
    ) async throws -> Board {
        try ensureAppStoreDemoContextIsCurrent(context)
        var board = existingBoards.first {
            normalizedSeedKey($0.name) == normalizedSeedKey(spec.name)
        } ?? Board(
            id: 0,
            name: spec.name,
            notes: spec.description,
            description: spec.description,
            createdAt: nil,
            archivedAt: nil,
            tasks: nil
        )
        board.name = spec.name
        board.notes = spec.description
        board.description = spec.description
        board.archivedAt = nil
        let saved = try await context.api.saveBoard(board, workspaceId: workspaceID)
        try ensureAppStoreDemoContextIsCurrent(context)
        return saved
    }

    private func upsertAppStoreDemoColumns(
        boardID: Int,
        workspaceID: Int,
        context: AppStoreDemoSeedContext
    ) async throws -> [String: KanbanColumn] {
        let columnSession = try await ConfiguredColumnSeedSession(api: context.api, workspaceID: workspaceID, boardID: boardID)
        var existing = columnSession.items
        try ensureAppStoreDemoContextIsCurrent(context)
        var seeded: [KanbanColumn] = []

        for (position, spec) in AppStoreDemoColumnSpec.all.enumerated() {
            let matchingIndex = existing.firstIndex {
                normalizedSeedKey($0.columnName) == normalizedSeedKey(spec.name)
            }
            var column = matchingIndex.map { existing[$0] } ?? KanbanColumn(
                id: 0,
                boardId: boardID,
                columnName: spec.name,
                position: position,
                maxTaskLimit: 0,
                width: nil,
                colorHex: spec.colorHex,
                isArchive: spec.isCompleted,
                isCompleted: spec.isCompleted,
                isFuture: false
            )
            column.boardId = boardID
            column.columnName = spec.name
            column.position = position
            column.maxTaskLimit = 0
            column.colorHex = spec.colorHex
            column.isArchive = spec.isCompleted
            column.isCompleted = spec.isCompleted
            column.isFuture = false
            let saved = try await columnSession.write(column)
            try ensureAppStoreDemoContextIsCurrent(context)
            seeded.append(saved)
            if let matchingIndex {
                existing[matchingIndex] = saved
            } else {
                existing.append(saved)
            }
        }

        let seededIDs = Set(seeded.map(\.id))
        let extraIDs = existing
            .filter { !seededIDs.contains($0.id) }
            .sorted {
                if $0.position == $1.position { return $0.id < $1.id }
                return $0.position < $1.position
            }
            .map(\.id)
        try await columnSession.order(seeded.map(\.id) + extraIDs)
        try ensureAppStoreDemoContextIsCurrent(context)
        return Dictionary(uniqueKeysWithValues: seeded.map { ($0.columnName, $0) })
    }

    private func reconcileAppStoreDemoColumns(
        _ seededColumns: [String: KanbanColumn],
        boardID: Int,
        ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws {
        let workspaceID = ownedWorkspace.workspace.id
        let orderedSeededIDs = AppStoreDemoColumnSpec.all.compactMap {
            seededColumns[$0.name]?.id
        }
        let seededIDs = Set(orderedSeededIDs)
        let columnSession = try await ConfiguredColumnSeedSession(api: context.api, workspaceID: workspaceID, boardID: boardID)
        let current = columnSession.items
        try ensureAppStoreDemoContextIsCurrent(context)
        let extras = current.filter { !seededIDs.contains($0.id) }

        if !extras.isEmpty {
            try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
            for extra in extras {
                try await columnSession.remove(extra.id)
                try ensureAppStoreDemoContextIsCurrent(context)
            }
        }

        try await columnSession.order(orderedSeededIDs)
        try ensureAppStoreDemoContextIsCurrent(context)
    }

    private func reconcileAppStoreDemoBoards(
        keeping seededBoardIDs: Set<Int>,
        ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws {
        let workspaceID = ownedWorkspace.workspace.id
        let current = try await context.api.getBoards(workspaceId: workspaceID)
        try ensureAppStoreDemoContextIsCurrent(context)
        let extras = current.filter { !seededBoardIDs.contains($0.id) }
        guard !extras.isEmpty else { return }

        try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
        for extra in extras {
            try await context.api.deleteBoard(extra.id, workspaceId: workspaceID)
            try ensureAppStoreDemoContextIsCurrent(context)
        }
    }

    private func reconcileAppStoreDemoTags(
        keeping seededTagIDs: Set<Int>,
        ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws {
        let workspaceID = ownedWorkspace.workspace.id
        let current = try await context.api.getTags(workspaceId: workspaceID)
        try ensureAppStoreDemoContextIsCurrent(context)
        let extras = current.filter { !seededTagIDs.contains($0.id) }
        guard !extras.isEmpty else { return }

        try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
        for extra in extras {
            try await context.api.deleteTag(
                extra.id,
                removeFromTasks: true,
                workspaceId: workspaceID
            )
            try ensureAppStoreDemoContextIsCurrent(context)
        }
    }

    private func upsertAppStoreDemoTasks(
        _ specs: [AppStoreDemoTaskSpec],
        board: Board,
        columns: [String: KanbanColumn],
        ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws {
        let workspaceID = ownedWorkspace.workspace.id
        try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
        var existing = try await context.api.getTasks(
            options: TaskSearchOptions(boardId: board.id, includeArchived: true),
            workspaceId: workspaceID
        )
        try ensureAppStoreDemoContextIsCurrent(context)
        var seededTaskIDs: Set<Int> = []

        for (index, spec) in specs.enumerated() {
            guard let column = columns[spec.columnName] else { continue }
            let matchingIndex = existing.firstIndex {
                normalizedSeedKey($0.title) == normalizedSeedKey(spec.title)
            }
            var task = matchingIndex.map { existing[$0] } ?? KanbanTask.blank(
                boardId: board.id,
                columnName: column.columnName
            )
            let dueAt = spec.dueDayOffset.map {
                AppStoreScreenshotSeedDates.date(dayOffset: $0, hour: spec.dueHour, minute: spec.dueMinute)
            }
            task.boardId = board.id
            task.title = spec.title
            task.description = spec.description
            task.category = column.columnName
            task.positionKey = Int64((index + 1) * 1_000_000)
            task.priority = spec.priority.rawValue
            task.colorKey = spec.priority.rawValue
            task.tags = TagFormatting.join(spec.tags)
            task.startAt = spec.dueDayOffset.map {
                AppStoreScreenshotSeedDates.date(dayOffset: $0 - 1, hour: 9)
            }
            task.dueAt = dueAt
            task.endAt = dueAt.flatMap { Calendar.autoupdatingCurrent.date(byAdding: .hour, value: 1, to: $0) }
            task.finishedAt = spec.isCompleted ? dueAt ?? AppStoreScreenshotSeedDates.date(dayOffset: -1, hour: 16) : nil
            task.archivedAt = nil
            task.reminderOffsetMinutes = dueAt == nil ? nil : 30
            task.isArchived = false
            let saved = try await context.api.saveTask(task, workspaceId: workspaceID)
            try ensureAppStoreDemoContextIsCurrent(context)
            seededTaskIDs.insert(saved.id)
            if let matchingIndex {
                existing[matchingIndex] = saved
            } else {
                existing.append(saved)
            }

            try await synchronizeAppStoreDemoSteps(
                spec.steps,
                completedCount: spec.completedStepCount,
                taskID: saved.id,
                ownedWorkspace: ownedWorkspace,
                context: context
            )
            try await synchronizeAppStoreDemoActivity(
                spec.activity,
                taskID: saved.id,
                ownedWorkspace: ownedWorkspace,
                context: context
            )
        }

        let current = try await context.api.getTasks(
            options: TaskSearchOptions(boardId: board.id, includeArchived: true),
            workspaceId: workspaceID
        )
        try ensureAppStoreDemoContextIsCurrent(context)
        let extras = current.filter { !seededTaskIDs.contains($0.id) }
        if !extras.isEmpty {
            try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
            for extra in extras {
                try await context.api.deleteTask(extra.id, workspaceId: workspaceID)
                try ensureAppStoreDemoContextIsCurrent(context)
            }
        }
    }

    private func synchronizeAppStoreDemoSteps(
        _ titles: [String],
        completedCount: Int,
        taskID: Int,
        ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws {
        let workspaceID = ownedWorkspace.workspace.id
        let existing = try await context.api.getSteps(taskId: taskID, workspaceId: workspaceID)
            .sorted {
                if $0.position == $1.position { return $0.id < $1.id }
                return $0.position < $1.position
            }
        try ensureAppStoreDemoContextIsCurrent(context)

        for (position, title) in titles.enumerated() {
            let isComplete = position < completedCount
            var step = existing.indices.contains(position) ? existing[position] : TaskStep(
                id: 0,
                taskId: taskID,
                title: title,
                isComplete: isComplete,
                position: position,
                completedAt: nil
            )
            step.taskId = taskID
            step.title = title
            step.isComplete = isComplete
            step.position = position
            step.completedAt = isComplete ? (step.completedAt ?? Date()) : nil
            _ = try await context.api.saveStep(step, workspaceId: workspaceID)
            try ensureAppStoreDemoContextIsCurrent(context)
        }

        let extras = existing.dropFirst(titles.count)
        if !extras.isEmpty {
            try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
            for extra in extras {
                try await context.api.deleteStep(taskId: taskID, stepId: extra.id, workspaceId: workspaceID)
                try ensureAppStoreDemoContextIsCurrent(context)
            }
        }
    }

    private func synchronizeAppStoreDemoActivity(
        _ bodies: [String],
        taskID: Int,
        ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws {
        let workspaceID = ownedWorkspace.workspace.id
        let page = try await context.api.getTaskActivityPage(taskId: taskID, page: BoardPageRequest(), workspaceId: workspaceID)
        try ensureAppStoreDemoContextIsCurrent(context)
        guard page.nextCursor == nil, page.totalCount == page.items.count, page.items.count <= 50,
              page.isAnchoredWindow != true else {
            throw APIError.requestFailed(409, "The demo activity history is too large to replace safely.")
        }
        let existing = page.items
        var availableByBody = Dictionary(grouping: existing) {
            normalizedSeedKey($0.body)
        }
        var retainedIDs: Set<Int> = []

        for body in bodies {
            let key = normalizedSeedKey(body)
            if var available = availableByBody[key], !available.isEmpty {
                let retained = available.removeFirst()
                availableByBody[key] = available
                retainedIDs.insert(retained.id)
                if retained.body != body {
                    _ = try await context.api.updateTaskActivity(
                        taskId: taskID,
                        activityId: retained.id,
                        body: body,
                        workspaceId: workspaceID
                    )
                    try ensureAppStoreDemoContextIsCurrent(context)
                }
            } else {
                let saved = try await context.api.addTaskActivity(
                    taskId: taskID,
                    body: body,
                    workspaceId: workspaceID
                )
                retainedIDs.insert(saved.id)
                try ensureAppStoreDemoContextIsCurrent(context)
            }
        }

        let extras = existing.filter { !retainedIDs.contains($0.id) }
        if !extras.isEmpty {
            try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
            for extra in extras {
                try await context.api.deleteTaskActivity(
                    taskId: taskID,
                    activityId: extra.id,
                    workspaceId: workspaceID
                )
                try ensureAppStoreDemoContextIsCurrent(context)
            }
        }
    }

    private func upsertAppStoreDemoLists(
        ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws {
        let workspaceID = ownedWorkspace.workspace.id
        try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
        var existingLists = try await context.api.getLists(workspaceId: workspaceID)
        try ensureAppStoreDemoContextIsCurrent(context)
        var seededListIDs: Set<Int> = []

        for (sortOrder, spec) in AppStoreDemoListSpec.all.enumerated() {
            let matchingIndex = existingLists.firstIndex {
                normalizedSeedKey($0.name) == normalizedSeedKey(spec.name)
            }
            var list = matchingIndex.map { existingLists[$0] } ?? TaskList.blank
            list.workspaceId = workspaceID
            list.name = spec.name
            list.notes = spec.notes
            list.colorHex = spec.colorHex
            list.iconKey = spec.iconKey
            list.sortOrder = sortOrder
            list.archivedAt = nil
            let savedList = try await context.api.saveList(list, workspaceId: workspaceID)
            try ensureAppStoreDemoContextIsCurrent(context)
            seededListIDs.insert(savedList.id)
            if let matchingIndex {
                existingLists[matchingIndex] = savedList
            } else {
                existingLists.append(savedList)
            }

            var existingItems = try await context.api.getListItems(
                listId: savedList.id,
                options: TaskListItemSearchOptions(includeCompleted: true, includeArchived: true),
                workspaceId: workspaceID
            )
            try ensureAppStoreDemoContextIsCurrent(context)
            var seededItemIDs: [Int] = []
            for (itemOrder, itemSpec) in spec.items.enumerated() {
                let itemIndex = existingItems.firstIndex {
                    normalizedSeedKey($0.title) == normalizedSeedKey(itemSpec.title)
                }
                var item = itemIndex.map { existingItems[$0] } ?? TaskListItem.blank(
                    listId: savedList.id,
                    sortOrder: itemOrder
                )
                item.listId = savedList.id
                item.title = itemSpec.title
                item.notes = itemSpec.notes
                item.tags = TagFormatting.join(itemSpec.tags)
                item.isCompleted = itemSpec.isCompleted
                item.sortOrder = itemOrder
                item.dueAt = itemSpec.dueDayOffset.map {
                    AppStoreScreenshotSeedDates.date(dayOffset: $0, hour: itemSpec.dueHour)
                }
                item.completedAt = itemSpec.isCompleted ? (item.completedAt ?? Date()) : nil
                item.archivedAt = nil
                item.recurrenceKind = "None"
                item.recurrenceInterval = 1
                let savedItem = try await context.api.saveListItem(
                    listId: savedList.id,
                    item: item,
                    workspaceId: workspaceID
                )
                try ensureAppStoreDemoContextIsCurrent(context)
                seededItemIDs.append(savedItem.id)
                if let itemIndex {
                    existingItems[itemIndex] = savedItem
                } else {
                    existingItems.append(savedItem)
                }
            }

            let currentItems = try await context.api.getListItems(
                listId: savedList.id,
                options: TaskListItemSearchOptions(includeCompleted: true, includeArchived: true),
                workspaceId: workspaceID
            )
            try ensureAppStoreDemoContextIsCurrent(context)
            let seededItemIDSet = Set(seededItemIDs)
            let extraItems = currentItems.filter { !seededItemIDSet.contains($0.id) }
            if !extraItems.isEmpty {
                try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
                for extra in extraItems {
                    try await context.api.deleteListItem(
                        listId: savedList.id,
                        itemId: extra.id,
                        workspaceId: workspaceID
                    )
                    try ensureAppStoreDemoContextIsCurrent(context)
                }
            }
            try await context.api.reorderListItems(
                listId: savedList.id,
                orderedItemIds: seededItemIDs,
                workspaceId: workspaceID
            )
            try ensureAppStoreDemoContextIsCurrent(context)
        }

        let currentLists = try await context.api.getLists(workspaceId: workspaceID)
        try ensureAppStoreDemoContextIsCurrent(context)
        let extraLists = currentLists.filter { !seededListIDs.contains($0.id) }
        if !extraLists.isEmpty {
            try await verifyAppStoreDemoOwnership(ownedWorkspace, context: context)
            for extra in extraLists {
                try await context.api.deleteList(extra.id, workspaceId: workspaceID)
                try ensureAppStoreDemoContextIsCurrent(context)
            }
        }
    }

    private func verifyAppStoreDemoOwnership(
        _ ownedWorkspace: AppStoreDemoOwnedWorkspace,
        context: AppStoreDemoSeedContext
    ) async throws {
        try ensureAppStoreDemoContextIsCurrent(context)
        let current = try await context.api.getWorkspace(ownedWorkspace.workspace.id)
        try ensureAppStoreDemoContextIsCurrent(context)
        guard current.id == ownedWorkspace.workspace.id,
              current.archivedAt == nil,
              AppStoreScreenshotSeedOwnership.owns(
                  current,
                  marker: ownedWorkspace.ownershipMarker
              ) else {
            throw AppStoreDemoSeedError.ownershipCouldNotBeVerified
        }
    }

    private func appStoreDemoSeedFailureMessage(for error: any Error) -> String {
        if case AppStoreDemoSeedError.ownershipCouldNotBeVerified = error {
            return "App Store Demo could not be prepared because ownership of the isolated demo workspace could not be verified. Cleanup stopped before any unverified records were changed."
        }
        return "App Store Demo could not be prepared. Confirm this development account can create and update an isolated workspace, then try again."
    }

    private func ensureAppStoreDemoContextIsCurrent(
        _ context: AppStoreDemoSeedContext
    ) throws {
        try ensureAccountOperationIsCurrent(context.accountGeneration)
        guard activeAppStoreDemoSeedID == context.operationID else {
            throw CancellationError()
        }
    }

    private func normalizedSeedKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

private struct AppStoreDemoTagSpec {
    let name: String
    let colorHex: String

    static let all: [AppStoreDemoTagSpec] = [
        .init(name: "Launch", colorHex: "#0A84FF"),
        .init(name: "Design", colorHex: "#BF5AF2"),
        .init(name: "Engineering", colorHex: "#64D2FF"),
        .init(name: "Marketing", colorHex: "#FF9F0A"),
        .init(name: "Customer", colorHex: "#30D158"),
        .init(name: "Research", colorHex: "#5E5CE6"),
        .init(name: "Content", colorHex: "#FF375F"),
        .init(name: "Urgent", colorHex: "#FF453A")
    ]
}

private struct AppStoreDemoColumnSpec {
    let name: String
    let colorHex: String
    let isCompleted: Bool

    static let all: [AppStoreDemoColumnSpec] = [
        .init(name: "Ideas", colorHex: "#8E8E93", isCompleted: false),
        .init(name: "Ready", colorHex: "#0A84FF", isCompleted: false),
        .init(name: "In Progress", colorHex: "#FF9F0A", isCompleted: false),
        .init(name: "Review", colorHex: "#BF5AF2", isCompleted: false),
        .init(name: "Done", colorHex: "#30D158", isCompleted: true)
    ]
}

private struct AppStoreDemoTaskSpec {
    let title: String
    let description: String
    let columnName: String
    let priority: Priority
    let tags: [String]
    let dueDayOffset: Int?
    let dueHour: Int
    let dueMinute: Int
    let steps: [String]
    let completedStepCount: Int
    let activity: [String]

    var isCompleted: Bool { columnName == "Done" }

    init(
        _ title: String,
        _ description: String,
        column: String,
        priority: Priority,
        tags: [String],
        due: Int?,
        hour: Int = 17,
        minute: Int = 0,
        steps: [String] = [],
        completed: Int = 0,
        activity: [String] = []
    ) {
        self.title = title
        self.description = description
        columnName = column
        self.priority = priority
        self.tags = tags
        dueDayOffset = due
        dueHour = hour
        dueMinute = minute
        self.steps = steps
        completedStepCount = completed
        self.activity = activity
    }
}

private struct AppStoreDemoBoardSpec {
    let name: String
    let description: String
    let tasks: [AppStoreDemoTaskSpec]

    static let all: [AppStoreDemoBoardSpec] = [productLaunch, websiteRefresh, teamOperations]

    static let productLaunch = AppStoreDemoBoardSpec(
        name: "Product Launch",
        description: "Coordinate launch planning, design, engineering, marketing, and final approvals in one clear workflow.",
        tasks: [
            .init("Plan launch retrospective", "Collect wins, lessons, and follow-up actions while the launch is still fresh.", column: "Ideas", priority: .low, tags: ["Launch", "Research"], due: 7, hour: 10, steps: ["Draft discussion prompts", "Invite project leads", "Share notes template"]),
            .init("Create partner launch toolkit", "Package approved copy, product images, links, and key dates for launch partners.", column: "Ideas", priority: .medium, tags: ["Marketing", "Content"], due: 5, hour: 15, steps: ["Collect final assets", "Write partner brief", "Confirm distribution list"]),
            .init("Finalize launch day checklist", "Turn the final release plan into a concise, owner-ready checklist for launch morning.", column: "Ready", priority: .high, tags: ["Launch", "Urgent"], due: 0, hour: 11, steps: ["Confirm release owner", "Verify rollback notes", "Schedule status update", "Share support handoff"], completed: 2),
            .init("Prepare App Store release notes", "Write clear customer-facing release notes focused on the most valuable improvements.", column: "Ready", priority: .medium, tags: ["Content", "Launch"], due: 0, hour: 14, minute: 30, steps: ["Draft headline", "Summarize top improvements", "Proofread final copy"], completed: 1),
            .init("Schedule customer announcement", "Prepare the launch email and in-app announcement for the approved release window.", column: "Ready", priority: .medium, tags: ["Marketing", "Customer"], due: 1, hour: 9, steps: ["Confirm audience", "Load approved copy", "Schedule send"]),
            .init("Polish onboarding experience", "Refine the first-run experience so new customers reach their first successful board quickly.", column: "In Progress", priority: .high, tags: ["Design", "Customer"], due: 0, hour: 16, steps: ["Review first-run flow", "Tighten empty-state copy", "Validate keyboard navigation", "Run final usability pass"], completed: 2, activity: ["The updated empty states are ready for the final usability pass."]),
            .init("Capture App Store screenshots", "Create polished iPhone, iPad, and Mac captures that show the real product experience with professional demo data.", column: "In Progress", priority: .high, tags: ["Design", "Launch"], due: 1, hour: 13, steps: ["Prepare demo workspace", "Capture iPhone layouts", "Capture iPad layouts", "Capture Mac layouts", "Review final exports"], completed: 1, activity: ["Marketing copy is approved. Final captures will use the polished demo workspace.", "The iPhone layout is ready for final review."]),
            .init("Resolve launch email deliverability", "Verify sender authentication and inbox placement before scheduling the customer announcement.", column: "In Progress", priority: .high, tags: ["Marketing", "Urgent"], due: -1, hour: 15, steps: ["Review authentication records", "Run inbox placement test", "Confirm sending domain"], completed: 1),
            .init("Verify product analytics events", "Confirm activation and conversion events are reporting correctly in the release candidate.", column: "In Progress", priority: .medium, tags: ["Engineering", "Launch"], due: 2, hour: 12, steps: ["Test onboarding events", "Validate upgrade funnel", "Document dashboard links"], completed: 1),
            .init("Approve launch homepage", "Review responsive layouts, final copy, and primary calls to action before publishing.", column: "Review", priority: .high, tags: ["Design", "Marketing"], due: 0, hour: 13, steps: ["Review desktop layout", "Review mobile layout", "Approve final copy"], completed: 2),
            .init("Review accessibility audit", "Close the final contrast, focus-order, and VoiceOver findings for the release.", column: "Review", priority: .medium, tags: ["Design", "Engineering"], due: 1, hour: 11, steps: ["Check contrast fixes", "Test focus order", "Confirm VoiceOver labels"], completed: 2),
            .init("Define launch success metrics", "Agree on activation, retention, and conversion measures for the first 30 days.", column: "Done", priority: .medium, tags: ["Launch", "Research"], due: -2, hour: 16, steps: ["Choose primary metric", "Set reporting cadence", "Share dashboard"], completed: 3),
            .init("Confirm pricing page copy", "Approve plan names, feature language, and customer-safe billing explanations.", column: "Done", priority: .high, tags: ["Content", "Customer"], due: -1, hour: 12, steps: ["Review plan names", "Verify feature list", "Approve final copy"], completed: 3)
        ]
    )

    static let websiteRefresh = AppStoreDemoBoardSpec(
        name: "Website Refresh",
        description: "A focused content and design workflow for the next customer-facing website update.",
        tasks: [
            .init("Research customer proof points", "Identify the clearest customer outcomes to support the refreshed product story.", column: "Ideas", priority: .low, tags: ["Research", "Customer"], due: 6, hour: 14, steps: ["Review interviews", "Collect measurable outcomes", "Shortlist stories"]),
            .init("Prepare customer case study", "Turn the latest customer interview into a concise, outcome-led case study.", column: "Ready", priority: .medium, tags: ["Content", "Customer"], due: 3, hour: 15, steps: ["Draft narrative", "Select customer quote", "Request approval"]),
            .init("Build responsive feature page", "Implement the approved design across compact, tablet, and desktop breakpoints.", column: "In Progress", priority: .high, tags: ["Engineering", "Design"], due: 2, hour: 17, steps: ["Build page structure", "Add responsive media", "Test key breakpoints"], completed: 2),
            .init("Optimize product screenshots", "Export crisp, lightweight product imagery for retina displays without visible compression.", column: "In Progress", priority: .medium, tags: ["Design", "Engineering"], due: 4, hour: 11, steps: ["Export retina assets", "Verify dark mode", "Run performance audit"], completed: 1),
            .init("Approve updated brand story", "Review the new homepage narrative for clarity, consistency, and customer relevance.", column: "Review", priority: .high, tags: ["Content", "Marketing"], due: 0, hour: 15, steps: ["Review headline hierarchy", "Check proof points", "Approve CTA copy"], completed: 2),
            .init("Publish new design system tokens", "Document and publish the approved color, type, spacing, and component tokens.", column: "Done", priority: .medium, tags: ["Design", "Engineering"], due: -3, hour: 12, steps: ["Finalize tokens", "Publish documentation", "Notify contributors"], completed: 3)
        ]
    )

    static let teamOperations = AppStoreDemoBoardSpec(
        name: "Team Operations",
        description: "Keep recurring team rituals, customer follow-up, and operational improvements visible and actionable.",
        tasks: [
            .init("Collect quarterly planning topics", "Gather decisions, risks, and opportunities for the next planning session.", column: "Ideas", priority: .low, tags: ["Research"], due: 10, hour: 10, steps: ["Ask team leads", "Group related topics", "Share draft agenda"]),
            .init("Prepare weekly team update", "Summarize progress, upcoming milestones, and decisions needed from the team.", column: "Ready", priority: .medium, tags: ["Content"], due: 0, hour: 10, steps: ["Collect highlights", "Add project risks", "Post team update"], completed: 1),
            .init("Follow up on customer feedback", "Close the loop on the highest-impact feedback from this week's customer conversations.", column: "In Progress", priority: .high, tags: ["Customer", "Urgent"], due: 1, hour: 14, steps: ["Group feedback themes", "Assign next actions", "Reply to customers"], completed: 1),
            .init("Review support handoff guide", "Confirm ownership, escalation paths, and launch-week response expectations.", column: "Review", priority: .medium, tags: ["Customer", "Launch"], due: 2, hour: 10, steps: ["Check escalation path", "Verify contact list", "Approve guide"], completed: 2),
            .init("Document release process", "Capture the repeatable release sequence and decision owners for future launches.", column: "Done", priority: .low, tags: ["Engineering", "Launch"], due: -4, hour: 16, steps: ["Outline release flow", "Add rollback steps", "Publish playbook"], completed: 3)
        ]
    )
}

private struct AppStoreDemoListItemSpec {
    let title: String
    let notes: String
    let tags: [String]
    let dueDayOffset: Int?
    let dueHour: Int
    let isCompleted: Bool
}

private struct AppStoreDemoListSpec {
    let name: String
    let notes: String
    let colorHex: String
    let iconKey: String
    let items: [AppStoreDemoListItemSpec]

    static let all: [AppStoreDemoListSpec] = [
        .init(
            name: "Launch Day",
            notes: "Small but essential launch-day actions that sit outside the main project workflow.",
            colorHex: "#0A84FF",
            iconKey: "checklist",
            items: [
                .init(title: "Confirm status page banner", notes: "Prepare the launch notice before release begins.", tags: ["Launch"], dueDayOffset: 0, dueHour: 9, isCompleted: true),
                .init(title: "Queue customer announcement", notes: "Schedule the approved email for the launch window.", tags: ["Marketing", "Customer"], dueDayOffset: 0, dueHour: 12, isCompleted: false),
                .init(title: "Brief the support team", notes: "Share known issues, escalation owners, and reply guidance.", tags: ["Customer", "Launch"], dueDayOffset: 0, dueHour: 10, isCompleted: false),
                .init(title: "Post the release update", notes: "Publish the final update after production validation.", tags: ["Content", "Launch"], dueDayOffset: 1, dueHour: 11, isCompleted: false)
            ]
        ),
        .init(
            name: "Content Ideas",
            notes: "Promising stories and educational content to develop after launch.",
            colorHex: "#BF5AF2",
            iconKey: "lightbulb",
            items: [
                .init(title: "Behind the scenes of launch week", notes: "Share the decisions that made the release smoother.", tags: ["Content", "Launch"], dueDayOffset: 5, dueHour: 14, isCompleted: false),
                .init(title: "Customer workflow spotlight", notes: "Show how a small team plans work across devices.", tags: ["Content", "Customer"], dueDayOffset: 8, dueHour: 13, isCompleted: false),
                .init(title: "Keyboard shortcuts guide", notes: "Create a concise guide for productive Mac users.", tags: ["Content", "Design"], dueDayOffset: nil, dueHour: 12, isCompleted: false)
            ]
        )
    ]
}
#endif
