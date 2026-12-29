import SwiftUI

enum AICreditSummaryStyle {
    case compact
    case full
}

struct AICreditDisplayValues: Equatable {
    var remaining: Int
    var reserved: Int
    var used: Int
    var included: Int
    var includedTotal: Int
    var rolledOverIncluded: Int
    var totalIncluded: Int
    var purchased: Int
    var bonus: Int
    var other: Int
    var nextIncludedGrantAt: Date?
    var nextIncludedCreditExpiryAt: Date?
    var rolloverEnabled: Bool
    var aiEnabled: Bool
    var includedUsed: Int

    init(credits: BillingAiCredits, pendingReservedCredits: Int) {
        let pending = max(pendingReservedCredits, 0)
        remaining = max(credits.totalRemaining - pending, 0)
        reserved = max(credits.reserved, 0) + pending
        used = max(credits.used, 0)
        includedTotal = max(max(credits.currentPeriodIncludedGranted, credits.monthlyIncludedAmount), 0)
        included = max(credits.monthlyIncludedRemaining, 0)
        rolledOverIncluded = max(credits.rolledOverIncludedRemaining, 0)
        totalIncluded = max(max(credits.totalIncludedRemaining, included + rolledOverIncluded), 0)
        purchased = max(credits.purchasedRemaining, 0)
        bonus = max(credits.bonusRemaining, 0)
        other = max(credits.otherRemaining, 0)
        nextIncludedGrantAt = credits.nextIncludedGrantAt ?? credits.refreshesAt
        nextIncludedCreditExpiryAt = credits.nextIncludedCreditExpiryAt
        rolloverEnabled = credits.rolloverEnabled
        aiEnabled = credits.aiEnabled
        includedUsed = max(includedTotal - included, 0)
    }
}

/// Read-only balances remain available even where buying or using credits is not.
struct RegionalCreditSummary: View {
    @Environment(BillingStore.self) private var billing
    let style: AICreditSummaryStyle
    let presentation: AICreditSectionPresentation
    let displayAccess: BillingFeatureAccess

    var body: some View {
        let showsBalance = presentation.showsBalance(access: displayAccess,
            hasBalance: billing.aiCredits != nil || billing.usageSummary != nil)
        if showsBalance {
            AICreditSummaryView(style: style)
        }
        if let message = presentation.regionNotice(hasVisibleBalance: showsBalance) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("credit-pack-region-notice")
        }
    }
}

struct AICreditSummaryView: View {
    @Environment(BillingStore.self) private var billing
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var style: AICreditSummaryStyle = .full
    var pendingReservedCredits = 0
    var showTopUpAction = false
    var onBuyCredits: (() -> Void)?

    private var isCompact: Bool {
        style == .compact
    }

    private var metricColumns: [GridItem] {
        Array(repeating: GridItem(.flexible()), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2)
    }

    private var compactMetricLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
    }

    var body: some View {
        Group {
            if let aiCredits = billing.aiCredits {
                normalizedContent(aiCredits)
            } else if let summary = billing.usageSummary {
                usageSummaryContent(summary)
            } else if billing.configuration.mode == .storekitLocal {
                localContent
            } else if billing.isLoadingUsage {
                loadingContent
            } else {
                unavailableContent
            }
        }
    }

    private func normalizedContent(_ credits: BillingAiCredits) -> some View {
        let values = AICreditDisplayValues(credits: credits, pendingReservedCredits: pendingReservedCredits)

        return VStack(alignment: .leading, spacing: isCompact ? 10 : 14) {
            if isCompact {
                compactMetricLayout {
                    MetricPill(title: "Remaining", value: values.remaining, systemImage: "sparkles", tint: .blue)
                    MetricPill(title: "Reserved", value: values.reserved, systemImage: "clock", tint: .orange)
                }
            } else {
                VStack(spacing: 10) {
                    LazyVGrid(columns: metricColumns, spacing: 10) {
                        MetricPill(title: "Remaining", value: values.remaining, systemImage: "sparkles", tint: .blue)
                        MetricPill(title: "Reserved", value: values.reserved, systemImage: "clock", tint: .orange)
                    }

                    IncludedCreditBalanceCard(values: values)

                    LazyVGrid(columns: metricColumns, spacing: 10) {
                        MetricPill(title: "Used", value: values.used, systemImage: "chart.bar", tint: .purple)
                        MetricPill(title: "Purchased", value: values.purchased, systemImage: "plus.circle", tint: .orange)
                        MetricPill(title: "Bonus", value: values.bonus, systemImage: "gift", tint: .teal)
                        MetricPill(title: "Other", value: values.other, systemImage: "tray.full", tint: .indigo)
                    }
                }
            }

            if !isCompact {
                normalizedFootnote(values)
            }

            if showTopUpAction, let onBuyCredits {
                Button(action: onBuyCredits) {
                    Label("Buy AI credits", systemImage: "bolt.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func usageSummaryContent(_ summary: BillingUsageSummary) -> some View {
        VStack(alignment: .leading, spacing: isCompact ? 10 : 14) {
            if isCompact {
                compactMetricLayout {
                    MetricPill(title: "Remaining", value: max(summary.remaining - pendingReservedCredits, 0), systemImage: "sparkles", tint: .blue)
                    MetricPill(title: "Reserved", value: summary.reserved + pendingReservedCredits, systemImage: "clock", tint: .orange)
                }
            } else {
                LazyVGrid(columns: metricColumns, spacing: 10) {
                    MetricPill(title: "Remaining", value: max(summary.remaining - pendingReservedCredits, 0), systemImage: "sparkles", tint: .blue)
                    MetricPill(title: "Reserved", value: summary.reserved + pendingReservedCredits, systemImage: "clock", tint: .orange)
                    MetricPill(title: "Used", value: summary.used, systemImage: "chart.bar", tint: .purple)
                    MetricPill(
                        title: "Included",
                        value: BillingStore.includedAICreditDisplayAmount(
                            for: summary,
                            monthlyEntitlement: billing.monthlyIncludedAICredits
                        ),
                        systemImage: "calendar",
                        tint: .green
                    )
                    MetricPill(title: "Purchased", value: summary.breakdown?.purchasedTopUp.remainingAmount ?? 0, systemImage: "plus.circle", tint: .orange)
                    MetricPill(title: "Granted", value: summary.granted, systemImage: "tray.full", tint: .teal)
                }
            }

            if !isCompact {
                usageSummaryFootnote(summary)
            }

            if showTopUpAction, let onBuyCredits {
                Button(action: onBuyCredits) {
                    Label("Buy AI credits", systemImage: "bolt.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var localContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            MetricPill(title: "Local credits", value: billing.creditBalance ?? 0, systemImage: "sparkles", tint: .blue)
            Text("Local StoreKit mode uses test credits on this device only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var loadingContent: some View {
        HStack(spacing: 12) {
            ProgressView()
            VStack(alignment: .leading, spacing: 2) {
                Text("Loading AI credit balance")
                    .font(.subheadline.weight(.semibold))
                Text("Checking the Kanban billing ledger.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
    }

    private var unavailableContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .frame(width: 30, height: 30)
                    .background(.orange.opacity(0.12), in: Circle())

                VStack(alignment: .leading, spacing: 3) {
                    Text("Credit balance unavailable")
                        .font(.subheadline.weight(.semibold))
                    Text("Your credit total will appear after Kanban returns billing details.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            if let message = billing.usageSummaryErrorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if showTopUpAction, let onBuyCredits {
                Button(action: onBuyCredits) {
                    Label("Manage credits", systemImage: "bolt.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                .stroke(.orange.opacity(0.24), lineWidth: 1)
        }
    }

    private func normalizedFootnote(_ values: AICreditDisplayValues) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !values.aiEnabled, values.totalIncluded > 0 {
                Text(AppConfiguration.independent
                    ? "Saved included credits are unavailable while AI is disabled."
                    : "Saved included credits are available again when Personal is active.")
            } else if let nextGrantAt = values.nextIncludedGrantAt {
                Text("Next \(values.includedTotal.formatted()) credits on \(nextGrantAt.formatted(date: .abbreviated, time: .omitted)).")
            }
            if values.aiEnabled, values.rolloverEnabled {
                Text("Unused included credits roll over.")
            }
            if let expiry = values.nextIncludedCreditExpiryAt {
                Text("Next expiry of unused included credits: \(expiry.formatted(date: .abbreviated, time: .shortened)).")
            }
            if values.purchased > 0 {
                Text("Purchased top-up credits stay in your account until used.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func usageSummaryFootnote(_ summary: BillingUsageSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let periodEnd = summary.periodEnd {
                Text("Next included credits on \(periodEnd.formatted(date: .abbreviated, time: .omitted)).")
            } else {
                Text("Purchased top-up credits stay in your account until used.")
            }
            if let breakdown = summary.breakdown {
                let otherCredits = breakdown.promo.remainingAmount + breakdown.adminGrant.remainingAmount + breakdown.other.remainingAmount
                if otherCredits > 0 {
                    Text("Other grants: \(otherCredits) credits.")
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct IncludedCreditBalanceCard: View {
    var values: AICreditDisplayValues

    var body: some View {
        Group {
            if values.aiEnabled, values.includedTotal > 0 {
                ViewThatFits(in: .horizontal) {
                    wideContent
                    compactContent
                }
            } else {
                compactContent
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                .stroke(.separator.opacity(0.25), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var wideContent: some View {
        HStack(alignment: .center, spacing: 20) {
            summaryHeader
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 12)

            currentPeriodBreakdown
                .fixedSize(horizontal: true, vertical: false)

            Divider()
                .frame(height: 52)

            rolloverBreakdown
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var compactContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            summaryHeader

            if values.aiEnabled, values.includedTotal > 0 {
                Divider()

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        currentPeriodBreakdown
                            .fixedSize(horizontal: true, vertical: false)
                        Divider()
                        rolloverBreakdown
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        currentPeriodBreakdown
                        Divider()
                        rolloverBreakdown
                    }
                }
            }
        }
    }

    private var summaryHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "calendar")
                .font(.headline)
                .foregroundStyle(.green)
                .frame(width: 30, height: 30)
                .background(.green.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(values.aiEnabled ? "Included credits" : "Saved included credits")
                    .font(.subheadline.weight(.semibold))
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(values.totalIncluded.formatted())
                        .font(.title3.weight(.bold))
                        .monospacedDigit()
                    Text(values.aiEnabled ? "available" : "saved")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)
        }
    }

    private var currentPeriodBreakdown: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Current period")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("\(values.included.formatted()) remaining")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
            Text("of \(values.includedTotal.formatted()) included")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var rolloverBreakdown: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Rolled over")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(values.rolledOverIncluded.formatted())
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
            Text("from earlier periods")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var accessibilityLabel: String {
        guard values.aiEnabled else {
            return AppConfiguration.independent
                ? "\(values.totalIncluded) saved included credits, unavailable while AI is disabled"
                : "\(values.totalIncluded) saved included credits, available again when Personal is active"
        }
        return "\(values.totalIncluded) included credits available, \(values.included) of \(values.includedTotal) this period, \(values.rolledOverIncluded) rolled over"
    }
}
