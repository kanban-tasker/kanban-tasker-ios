import Foundation

enum KoraReadResult {
    static func isFinishedRead(_ action: AiConversationAction) -> Bool {
        ["search_tasks", "list_boards"].contains(action.name)
            && ["applied", "failed"].contains(action.status.lowercased())
            && !(action.resultContent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    static func content(_ actions: [AiConversationAction]) -> String? {
        var results: [String] = []
        for action in actions where isFinishedRead(action) {
            if let text = action.resultContent, !results.contains(text) { results.append(text) }
        }
        return results.isEmpty ? nil : results.joined(separator: "\n\n")
    }

    // Only the persisted successful tool result can supply a native task link.
    // A syntactically valid link in the model's ordinary prose is not evidence.
    static func taskLink(_ url: URL, in message: AiChatMessage) -> KoraTaskLink? {
        guard message.role == .assistant, let target = KoraTaskLink(url.relativeString) else { return nil }
        let destination = "](\(url.relativeString))"
        return message.actions.contains {
            $0.name == "search_tasks" && $0.status.lowercased() == "applied"
                && $0.success == true && ($0.resultContent?.contains(destination) ?? false)
        } ? target : nil
    }

    /// Keyboard actions mirror rendered links, but never grant trust to model prose.
    /// Coalesce differently styled runs of one label and repeated destinations.
    static func taskReferences(in message: AiChatMessage) -> [KoraTaskReference] {
        guard message.role == .assistant,
              let content = content(message.actions),
              let markdown = try? AttributedString(markdown: content) else { return [] }
        var references: [KoraTaskReference] = []
        var seen = Set<URL>()
        var pendingURL: URL?
        var pendingTitle = ""
        func flush() {
            if let url = pendingURL, taskLink(url, in: message) != nil, seen.insert(url).inserted {
                let title = pendingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                references.append(KoraTaskReference(url: url, title: title.isEmpty ? "Task" : title))
            }
            pendingURL = nil
            pendingTitle = ""
        }
        for run in markdown.runs {
            if run.link != pendingURL { flush() }
            pendingURL = run.link
            if run.link != nil { pendingTitle += String(markdown[run.range].characters) }
        }
        flush()
        return references
    }
}

nonisolated struct KoraTaskReference: Equatable, Identifiable, Sendable {
    let url: URL
    let title: String
    var id: URL { url }
}

nonisolated struct KoraTaskLink: Equatable, Sendable {
    let workspaceId: Int
    let taskId: Int
    // This is a historical hint only; the freshly fetched task owns its current board.
    let boardId: Int

    init?(_ value: String) {
        let prefix = "/boards?workspaceId="
        guard value.hasPrefix(prefix) else { return nil }
        let fields = value.dropFirst(prefix.count).components(separatedBy: "&")
        guard fields.count == 3, fields[1].hasPrefix("taskId="), fields[2].hasPrefix("boardId=") else { return nil }
        let rawIDs = [fields[0], String(fields[1].dropFirst(7)), String(fields[2].dropFirst(8))]
        let ids = rawIDs.compactMap { text -> Int? in
            guard !text.isEmpty, text.first != "0", text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let id = Int(text), id <= Int(Int32.max) else { return nil }
            return id
        }
        guard ids.count == 3 else { return nil }
        workspaceId = ids[0]
        taskId = ids[1]
        boardId = ids[2]
    }
}
