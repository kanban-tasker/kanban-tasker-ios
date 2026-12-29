import SwiftUI

struct IndependentPlanDetails: View {
    let billing: BillingStore
    var showFeatures = false

    var body: some View {
        if let plan = billing.independentPlan {
            LabeledContent("Plan", value: plan.name)
            LabeledContent("Status", value: plan.status)
            if showFeatures {
                Section("Plan permissions") {
                    permission("Workspaces", key: "workspace_access")
                    permission("Attachments", key: "attachments.enabled")
                    permission("AI assistant", key: "ai_assistant")
                }
            }
        } else {
            Text("Plan details unavailable")
        }
    }

    private func permission(_ title: String, key: String) -> some View {
        let value = switch billing.plansDisplayAccess(for: key) {
        case .allowed: "Included"
        case .requiresPersonal: "Not included"
        case .checking: "Checking"
        case .unavailable: "Unavailable"
        }
        return LabeledContent(title, value: value)
    }
}

/// Opaque secondary text for dense billing captions. System secondary opacity
/// fell below contrast requirements on the light grouped Plans surfaces.
struct BillingSecondaryTextStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        if environment.colorSchemeContrast == .increased {
            return .primary
        }
        return Color(white: environment.colorScheme == .dark ? 0.72 : 0.32)
    }
}

enum BillingControlColors {
    // White headline text needs more contrast than the app's bright accent fill.
    static let filledBackground = Color(red: 0, green: 0.32, blue: 0.70)

    static func tint(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.35, green: 0.68, blue: 1) : filledBackground
    }
}

struct BillingPlanComparisonView: View {
    @Environment(BillingStore.self) private var billing
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 12) {
            planCard(
                title: "Free Cloud",
                subtitle: "Included for every account",
                icon: "cloud",
                rows: FreeCloudPlanPresentation.rows(overview: billing.overview),
                isCurrent: billing.plansDisplayPlan == .freeCloud
            )

            planCard(
                title: "Personal",
                subtitle: "For larger workspaces",
                icon: "sparkles",
                rows: [
                    "Unlimited workspaces, boards, tasks, and lists",
                    "25 GB attachment storage",
                    "Kora AI in supported regions",
                    "Import from Microsoft To Do (Beta)",
                    "250 AI credits per billing period",
                    "Unused AI credits roll over",
                    "Optional credit packs where Kora is available"
                ],
                isCurrent: billing.plansDisplayPlan == .personal
            )

            Text("Built independently. Supported by subscribers.\nChoosing Personal helps support ongoing development and improvements to Kanban Tasker.")
                .font(.footnote)
                .foregroundStyle(BillingSecondaryTextStyle())
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func planCard(title: String, subtitle: String, icon: String, rows: [String], isCurrent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon)
                    .font(.headline.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityHidden(true)
                    .foregroundStyle(icon == "sparkles" ? .blue : .secondary)
                    .frame(width: 34, height: 34)
                    .background((icon == "sparkles" ? Color.blue : Color.secondary).opacity(0.14), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(BillingSecondaryTextStyle())
                        .fixedSize(horizontal: false, vertical: true)
                    if isCurrent && dynamicTypeSize.isAccessibilitySize {
                        currentPlanBadge
                    }
                }
                Spacer(minLength: 0)
                if isCurrent && !dynamicTypeSize.isAccessibilitySize {
                    currentPlanBadge
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                ForEach(rows, id: \.self) { row in
                    Label(row, systemImage: "checkmark")
                        .font(.footnote)
                        .foregroundStyle(BillingSecondaryTextStyle())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(isCurrent ? Color.green.opacity(0.30) : Color.secondary.opacity(0.14), lineWidth: 1)
        }
    }

    private var currentPlanBadge: some View {
        Text("Current")
            .font(.caption.weight(.bold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.green.opacity(0.13), in: Capsule())
            .fixedSize()
    }
}

struct WorkspaceLimitNotice: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    private let gate = BillingFeatureGate(featureKey: "max_workspaces")

    var body: some View {
        BillingUnavailableNotice(title: gate.title, message: gate.message) {
            _ = await store.retryHostedWorkspaceAccess(
                billingIsEnabled: billing.isEnabled, force: true, retryWorkspaceLimit: true
            ) {
                await billing.refreshAccountBilling(forceRefresh: true)
                guard billing.overviewState == .current, billing.workspaceAccess == .allowed else { return .notAllowed }
                return .allowed(revision: billing.workspaceAccessRefreshRevision)
            }
        }
    }
}

struct BillingUnavailableNotice: View {
    var title = "Billing temporarily unavailable"
    let message: String
    var retry: () async -> Void
    @State private var isRetrying = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(title)
                    .font(.headline)
            }

            Text(message)
                .font(.footnote)
                .foregroundStyle(BillingSecondaryTextStyle())
                .fixedSize(horizontal: false, vertical: true)

            Button {
                Task {
                    isRetrying = true
                    defer { isRetrying = false }
                    await retry()
                }
            } label: {
                if isRetrying {
                    Label("Trying Again", systemImage: "hourglass")
                } else {
                    Label("Try Again", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isRetrying)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.orange.opacity(0.10),
            in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        }
    }
}

struct BillingAccessCheckingView: View {
    var message = "Checking your account access with Kanban."

    var body: some View {
        HStack(spacing: 12) {
            ProgressView()
            Text(message)
                .font(.footnote)
                .foregroundStyle(BillingSecondaryTextStyle())
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.ktSecondaryGroupedBackground,
            in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
        )
    }
}

enum BillingByteFormatter {
    static func string(fromByteCount bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(max(bytes, 0))
        var unitIndex = 0
        while value >= 1024, unitIndex < units.count - 1 {
            value /= 1024
            unitIndex += 1
        }

        if unitIndex == 0 {
            return "\(Int(value)) \(units[unitIndex])"
        }

        let roundedToTenth = (value * 10).rounded() / 10
        if roundedToTenth.rounded() == roundedToTenth {
            return "\(Int(roundedToTenth)) \(units[unitIndex])"
        }
        return String(format: "%.1f %@", roundedToTenth, units[unitIndex])
    }
}

struct AttachmentStorageUsageView: View {
    @Environment(BillingStore.self) private var billing

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Attachment storage", systemImage: "externaldrive")
                    .font(.headline)
                Spacer()
                if billing.attachmentsAccess == .allowed {
                    Text(storageSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(BillingSecondaryTextStyle())
                }
            }

            if billing.attachmentsAccess == .allowed, let usage = billing.storageUsage {
                let progress = clampedStorageProgress(usage)
                ProgressView(value: progress)
                    .tint(
                        AttachmentStorageProgressAppearance.showsFilledSegment(for: progress)
                            ? storageTint(usage)
                            : .clear
                    )
                    // The text below exposes exact usage, reservations and capacity.
                    // Do not make the decorative thin track a separate VoiceOver stop.
                    .accessibilityHidden(true)
                HStack(alignment: .top) {
                    Text(storageDetail(usage))
                    Spacer(minLength: 12)
                    if let availableBytes = usage.availableBytes {
                        Text("\(BillingByteFormatter.string(fromByteCount: availableBytes)) available")
                            .multilineTextAlignment(.trailing)
                    }
                }
                .font(.caption)
                .foregroundStyle(BillingSecondaryTextStyle())
            } else if billing.attachmentsAccess == .allowed {
                Text("Storage usage will appear after Kanban refreshes your attachment totals.")
                    .font(.footnote)
                    .foregroundStyle(BillingSecondaryTextStyle())
            } else if billing.attachmentsAccess == .requiresPersonal {
                Text(AppConfiguration.independent
                    ? "Attachment uploads are unavailable for this account."
                    : "Attachment uploads are included with the Personal plan.")
                    .font(.footnote)
                    .foregroundStyle(BillingSecondaryTextStyle())
            } else if billing.attachmentsAccess == .checking {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking attachment access.")
                }
                .font(.footnote)
                .foregroundStyle(BillingSecondaryTextStyle())
            } else {
                Label("Attachment storage is temporarily unavailable.", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
        .accessibilityElement(children: .combine)
        .padding(14)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.separator.opacity(0.20), lineWidth: 1)
        }
    }

    private var storageSummary: String {
        guard let usage = billing.storageUsage else { return "Checking" }
        if usage.limitBytes != nil {
            return "\(Int(clampedStorageProgress(usage) * 100))%"
        }
        return BillingByteFormatter.string(fromByteCount: usage.usedBytes + usage.reservedBytes)
    }

    private func storageDetail(_ usage: AttachmentStorageUsage) -> String {
        let used = BillingByteFormatter.string(fromByteCount: usage.usedBytes)
        let reserved = BillingByteFormatter.string(fromByteCount: usage.reservedBytes)
        if let limitBytes = usage.limitBytes {
            let limit = BillingByteFormatter.string(fromByteCount: limitBytes)
            return "\(used) used + \(reserved) reserved of \(limit)"
        }
        return "\(used) used + \(reserved) reserved"
    }

    private func clampedStorageProgress(_ usage: AttachmentStorageUsage) -> Double {
        if let percentUsed = usage.normalizedPercentUsedFraction {
            return percentUsed
        }
        guard let limitBytes = usage.limitBytes, limitBytes > 0 else { return 0 }
        let total = Double(usage.usedBytes + usage.reservedBytes)
        return min(max(total / Double(limitBytes), 0), 1)
    }

    private func storageTint(_ usage: AttachmentStorageUsage) -> Color {
        let progress = clampedStorageProgress(usage)
        if progress >= 0.95 { return .red }
        if progress >= 0.80 { return .orange }
        return .blue
    }
}

enum AttachmentStorageProgressAppearance {
    /// Linear progress controls draw a rounded accent cap at their leading edge
    /// on some Apple platforms even when their value is exactly zero. Preserve
    /// the native track, but suppress that filled segment until usage is real.
    nonisolated static func showsFilledSegment(for progress: Double) -> Bool {
        progress > 0
    }
}
