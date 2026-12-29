import SwiftUI

/// Touch-only presentation. Refresh still uses the dashboard's existing owner.
struct TodayTouchHeader<Actions: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                stackedHeading
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        title.fixedSize()
                        Spacer(minLength: 12)
                        actions().fixedSize(horizontal: true, vertical: false)
                    }
                    stackedHeading
                }
            }
            Text("Due work, priority, and next actions.")
                .font(horizontalSizeClass == .compact ? .footnote : .subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, KTDesign.screenPadding)
        .padding(.top, horizontalSizeClass == .compact ? 6 : 10)
    }

    private var title: some View {
        Text("Today")
            .font(horizontalSizeClass == .compact ? .title.weight(.bold) : .largeTitle.weight(.bold))
            .accessibilityAddTraits(.isHeader)
    }

    private var stackedHeading: some View {
        VStack(alignment: .leading, spacing: 12) {
            title
            actions()
        }
    }
}

struct TodayRefreshButton: View {
    let isRefreshing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise").font(.headline)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .background(.regularMaterial, in: Circle())
        .disabled(isRefreshing)
        .accessibilityLabel("Refresh Today")
        .accessibilityValue(isRefreshing ? "Refreshing" : "")
        .accessibilityIdentifier("TodayHeaderRefresh")
        .help("Refresh Today")
    }
}

struct TodayTouchActions: View {
    let isRefreshing: Bool
    let canStartTask: Bool
    let refresh: () -> Void
    let startTask: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                TodayRefreshButton(isRefreshing: isRefreshing, action: refresh)
                KoraShortcutButton()
            }
            Button(action: startTask) {
                Label("Task", systemImage: "plus")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 104, minHeight: 44)
                    .foregroundStyle(.white)
                    .background(Color.accentColor, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(canStartTask ? 1 : 0.45)
            .disabled(!canStartTask)
            .accessibilityIdentifier("TodayHeaderNewTask")
        }
    }
}
