import Foundation

extension KanbanAPIClient {
    func getScheduleTask(_ taskID: Int, workspaceID: Int) async throws -> KanbanTask {
        guard taskID > 0, workspaceID > 0 else { throw APIError.requestFailed(400, "This scheduled task is unavailable.") }
        var task: KanbanTask = try await readOwnedResponse("api/v1/workspaces/\(workspaceID)/tasks/\(taskID)/metadata",
                                                          query: [], requiredCapabilities: ["task-metadata"])
        guard task.id == taskID, task.boardId > 0, task.description != nil,
              task.workspaceId == nil || task.workspaceId == workspaceID else {
            throw APIError.requestFailed(502, "This scheduled task could not be opened.")
        }
        // The authorized route owns workspace identity; scalar metadata deliberately has no child collection.
        task.workspaceId = workspaceID
        return task
    }

    func getSchedulePage(_ query: SchedulerPageQuery, page: BoardPageRequest,
                         projectionID: UUID?, collectionVersion: String?) async throws -> SchedulerPageRead {
        guard page.pageSize <= 50, (page.anchorID == nil && page.beforeID == nil) || projectionID != nil,
              (page.anchorID == nil && page.beforeID == nil) || collectionVersion?.isEmpty == false else {
            throw APIError.requestFailed(400, "This schedule position is unavailable.")
        }
        var parameters = query.parameters() + (try page.query(anchorName: "anchorOccurrenceOrdinal", beforeName: "beforeOccurrenceOrdinal"))
        if let projectionID { parameters.append(URLQueryItem(name: "projectionId", value: projectionID.uuidString.lowercased())) }
        if let collectionVersion { parameters.append(URLQueryItem(name: "collectionVersion", value: collectionVersion)) }
        let read: SchedulerPageRead = try await readOwnedResponse("api/v1/agenda/schedule", query: parameters,
            requiredCapabilities: ["schedule", "schedule-occurrence-ordinals", "schedule-occurrence-anchors", "schedule-occurrence-before-anchors", "schedule-days"],
            responseDecoder: { data, response in
                let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601WithFallback
                if (response as? HTTPURLResponse)?.statusCode == 202 {
                    let status = try decoder.decode(SchedulerPreparation.self, from: data)
                    try self.validateSchedulePreparation(status, requested: projectionID, allowed: ["queued", "processing"])
                    let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                    return .preparing(status, retryAfter: self.scheduleRetryAfter(header))
                }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw APIError.requestFailed(502, "The schedule response is unavailable.")
                }
                let result = try decoder.decode(SchedulerOccurrencePage.self, from: data)
                try self.validateSchedulePage(result, query: query, request: page,
                                              projectionID: projectionID, version: collectionVersion)
                return .ready(result)
            })
        return read
    }

    func getScheduleProjectionStatus(_ projectionID: UUID) async throws -> SchedulerPreparation {
        let result: SchedulerPreparation = try await readOwnedResponse(
            "api/v1/agenda/schedule/projections/\(projectionID.uuidString.lowercased())", query: [], requiredCapabilities: ["schedule"],
            responseDecoder: { data, response in
                let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601WithFallback
                var status = try decoder.decode(SchedulerPreparation.self, from: data)
                if let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After") {
                    status.retryAfter = self.scheduleRetryAfter(header)
                }
                return status
            })
        try validateSchedulePreparation(result, requested: projectionID, allowed: ["queued", "processing", "ready", "failed"])
        return result
    }

    func getScheduleDays(_ query: SchedulerPageQuery, projectionID: UUID) async throws -> SchedulerDaysSummary {
        let result: SchedulerDaysSummary = try await readOwnedResponse(
            "api/v1/agenda/schedule/projections/\(projectionID.uuidString.lowercased())/days",
            query: [URLQueryItem(name: "fromDate", value: query.fromDate), URLQueryItem(name: "toDate", value: query.toDate),
                    URLQueryItem(name: "timeZoneId", value: query.timeZoneID)], requiredCapabilities: ["schedule-days"])
        guard result.projectionId == projectionID, !result.collectionVersion.isEmpty, result.days.count <= 31,
              Set(result.days.map(\.date)).count == result.days.count,
              // The authoritative summary includes empty days in the prepared
              // range. Zero is valid; a negative count is never publishable.
              result.days.allSatisfy({ CalendarPageQuery.isDayKey($0.date) && $0.date >= query.fromDate && $0.date < query.toDate && $0.totalCount >= 0 }) else {
            throw APIError.requestFailed(502, "Schedule day counts are unavailable.")
        }
        return result
    }

    private func validateSchedulePreparation(_ status: SchedulerPreparation, requested: UUID?, allowed: Set<String>) throws {
        guard status.projectionId != UUID(uuidString: "00000000-0000-0000-0000-000000000000"),
              requested.map({ $0 == status.projectionId }) ?? true, allowed.contains(status.status),
              status.processedTaskCount >= 0, status.occurrenceCount >= 0, status.expiresAt > Date() else {
            throw APIError.requestFailed(502, "Schedule preparation is unavailable.")
        }
    }

    private func validateSchedulePage(_ result: SchedulerOccurrencePage, query: SchedulerPageQuery,
                                      request: BoardPageRequest, projectionID: UUID?, version: String?) throws {
        guard result.projectionId != UUID(uuidString: "00000000-0000-0000-0000-000000000000"),
              projectionID.map({ $0 == result.projectionId }) ?? true,
              version.map({ $0 == result.collectionVersion }) ?? true, !result.collectionVersion.isEmpty,
              result.items.count <= request.pageSize, Set(result.items.map(\.id)).count == result.items.count,
              result.items.allSatisfy({ item in
                  item.id > 0 && !item.occurrenceID.isEmpty && item.sourceType == "Task" && item.taskId > 0 && item.boardId > 0
                      && item.workspaceId > 0 && (query.scope != .current || item.workspaceId == query.workspaceID)
                      && ["Start", "Due", "WorkBlock"].contains(item.kind) && item.endsAt > item.startsAt
                      && item.startsAt < query.to && item.endsAt > query.from && !item.isArchived
                      && item.recurrenceInterval > 0
              }), result.nextCursor.map({ !$0.isEmpty && $0 != request.cursor }) ?? true,
              !result.items.isEmpty || result.nextCursor == nil,
              request.cursor != nil || result.totalCount.map({ $0 >= result.items.count }) == true,
              (request.anchorID == nil && request.beforeID == nil) || result.isAnchoredWindow == true,
              request.cursor != nil || request.anchorID == nil || result.items.first?.id == request.anchorID,
              request.beforeID == nil || !result.items.contains(where: { $0.id == request.beforeID }) else {
            throw APIError.requestFailed(502, "The schedule window is unavailable.")
        }
    }

    private func scheduleRetryAfter(_ header: String?) -> TimeInterval {
        if let header, let seconds = Double(header), seconds.isFinite, seconds >= 0 { return max(1, seconds) }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        if let header, let date = formatter.date(from: header) { return max(1, date.timeIntervalSinceNow) }
        return 2
    }
}
