import SwiftUI

struct PersonalRequiredView: View {
    @Environment(\.ktPlatformContext) private var platform
    var feature: BillingFeatureGate
    var actionTitle: String = "View plans"
    var action: (() -> Void)?

    init(featureKey: String, actionTitle: String = "View plans", action: (() -> Void)? = nil) {
        self.feature = BillingFeatureGate(featureKey: featureKey)
        self.actionTitle = actionTitle
        self.action = action
    }

    init(feature: BillingFeatureGate, actionTitle: String = "View plans", action: (() -> Void)? = nil) {
        self.feature = feature
        self.actionTitle = actionTitle
        self.action = action
    }

    @Environment(BillingStore.self) private var billingStore

    @ViewBuilder
    var body: some View {
        if billingStore.managedPurchaseControlsVisible {
            gatedContent
        } else {
            Text("This feature is unavailable on this server.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var gatedContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: feature.systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.blue)
                    .frame(width: 36, height: 36)
                    .background(.blue.opacity(0.14), in: Circle())

                VStack(alignment: .leading, spacing: 4) {
                    Text(feature.title)
                        .font(.headline)
                    Text(feature.message)
                        .font(.subheadline)
                        .foregroundStyle(BillingSecondaryTextStyle())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let action {
                Button(action: action) {
                    Label(actionTitle, systemImage: "arrow.up.forward")
                        .font(.headline)
                        .frame(maxWidth: platform.isDesktop ? nil : .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(.separator.opacity(0.28), lineWidth: 1)
        }
    }
}
