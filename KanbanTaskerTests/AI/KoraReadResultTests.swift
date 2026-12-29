import XCTest
@testable import KanbanTasker

@MainActor
final class KoraReadResultTests: XCTestCase {
    private let link = "/boards?workspaceId=42&taskId=61&boardId=7"

    func testOnlyExactBoundedInternalLinksAreAccepted() throws {
        let target = try XCTUnwrap(KoraTaskLink(link))
        XCTAssertEqual(target.workspaceId, 42)
        XCTAssertEqual(target.taskId, 61)
        XCTAssertEqual(target.boardId, 7)
        for invalid in [link + "\n", link + "&taskId=2", link + "#fragment", "https://other" + link,
                        "//other" + link, "/other", link.replacingOccurrences(of: "42", with: "0"),
                        link.replacingOccurrences(of: "61", with: "999999999999"),
                        link.replacingOccurrences(of: "61", with: "-1"),
                        link.replacingOccurrences(of: "61", with: "%36%31")] {
            XCTAssertNil(KoraTaskLink(invalid), invalid)
        }
    }

    func testSavedReadResultAppearsOnceAndMixedMutationStillHasItsCaption() throws {
        var action = try readAction()
        action.status = "APPLIED"
        XCTAssertTrue(KoraReadResult.isFinishedRead(action))
        XCTAssertEqual(KoraReadResult.content([action, action]), action.resultContent)
        var mutation = action
        mutation.name = "create_task"
        mutation.resultContent = "Created task."
        XCTAssertFalse(KoraReadResult.isFinishedRead(mutation))
        XCTAssertEqual(KoraReadResult.content([action, mutation]), action.resultContent)
        XCTAssertNil(KoraReadResult.content([]))
    }

    func testModelProseCannotInventANativeTaskLink() throws {
        let url = try XCTUnwrap(URL(string: link))
        var message = AiChatMessage(role: .assistant, content: "[Guessed task](\(link))")
        XCTAssertNil(KoraReadResult.taskLink(url, in: message))
        var action = try readAction()
        message.actions = [action]
        XCTAssertNotNil(KoraReadResult.taskLink(url, in: message))
        XCTAssertNil(KoraReadResult.taskLink(try XCTUnwrap(URL(string: link.replacingOccurrences(of: "61", with: "62"))), in: message))
        action.success = false
        message.actions = [action]
        XCTAssertNil(KoraReadResult.taskLink(url, in: message))
        action.success = true
        action.status = "pending"
        message.actions = [action]
        XCTAssertNil(KoraReadResult.taskLink(url, in: message))
        message.role = .user
        XCTAssertNil(KoraReadResult.taskLink(url, in: message))
    }

    func testFoundationMarkdownRetainsTheExactRelativeTaskDestination() throws {
        let markdown = try AttributedString(markdown: "- [A \\[task\\]](\(link)) — Board · Backlog")
        let urls = markdown.runs.compactMap { $0.link }
        XCTAssertEqual(urls.map(\.relativeString), [link])
        XCTAssertEqual(urls.compactMap { KoraTaskLink($0.relativeString) }.first?.taskId, 61)
    }

    func testKeyboardReferencesPreserveTitlesOrderAndDeduplicateStyledLinks() throws {
        var action = try readAction()
        let second = "/boards?workspaceId=42&taskId=62&boardId=7"
        action.resultContent = "- [**First** task](\(link))\n- [Second \\[task\\]](\(second))\n- [Repeated](\(link))"
        var message = AiChatMessage(role: .assistant, content: "Ignore this prose")
        message.actions = [action]
        let references = KoraReadResult.taskReferences(in: message)
        XCTAssertEqual(references.map(\.title), ["First task", "Second [task]"])
        XCTAssertEqual(references.map { $0.url.relativeString }, [link, second])
    }

    func testKeyboardReferencesRejectUntrustedMalformedAndExternalLinks() throws {
        var action = try readAction()
        action.resultContent = "[Good](\(link)) [External](https://example.com) [Bad](/boards?workspaceId=0&taskId=1&boardId=2)"
        var message = AiChatMessage(role: .assistant, content: "[Invented](\(link))")
        XCTAssertTrue(KoraReadResult.taskReferences(in: message).isEmpty)
        message.actions = [action]
        XCTAssertEqual(KoraReadResult.taskReferences(in: message).map(\.title), ["Good"])
        for status in ["pending", "failed"] {
            action.status = status
            message.actions = [action]
            XCTAssertTrue(KoraReadResult.taskReferences(in: message).isEmpty)
        }
        action.status = "applied"
        action.success = false
        message.actions = [action]
        XCTAssertTrue(KoraReadResult.taskReferences(in: message).isEmpty)
        action.success = true
        action.name = "list_boards"
        message.actions = [action]
        XCTAssertTrue(KoraReadResult.taskReferences(in: message).isEmpty)
        action.name = "search_tasks"
        message.actions = [action]
        message.role = .user
        XCTAssertTrue(KoraReadResult.taskReferences(in: message).isEmpty)
    }

    private func readAction() throws -> AiConversationAction {
        let json = #"{"id":1,"conversationMessageId":2,"name":"search_tasks","description":"Search","arguments":{},"status":"applied","resultContent":"Found 1 task.\n\n- [Check results](/boards?workspaceId=42&taskId=61&boardId=7)","success":true,"isAutoApplied":true,"createdAt":"2026-09-07T00:00:00Z"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AiConversationAction.self, from: Data(json.utf8))
    }
}
