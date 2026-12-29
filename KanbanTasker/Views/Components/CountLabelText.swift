import Foundation

/// Presentation only: never turns an unknown authoritative count into zero.
enum CountLabelText {
    static func tasks(_ count: Int?) -> String {
        count.map { label($0, singular: "task", plural: "tasks") } ?? "— tasks"
    }
    static func columns(_ count: Int?) -> String {
        count.map { label($0, singular: "column", plural: "columns") } ?? "— columns"
    }
    static func lists(_ count: Int) -> String { label(count, singular: "list", plural: "lists") }
    static func creditsUsed(_ count: Int) -> String {
        "\(label(count, singular: "credit", plural: "credits")) used"
    }
    static func boards(_ count: Int?) -> String {
        count.map { label($0, singular: "board", plural: "boards") } ?? "— boards"
    }
    static func workspaceContents(boards: Int, lists: Int) -> String {
        "\(self.boards(boards)) · \(self.lists(lists))"
    }

    private static func label(_ count: Int, singular: String, plural: String) -> String {
        "\(count.formatted()) \(count == 1 ? singular : plural)"
    }
}
