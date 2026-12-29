import SwiftUI

struct AppAnnouncementBannerView: View {
    var announcement: AppAnnouncement
    var dismiss: () -> Void
    var showDetails: () -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var tint: Color {
        announcement.normalizedSeverity.tint
    }

    private var isCompact: Bool {
        horizontalSizeClass == .compact
    }

    private var trimmedBody: String {
        announcement.body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var shouldShowPreview: Bool {
        trimmedBody.count > 220 || trimmedBody.components(separatedBy: .newlines).count > 4
    }

    private var actionLink: (text: String, url: URL)? {
        guard let actionText = announcement.actionText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !actionText.isEmpty,
              let url = announcement.actionURL else {
            return nil
        }
        return (actionText, url)
    }

    var body: some View {
        bannerLayout
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                    .stroke(.separator.opacity(0.28), lineWidth: 1)
            }
            .shadow(color: .black.opacity(isCompact ? 0.16 : 0.08), radius: 14, y: 8)
            .frame(maxWidth: isCompact ? .infinity : 640)
            .padding(.horizontal, KTDesign.screenPadding)
            .padding(.vertical, 8)
    }

    @ViewBuilder
    private var bannerLayout: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    AnnouncementSeverityIcon(severity: announcement.normalizedSeverity, size: 28, symbolSize: 15)
                    Spacer(minLength: 8)
                    dismissalControl
                }
                messageContent
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                AnnouncementSeverityIcon(severity: announcement.normalizedSeverity, size: 28, symbolSize: 15)
                messageContent
                Spacer(minLength: 8)
                dismissalControl
            }
        }
    }

    private var messageContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(announcement.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)

            Text(trimmedBody)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(shouldShowPreview ? 4 : nil)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                if shouldShowPreview {
                    Button(action: showDetails) {
                        Label("Read more", systemImage: "text.page")
                            .font(.footnote.weight(.semibold))
                            .ktMinimumInteractionTarget()
                    }
                    .buttonStyle(.borderless)
                }

                if let actionLink {
                    Button {
                        openURL(actionLink.url)
                    } label: {
                        Label(actionLink.text, systemImage: "arrow.up.forward")
                            .font(.footnote.weight(.semibold))
                            .ktMinimumInteractionTarget()
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var dismissalControl: some View {
        if announcement.dismissible {
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(.thinMaterial, in: Circle())
                    .ktMinimumInteractionTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss announcement")
            .help("Dismiss announcement")
        }
    }
}

struct AppAnnouncementDetailSheet: View {
    var announcement: AppAnnouncement
    var dismissAnnouncement: () -> Void

    @Environment(\.dismiss) private var closeSheet
    @Environment(\.openURL) private var openURL

    private var tint: Color {
        announcement.normalizedSeverity.tint
    }

    private var trimmedBody: String {
        announcement.body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var actionLink: (text: String, url: URL)? {
        guard let actionText = announcement.actionText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !actionText.isEmpty,
              let url = announcement.actionURL else {
            return nil
        }
        return (actionText, url)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .top, spacing: 12) {
                        AnnouncementSeverityIcon(severity: announcement.normalizedSeverity, size: 34, symbolSize: 18)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(announcement.title)
                                .font(.title3.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(severityLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(tint)
                        }
                    }

                    Text(trimmedBody)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let actionLink {
                        Button {
                            openURL(actionLink.url)
                        } label: {
                            Label(actionLink.text, systemImage: "arrow.up.forward")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if announcement.dismissible {
                        Button(role: .destructive) {
                            dismissAnnouncement()
                            closeSheet()
                        } label: {
                            Label("Dismiss announcement", systemImage: "xmark.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(KTDesign.screenPadding)
            }
            .background(Color.ktGroupedBackground.ignoresSafeArea())
            .navigationTitle("Announcement")
            .ktInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        closeSheet()
                    }
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                               minimumHeight: 300, idealHeight: 480, maximumHeight: 760)
    }

    private var severityLabel: String {
        switch announcement.normalizedSeverity {
        case .info:
            "Info"
        case .warning:
            "Warning"
        case .critical:
            "Critical"
        }
    }
}

private struct AnnouncementSeverityIcon: View {
    var severity: AppAnnouncementSeverity
    var size: CGFloat
    var symbolSize: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(severity.tint.opacity(0.14))
            Image(systemName: severity.iconName)
                .font(.system(size: symbolSize, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(severity.tint)
        }
        .frame(width: size, height: size)
    }
}

private extension AppAnnouncementSeverity {
    var tint: Color {
        switch self {
        case .info:
            .accentColor
        case .warning:
            .orange
        case .critical:
            .red
        }
    }

    var iconName: String {
        switch self {
        case .info:
            "info.circle.fill"
        case .warning:
            "exclamationmark.triangle.fill"
        case .critical:
            "exclamationmark.octagon.fill"
        }
    }
}
