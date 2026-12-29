import SwiftUI

/// Keeps column names readable without shrinking the existing action targets.
/// Ordering, persistence and confirmation remain owned by ColumnManagerSheet.
struct ColumnManagementRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var column: KanbanColumn
    var editsDisabled: Bool
    var moveUpDisabled: Bool
    var moveDownDisabled: Bool
    var edit: () -> Void
    var moveUp: () -> Void
    var moveDown: () -> Void
    var delete: () -> Void

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            stackedRow
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    heading.frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                    actions
                }
                stackedRow
            }
        }
    }

    private var stackedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading.frame(maxWidth: .infinity, alignment: .leading)
            actions.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(column.columnName)
                .fixedSize(horizontal: false, vertical: true)
            Text(column.maxTaskLimit > 0 ? "Max \(column.maxTaskLimit)" : "No task limit")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            ColumnActionButton(systemName: "pencil", isDisabled: editsDisabled,
                accessibilityLabel: "Edit \(column.columnName)", action: edit)
            ColumnActionButton(systemName: "arrow.up", isDisabled: moveUpDisabled,
                accessibilityLabel: "Move \(column.columnName) up", action: moveUp)
            ColumnActionButton(systemName: "arrow.down", isDisabled: moveDownDisabled,
                accessibilityLabel: "Move \(column.columnName) down", action: moveDown)
            ColumnActionButton(systemName: "trash", tint: .red, isDisabled: editsDisabled,
                accessibilityLabel: "Delete \(column.columnName)", action: delete)
        }
        .fixedSize()
    }
}

private struct ColumnActionButton: View {
    var systemName: String
    var tint: Color = .accentColor
    var isDisabled = false
    var accessibilityLabel: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isDisabled ? Color.secondary.opacity(0.35) : tint)
        .disabled(isDisabled)
        .accessibilityLabel(accessibilityLabel)
        .help(accessibilityLabel)
    }
}
