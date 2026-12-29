import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum SendFeedbackContentStyle: Equatable, Sendable {
    case nativeForm
    case desktopStackedScroll
}

struct SendFeedbackSheetBounds: Equatable, Sendable {
    let minimumWidth: CGFloat
    let idealWidth: CGFloat
    let maximumWidth: CGFloat
    let minimumHeight: CGFloat
    let idealHeight: CGFloat
    let maximumHeight: CGFloat
}

struct SendFeedbackLayoutPolicy: Equatable, Sendable {
    let contentStyle: SendFeedbackContentStyle
    let sheetBounds: SendFeedbackSheetBounds?
    let contentMaximumWidth: CGFloat?
    let horizontalPadding: CGFloat
    let sectionSpacing: CGFloat
    let editorMinimumHeight: CGFloat
    let editorMaximumHeight: CGFloat?

    func showsFormTitle(at textSize: DynamicTypeSize) -> Bool {
        contentStyle == .nativeForm && textSize.isAccessibilitySize
    }

    static func resolve(for platform: KTPlatformContext) -> SendFeedbackLayoutPolicy {
        guard platform.isDesktop else {
            return SendFeedbackLayoutPolicy(
                contentStyle: .nativeForm,
                sheetBounds: nil,
                contentMaximumWidth: nil,
                horizontalPadding: 0,
                sectionSpacing: 0,
                editorMinimumHeight: 150,
                editorMaximumHeight: nil
            )
        }

        return SendFeedbackLayoutPolicy(
            contentStyle: .desktopStackedScroll,
            sheetBounds: SendFeedbackSheetBounds(
                minimumWidth: 620,
                idealWidth: 720,
                maximumWidth: 820,
                minimumHeight: 600,
                idealHeight: 720,
                maximumHeight: 820
            ),
            contentMaximumWidth: 680,
            horizontalPadding: 24,
            sectionSpacing: 16,
            editorMinimumHeight: 180,
            editorMaximumHeight: 180
        )
    }
}

struct SendFeedbackSheet: View {
    @Environment(BillingStore.self) private var billing
    private let maxMessageLength = 8_000

    var api: any KanbanAPIProviding
    var workspaceId: Int?
    var accountEmail: String
    var onSent: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.ktPlatformContext) private var platform
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var category: UserFeedbackCategory = .bug
    @State private var message = ""
    @State private var canContact = true
    @State private var isPhotoPickerPresented = false
    @State private var isFileImporterPresented = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var submissionTask: Task<Void, Never>?
    @State private var isSubmitting = false
    @State private var coordinator: FeedbackSubmissionCoordinator
    @State private var messageEditorWindowFrame = CGRect.null
    @FocusState private var isMessageFocused: Bool

    init(
        api: any KanbanAPIProviding,
        workspaceId: Int?,
        accountEmail: String,
        onSent: @escaping () -> Void
    ) {
        self.api = api
        self.workspaceId = workspaceId
        self.accountEmail = accountEmail
        self.onSent = onSent
        _coordinator = State(initialValue: FeedbackSubmissionCoordinator(api: api))
    }

    private var isWorking: Bool { isSubmitting || coordinator.phase.isWorking }
    private var layoutPolicy: SendFeedbackLayoutPolicy {
        SendFeedbackLayoutPolicy.resolve(for: platform)
    }

    private var showsFormTitle: Bool {
        layoutPolicy.showsFormTitle(at: dynamicTypeSize)
    }

    var body: some View {
        NavigationStack {
            feedbackContent
                .navigationTitle(showsFormTitle ? "" : "Send feedback")
                #if os(iOS)
                .navigationBarTitleDisplayMode(showsFormTitle ? .inline : .automatic)
                .scrollDismissesKeyboard(.interactively)
                .background(feedbackKeyboardDismissInstaller)
                #endif
                .interactiveDismissDisabled(isWorking)
                .toolbar { feedbackToolbar }
                .photosPicker(
                    isPresented: $isPhotoPickerPresented,
                    selection: $selectedPhotoItems,
                    maxSelectionCount: max(1, coordinator.remainingSlots),
                    matching: .images,
                    preferredItemEncoding: .compatible
                )
                .fileImporter(
                    isPresented: $isFileImporterPresented,
                    allowedContentTypes: [.png, .jpeg, .webP],
                    allowsMultipleSelection: true,
                    onCompletion: handleFileImport
                )
                .task {
                    await coordinator.loadConfig()
                }
                .onChange(of: selectedPhotoItems) { _, items in
                    guard !items.isEmpty else { return }
                    Task { await importPhotos(items) }
                }
                .onChange(of: category) { _, _ in coordinator.payloadDidChange() }
                .onChange(of: message) { _, _ in coordinator.payloadDidChange() }
                .onChange(of: canContact) { _, _ in coordinator.payloadDidChange() }
                .onDisappear {
                    submissionTask?.cancel()
                    Task { await coordinator.cleanup() }
                }
        }
        .ktAdaptiveSheetSizing(
            minimumWidth: layoutPolicy.sheetBounds?.minimumWidth ?? 520,
            idealWidth: layoutPolicy.sheetBounds?.idealWidth ?? 680,
            maximumWidth: layoutPolicy.sheetBounds?.maximumWidth ?? 900,
            minimumHeight: layoutPolicy.sheetBounds?.minimumHeight ?? 520,
            idealHeight: layoutPolicy.sheetBounds?.idealHeight ?? 740,
            maximumHeight: layoutPolicy.sheetBounds?.maximumHeight ?? 1_000
        )
    }

    @ViewBuilder
    private var feedbackContent: some View {
        switch layoutPolicy.contentStyle {
        case .nativeForm:
            nativeFeedbackForm
        case .desktopStackedScroll:
            desktopFeedbackContent
        }
    }

    private var nativeFeedbackForm: some View {
        Form {
            introductionSection
                .disabled(isWorking)
            feedbackSection
                .disabled(isWorking)
            screenshotSection
                .disabled(isWorking)
            followUpSection
                .disabled(isWorking)

            if coordinator.phase.statusText != nil {
                Section {
                    submissionStatusContent
                }
            }

            if coordinator.errorMessage != nil {
                Section {
                    submissionErrorContent
                }
            }
        }
    }

    private var desktopFeedbackContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: layoutPolicy.sectionSpacing) {
                KTDesktopSectionSurface {
                    introductionContent
                }
                .disabled(isWorking)

                KTDesktopSectionSurface {
                    desktopSectionTitle("Feedback")
                    desktopFeedbackFields
                }
                .disabled(isWorking)

                KTDesktopSectionSurface {
                    desktopSectionTitle("Screenshots (optional)")
                    screenshotContent
                    screenshotFooter
                }
                .disabled(isWorking)

                KTDesktopSectionSurface {
                    desktopSectionTitle("Follow-up")
                    followUpContent
                }
                .disabled(isWorking)

                if coordinator.phase.statusText != nil {
                    KTDesktopSectionSurface {
                        submissionStatusContent
                    }
                }

                if coordinator.errorMessage != nil {
                    KTDesktopSectionSurface {
                        submissionErrorContent
                    }
                }
            }
            .frame(maxWidth: layoutPolicy.contentMaximumWidth, alignment: .leading)
            .padding(.horizontal, layoutPolicy.horizontalPadding)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(Color.ktGroupedBackground.ignoresSafeArea())
    }

    private var introductionSection: some View {
        Section {
            introductionContent
        } header: {
            if showsFormTitle {
                Text("Send feedback")
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                    .textCase(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    @ViewBuilder
    private var introductionContent: some View {
        Text("Tell us what happened or what would make Kanban Tasker better.")
            .foregroundStyle(.secondary)
        Text("Only screenshots you choose are uploaded. Logs, task content, other attachments, tokens, and secrets are not attached.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private var feedbackSection: some View {
        Section("Feedback") {
            nativeFeedbackFields
        }
    }

    @ViewBuilder
    private var nativeFeedbackFields: some View {
        Picker("Category", selection: $category) {
            categoryOptions
        }

        feedbackEditor
        messageCharacterCount
    }

    @ViewBuilder
    private var desktopFeedbackFields: some View {
        LabeledContent("Category") {
            Picker("", selection: $category) {
                categoryOptions
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(minWidth: 180)
        }

        VStack(alignment: .leading, spacing: 8) {
            Text("Message")
                .font(.subheadline.weight(.medium))
            feedbackEditor
            messageCharacterCount
        }
    }

    @ViewBuilder
    private var categoryOptions: some View {
        ForEach(UserFeedbackCategory.allCases) { category in
            Text(category.label(commerceVisible: billing.commerceVisible)).tag(category)
        }
    }

    private var messageCharacterCount: some View {
        HStack {
            Spacer()
            Text("\(message.count.formatted()) / \(maxMessageLength.formatted())")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(message.count > maxMessageLength ? .red : .secondary)
        }
    }

    private var screenshotSection: some View {
        Section {
            screenshotContent
        } header: {
            Text("Screenshots (optional)")
        } footer: {
            screenshotFooter
        }
    }

    @ViewBuilder
    private var screenshotContent: some View {
        if coordinator.isLoadingConfig && !coordinator.didLoadConfig {
            HStack(spacing: 10) {
                ProgressView()
                Text("Checking screenshot availability…")
                    .foregroundStyle(.secondary)
            }
        } else if coordinator.config.supportsUploads {
            ForEach(Array(coordinator.screenshots.enumerated()), id: \.element.id) { index, screenshot in
                FeedbackScreenshotRow(
                    draft: screenshot,
                    position: index + 1,
                    canMoveEarlier: index > 0,
                    canMoveLater: index < coordinator.screenshots.count - 1,
                    onMoveEarlier: { coordinator.moveScreenshot(screenshot.id, by: -1) },
                    onMoveLater: { coordinator.moveScreenshot(screenshot.id, by: 1) },
                    onRemove: { coordinator.removeScreenshot(screenshot.id) }
                )
            }

            if coordinator.canAddScreenshots {
                Menu {
                    Button {
                        isPhotoPickerPresented = true
                    } label: {
                        Label("Photo Library", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        isFileImporterPresented = true
                    } label: {
                        Label("Choose Files", systemImage: "folder")
                    }
                } label: {
                    Label("Add screenshots", systemImage: "plus.circle")
                }
                .accessibilityHint("Choose images from Photos or Files")
            }

            HStack {
                Text("\(coordinator.screenshots.count) of \(coordinator.config.effectiveMaxImages)")
                Spacer()
                Text(Self.fileSize(coordinator.totalSizeBytes))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
            Label("Screenshot uploads are unavailable right now. You can still send text-only feedback.", systemImage: "photo.badge.exclamationmark")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var screenshotFooter: some View {
        if coordinator.config.supportsUploads {
            if layoutPolicy.contentStyle == .desktopStackedScroll {
                screenshotFooterText
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                screenshotFooterText
            }
        }
    }

    private var screenshotFooterText: Text {
        Text("PNG, JPEG, or WebP. Up to \(coordinator.config.effectiveMaxImages) images, \(Self.fileSize(coordinator.config.effectiveMaxImageSizeBytes)) each.")
    }

    private var followUpSection: some View {
        Section {
            followUpContent
        } header: {
            Text("Follow-up")
        }
    }

    @ViewBuilder
    private var followUpContent: some View {
        if AppConfiguration.independent {
            Toggle("My server operator may contact me about this feedback.", isOn: $canContact)
        } else {
            Toggle("Kanban Tasker may contact me about this feedback.", isOn: $canContact)
        }

        Text(contactCopy)
            .font(.footnote)
            .foregroundStyle(.secondary)

        if let supportURL = ManagedServiceLinks.current?.feedback {
            Button {
                openURL(supportURL)
            } label: {
                Label("Email support", systemImage: "envelope")
            }
        } else if let url = OperatorServiceLinks.current.support {
            Link("Contact support", destination: url)
        }
    }

    private func desktopSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var submissionStatusContent: some View {
        if let statusText = coordinator.phase.statusText {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(statusText)
                        .font(.subheadline.weight(.medium))
                }
                if case .uploading(_, _, let progress) = coordinator.phase {
                    ProgressView(value: progress)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var submissionErrorContent: some View {
        if let errorMessage = coordinator.errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.orange)
        }
    }

    @ToolbarContentBuilder
    private var feedbackToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(isWorking ? "Cancel Upload" : "Cancel") {
                dismissFeedbackKeyboard()
                if isWorking {
                    cancelSubmission()
                } else {
                    dismiss()
                }
            }
        }

        ToolbarItem(placement: .confirmationAction) {
            Button(isWorking ? "Sending…" : "Send") {
                startSubmission()
            }
            .disabled(isWorking || !FeedbackClientMetadata.validate(message: message, maxLength: maxMessageLength).isValid)
        }

        #if os(iOS)
        ToolbarItemGroup(placement: .keyboard) {
            Spacer()
            Button("Done") {
                dismissFeedbackKeyboard()
            }
        }
        #endif
    }

    @ViewBuilder
    private var feedbackEditor: some View {
        switch layoutPolicy.contentStyle {
        case .nativeForm:
            nativeFeedbackEditor
        case .desktopStackedScroll:
            desktopFeedbackEditor
        }
    }

    private var nativeFeedbackEditor: some View {
        ZStack(alignment: .topLeading) {
            if message.isEmpty {
                Text("Describe the issue or idea")
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                    .padding(.horizontal, 4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            TextEditor(text: $message)
                .accessibilityLabel("Feedback message")
                .focused($isMessageFocused)
                .feedbackTextInputBehavior()
                .scrollContentBackground(.hidden)
                .background(messageEditorFrameReporter)
        }
        .frame(
            minHeight: layoutPolicy.editorMinimumHeight,
            maxHeight: layoutPolicy.editorMaximumHeight
        )
    }

    private var desktopFeedbackEditor: some View {
        TextField(
            "Feedback message",
            text: $message,
            prompt: Text("Describe the issue or idea"),
            axis: .vertical
        )
        .focused($isMessageFocused)
        .lineLimit(8, reservesSpace: true)
        .frame(
            minHeight: max(0, layoutPolicy.editorMinimumHeight - 16),
            maxHeight: layoutPolicy.editorMaximumHeight.map { max(0, $0 - 16) },
            alignment: .topLeading
        )
        .ktDesktopInputSurface(isFocused: isMessageFocused)
        .accessibilityLabel("Feedback message")
    }

    private var contactCopy: String {
        if canContact {
            let email = accountEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            if !email.isEmpty {
                return "If we follow up, we will use \(email)."
            }
            return "If we follow up, we will use your Kanban account email."
        }
        return "We will not reply directly, but your account stays attached for support and abuse-prevention context."
    }

    @ViewBuilder
    private var feedbackKeyboardDismissInstaller: some View {
        #if os(iOS)
        FeedbackKeyboardDismissInstaller(
            isEnabled: isMessageFocused,
            protectedFrame: messageEditorWindowFrame
        ) {
            dismissFeedbackKeyboard()
        }
        #else
        EmptyView()
        #endif
    }

    @ViewBuilder
    private var messageEditorFrameReporter: some View {
        #if os(iOS)
        FeedbackMessageEditorFrameReporter { frame in
            messageEditorWindowFrame = frame
        }
        #else
        EmptyView()
        #endif
    }

    private func dismissFeedbackKeyboard() {
        isMessageFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func importPhotos(_ items: [PhotosPickerItem]) async {
        defer { selectedPhotoItems = [] }
        for item in items.prefix(coordinator.remainingSlots) {
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                coordinator.errorMessage = "One of the selected screenshots could not be loaded."
                continue
            }
            await coordinator.addPhotoData(data, suggestedFileName: "Screenshot-\(coordinator.screenshots.count + 1)")
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task { await coordinator.addFiles(urls) }
        case .failure(let error):
            coordinator.errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    private func startSubmission() {
        dismissFeedbackKeyboard()
        coordinator.errorMessage = nil

        let validation = FeedbackClientMetadata.validate(message: message, maxLength: maxMessageLength)
        guard validation.isValid else {
            coordinator.errorMessage = validation.message
            return
        }

        let request = SubmitUserFeedbackRequest(
            category: category.rawValue,
            message: message.trimmingCharacters(in: .whitespacesAndNewlines),
            canContact: canContact,
            workspaceId: workspaceId,
            clientKind: FeedbackClientMetadata.clientKind,
            appVersion: AppVersionInfo.currentDisplayValue,
            pageOrView: "settings",
            osOrBrowser: FeedbackClientMetadata.osOrBrowser
        )

        isSubmitting = true
        submissionTask = Task {
            defer { submissionTask = nil }
            do {
                _ = try await coordinator.submit(baseRequest: request)
                guard !Task.isCancelled else {
                    isSubmitting = false
                    return
                }
                onSent()
                dismiss()
            } catch is CancellationError {
                // The explicit cancel action keeps the draft in this sheet.
                isSubmitting = false
            } catch {
                // The coordinator preserves the draft and provides customer-safe copy.
                isSubmitting = false
            }
        }
    }

    private func cancelSubmission() {
        submissionTask?.cancel()
        submissionTask = nil
        isSubmitting = false
        Task { await coordinator.cancelActiveSubmission() }
    }

    private static func fileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct FeedbackScreenshotRow: View {
    var draft: FeedbackScreenshotDraft
    var position: Int
    var canMoveEarlier: Bool
    var canMoveLater: Bool
    var onMoveEarlier: () -> Void
    var onMoveLater: () -> Void
    var onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            preview
                .frame(width: 58, height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(.separator.opacity(0.7), lineWidth: 0.5)
                }

            VStack(alignment: .leading, spacing: 3) {
                Text(draft.fileName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Text("Screenshot \(position) · \(ByteCountFormatter.string(fromByteCount: draft.sizeBytes, countStyle: .file))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Menu {
                Button(action: onMoveEarlier) {
                    Label("Move Earlier", systemImage: "arrow.up")
                }
                .disabled(!canMoveEarlier)
                Button(action: onMoveLater) {
                    Label("Move Later", systemImage: "arrow.down")
                }
                .disabled(!canMoveLater)
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Reorder \(draft.fileName)")

            Button(role: .destructive, action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Remove \(draft.fileName)")
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var preview: some View {
        if let data = draft.previewData {
            #if os(iOS)
            if let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
            #elseif os(macOS)
            if let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
            #endif
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            Image(systemName: "photo")
                .foregroundStyle(.secondary)
        }
    }
}

enum FeedbackClientMetadata {
    static var clientKind: String {
        #if os(iOS)
        return "ios"
        #elseif os(macOS)
        return "macos"
        #else
        return "swiftui"
        #endif
    }

    static var osOrBrowser: String {
        ProcessInfo.processInfo.operatingSystemVersionString.truncated(to: 500)
    }

    static func workspaceId(_ workspaceId: Int) -> Int? {
        workspaceId > 0 ? workspaceId : nil
    }

    static func validate(message: String, maxLength: Int = 8_000) -> (isValid: Bool, message: String?) {
        if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (false, "Write a short message before sending feedback.")
        }

        if message.count > maxLength {
            return (false, "Feedback must be \(maxLength.formatted()) characters or fewer.")
        }

        return (true, nil)
    }
}

private extension String {
    func truncated(to maxLength: Int) -> String {
        guard count > maxLength else { return self }
        return String(prefix(maxLength))
    }
}

private extension View {
    @ViewBuilder
    func feedbackTextInputBehavior() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.sentences)
            .autocorrectionDisabled(false)
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct FeedbackKeyboardDismissInstaller: UIViewRepresentable {
    var isEnabled: Bool
    var protectedFrame: CGRect
    var onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.protectedFrame = protectedFrame
        context.coordinator.onTap = onTap
        uiView.installIfPossible()
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    final class InstallerView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installIfPossible()
        }

        func installIfPossible() {
            guard let window, let coordinator else { return }
            coordinator.install(on: window)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = false
        var protectedFrame = CGRect.null
        var onTap: () -> Void = {}

        private weak var installedWindow: UIWindow?
        private weak var recognizer: UITapGestureRecognizer?

        func install(on window: UIWindow) {
            guard installedWindow !== window else { return }
            uninstall()
            let tapRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tapRecognizer.cancelsTouchesInView = false
            tapRecognizer.delegate = self
            window.addGestureRecognizer(tapRecognizer)
            installedWindow = window
            recognizer = tapRecognizer
        }

        func uninstall() {
            if let recognizer, let installedWindow {
                installedWindow.removeGestureRecognizer(recognizer)
            }
            installedWindow = nil
            recognizer = nil
        }

        @objc private func handleTap() {
            guard isEnabled else { return }
            onTap()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isEnabled else { return false }
            guard let window = installedWindow else { return true }
            let location = touch.location(in: window)
            if !protectedFrame.isNull && protectedFrame.insetBy(dx: -8, dy: -8).contains(location) {
                return false
            }
            return true
        }
    }
}

private struct FeedbackMessageEditorFrameReporter: UIViewRepresentable {
    var onChange: (CGRect) -> Void

    func makeUIView(context: Context) -> ReporterView {
        let view = ReporterView()
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: ReporterView, context: Context) {
        uiView.onChange = onChange
        uiView.reportFrame()
    }

    final class ReporterView: UIView {
        var onChange: (CGRect) -> Void = { _ in }
        private var lastReportedFrame = CGRect.null

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportFrame()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportFrame()
        }

        func reportFrame() {
            guard let window else {
                guard !lastReportedFrame.isNull else { return }
                lastReportedFrame = .null
                DispatchQueue.main.async { [onChange] in onChange(.null) }
                return
            }
            let frame = convert(bounds, to: window)
            guard frame != lastReportedFrame else { return }
            lastReportedFrame = frame
            DispatchQueue.main.async { [onChange] in onChange(frame) }
        }
    }
}
#endif
