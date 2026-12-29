import AuthenticationServices
import SwiftUI
import GoogleSignInSwift

struct SignInView: View {
    @Environment(\.webAuthenticationSession) private var serverBrowser
    @Environment(WorkspaceStore.self) private var store
    @State private var apiBaseURL = AppConfiguration.current.apiBaseURL.absoluteString
    @State private var localUser = AppConfiguration.current.localDevUser
    @State private var isDeveloperSettingsPresented = false
    @State private var signInProviderInProgress: AuthMode?
    @State private var hasDeletionRecovery = false
    @State private var isDeletionRecoveryPresented = false

    var body: some View {
        ZStack(alignment: .bottom) {
            SignInPalette.pageBackground.ignoresSafeArea()

            GeometryReader { safeViewport in
                GeometryReader { proxy in
                    let metrics = SignInLayoutMetrics(height: proxy.size.height)

                    ScrollView {
                        VStack(spacing: metrics.outerSpacing) {
                            VStack(spacing: metrics.heroSpacing) {
                                BrandLogoView(size: metrics.logoSize, showsShadow: true)

                                VStack(spacing: 7) {
                                    Text("Kanban Tasker")
                                        .font(.system(size: metrics.titleSize, weight: .bold))
                                        .tracking(0)
                                    Text("A professional workspace for boards, lists, focus, and planning.")
                                        .font(.callout)
                                        .multilineTextAlignment(.center)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: 420)
                            }

                            VStack(spacing: 14) {
                                switch store.configuration.signInOptions {
                                case .oidc:
                                    ProviderSignInButton(
                                        title: "Continue with single sign-on",
                                        systemImage: "person.badge.key.fill",
                                        style: .server,
                                        isLoading: signInProviderInProgress != nil
                                    ) {
                                        guard signInProviderInProgress == nil else { return }
                                        signInProviderInProgress = .microsoft
                                        Task {
                                            defer { signInProviderInProgress = nil }
                                            await store.signInWithServer { url in
                                                try await serverBrowser.authenticate(
                                                    using: url, callback: .customScheme("boards-apple"),
                                                    preferredBrowserSession: .shared, additionalHeaderFields: [:])
                                            }
                                        }
                                    }
                                    .disabled(signInProviderInProgress != nil)
                                case .unavailable:
                                    SignInErrorRow(
                                        title: "Sign-in configuration required",
                                        message: "Check this installation's API address, sign-in mode and provider registrations."
                                    )
                                case .providers(let available):
                                    if available.contains(.microsoft) {
                                        ProviderSignInButton(
                                            title: "Continue with Microsoft",
                                            systemImage: "person.crop.circle.badge.checkmark",
                                            style: .microsoft,
                                            isLoading: signInProviderInProgress == .microsoft
                                        ) {
                                            startSignIn(.microsoft)
                                        }
                                        .disabled(signInProviderInProgress != nil)
                                    }

                                    if available.contains(.google) {
                                        GoogleProviderSignInButton(
                                            isLoading: signInProviderInProgress == .google,
                                            isEnabled: signInProviderInProgress == nil
                                        ) {
                                            startSignIn(.google)
                                        }
                                    }

                                    if available.contains(.apple) {
                                        ProviderSignInButton(
                                            title: "Continue with Apple",
                                            systemImage: "apple.logo",
                                            style: .apple,
                                            isLoading: signInProviderInProgress == .apple
                                        ) {
                                            startSignIn(.apple)
                                        }
                                        .disabled(signInProviderInProgress != nil)
                                    }
                                }
                                if let issue = store.signInAccessIssue {
                                    SignInErrorRow(
                                        title: "Restricted environment",
                                        message: issue.message
                                    )
                                        .padding(.top, 2)
                                } else if let error = store.errorMessage {
                                    SignInErrorRow(title: "Sign-in issue", message: error)
                                        .padding(.top, 2)
                                }

                                if let notice = store.signInNoticeMessage {
                                    SignInSuccessRow(message: notice)
                                        .padding(.top, 2)
                                }
                                if hasDeletionRecovery {
                                    VStack(spacing: 8) {
                                        Text("A deletion request is saved on this device. You can check its status without signing in.")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.center)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Button { isDeletionRecoveryPresented = true } label: {
                                            Text("Check deletion status")
                                                .font(.footnote)
                                                .frame(minHeight: 44)
                                        }
                                    }
                                }
                            }
                            .padding(metrics.panelPadding)
                            .frame(maxWidth: 480)
                            .background(SignInPalette.panelBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 22, style: .continuous)
                                    .stroke(SignInPalette.panelBorder, lineWidth: 1)
                            }
                            SoftwareNoticesButton()
                                .font(.footnote)
                            if OperatorServiceLinks.current.hasLinks {
                                VStack(spacing: 0) {
                                    AppLegalLinks()
                                }
                                .font(.footnote)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .fixedSize(horizontal: false, vertical: true)
                        // Retain portrait centering while allowing the entire panel to
                        // scroll in landscape, short Mac windows and large-text layouts.
                        .frame(minHeight: max(0, proxy.size.height - metrics.verticalPadding * 2))
                        // A side-mounted system area can make the safe viewport
                        // asymmetric. Keep the welcome panel centered on the display,
                        // without reducing the original usable content width.
                        .padding(.horizontal, 24)
                        .padding(.vertical, metrics.verticalPadding)
                        .frame(width: safeViewport.size.width)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .contentMargins(.horizontal, 0, for: .scrollContent)
                }
                .ignoresSafeArea(.container, edges: .horizontal)
            }
        }
        #if DEBUG
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.configuration.localDevAuthEnabled && AppConfiguration.bundledLocalDevAuthEnabled {
                Button {
                    isDeveloperSettingsPresented = true
                } label: {
                    Label("Developer connection", systemImage: "hammer")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .padding(.top, 8)
                .padding(.bottom, 20)
                .disabled(signInProviderInProgress != nil)
            }
        }
        #endif
        .task(id: RecoveryLookup(baseURL: store.configuration.apiBaseURL,
                                 revision: AccountDeletionRecoveryChanges.shared.revision,
                                 presented: isDeletionRecoveryPresented)) {
            guard !isDeletionRecoveryPresented else { return }
            let saved = try? await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: store.configuration.apiBaseURL)
            guard !Task.isCancelled else { return }
            hasDeletionRecovery = saved == true
        }
        .sheet(isPresented: $isDeletionRecoveryPresented) {
            AccountDeletionRecoveryView(baseURL: store.configuration.apiBaseURL)
        }
        #if DEBUG
        .sheet(isPresented: $isDeveloperSettingsPresented) {
            DeveloperConnectionSheet(
                apiBaseURL: $apiBaseURL,
                localUser: $localUser,
                isBusy: signInProviderInProgress != nil
            ) {
                startSignIn(.localDevelopment)
            }
        }
        #endif
    }

    private struct RecoveryLookup: Equatable {
        let baseURL: URL
        let revision: Int
        let presented: Bool
    }

    private func startSignIn(_ authMode: AuthMode) {
        guard signInProviderInProgress == nil else { return }
        guard !store.isSignedIn else { return }
        signInProviderInProgress = authMode
        if authMode == .localDevelopment {
            configureForLocalDevelopment()
        }
        Task {
            switch authMode {
            case .microsoft:
                await store.signInWithMicrosoft()
            case .apple:
                await store.signInWithApple()
            case .google:
                await store.signInWithGoogle()
            case .localDevelopment:
                await store.signInWithLocalDevelopment()
            }
            await MainActor.run {
                signInProviderInProgress = nil
            }
        }
    }

    private func configureForLocalDevelopment() {
        var configuration = store.configuration
        configuration.authMode = .localDevelopment
        configuration.localDevUser = localUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "local-dev@kanbantasker.dev" : localUser
        configuration.apiBaseURL = URL(string: apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)) ?? URL(string: "http://localhost:5002")!
        store.applyConfiguration(configuration)
    }
}

private struct SignInLayoutMetrics {
    var height: CGFloat

    var isShort: Bool { height < 720 }
    var logoSize: CGFloat { isShort ? 76 : 96 }
    var titleSize: CGFloat { isShort ? 30 : 34 }
    var heroSpacing: CGFloat { isShort ? 14 : 18 }
    var outerSpacing: CGFloat { isShort ? 18 : 26 }
    var panelPadding: CGFloat { isShort ? 18 : 22 }
    var verticalPadding: CGFloat { isShort ? 18 : 32 }
}

private struct GoogleProviderSignInButton: View {
    var isLoading: Bool
    var isEnabled: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            GeometryReader { proxy in
                GoogleSignInButton(
                    scheme: .light,
                    style: .wide,
                    state: isEnabled ? .normal : .disabled,
                    action: {}
                )
                // The SDK measures its text slot using an unscaled 14-point font,
                // while its SwiftUI custom font otherwise scales with Dynamic Type.
                // Keep this branded control at its measured size, with the complete
                // accessible label below; surrounding app text still scales normally.
                .dynamicTypeSize(.large)
                .frame(width: proxy.size.width / 1.4)
                .scaleEffect(1.4)
                .frame(width: proxy.size.width, height: 56)
                .clipShape(Capsule())
                // Google's disabled style is translucent black. Keep its dark text
                // on a light surface even when another provider is signing in.
                .background(.white, in: Capsule())
                // Retain Google's branded rendering, but let the native outer button
                // own input. The SDK's zero-distance pressed-state drag recognizer
                // otherwise intercepts scrolling through this control.
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .frame(height: 56)
            .contentShape(Capsule())
        }
        .buttonStyle(GoogleProviderButtonStyle())
        .overlay(alignment: .trailing) {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(.gray)
                    .padding(.trailing, 18)
                    .allowsHitTesting(false)
            }
        }
        .compositingGroup()
        .opacity(isEnabled || isLoading ? 1 : 0.58)
        .disabled(!isEnabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sign in with Google")
        .accessibilityValue(isLoading ? "Signing in" : "")
    }
}

private struct GoogleProviderButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.88 : 1)
    }
}

private struct ProviderSignInButton: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    enum Style {
        case microsoft
        case server
        case apple
    }

    var title: String
    var systemImage: String
    var style: Style
    var isLoading: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            let largeText = dynamicTypeSize.isAccessibilitySize
            let shape = RoundedRectangle(cornerRadius: largeText ? 20 : 28, style: .continuous)
            (largeText ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))) {
                if isLoading {
                    ProgressView()
                        .tint(foreground)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 20, weight: .semibold))
                }
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 56)
            .foregroundStyle(foreground)
            .background(background, in: shape)
            .overlay { shape.stroke(border, lineWidth: 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
    }

    private var background: Color {
        switch style {
        case .microsoft, .server:
            .blue
        case .apple:
            .black
        }
    }

    private var foreground: Color {
        .white
    }

    private var border: Color {
        switch style {
        case .microsoft, .server:
            .white.opacity(0.10)
        case .apple:
            .white.opacity(0.18)
        }
    }
}

private struct SignInErrorRow: View {
    var title: String
    var message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.body)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.orange.opacity(0.22), lineWidth: 1)
        }
    }
}

private struct SignInSuccessRow: View {
    var message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.body)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text("Account deleted")
                    .font(.subheadline.weight(.semibold))
                if message != "Account deleted." {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.green.opacity(0.22), lineWidth: 1)
        }
    }
}

#if DEBUG
struct DeveloperConnectionSheet: View {
    @Binding var apiBaseURL: String
    @Binding var localUser: String
    var isBusy: Bool
    var useLocalDevAuth: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    TextField("API base URL", text: $apiBaseURL)
                        .ktNoAutocapitalization()
                        .ktURLKeyboard()

                    TextField("Local dev user", text: $localUser)
                        .ktNoAutocapitalization()
                }

                Section {
                    Button {
                        dismiss()
                        useLocalDevAuth()
                    } label: {
                        Label("Use local dev auth", systemImage: "hammer")
                    }
                    .disabled(isBusy)
                }
            }
            .ktInsetDesktopForm()
            .navigationTitle("Developer connection")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                               minimumHeight: 300, idealHeight: 380, maximumHeight: 560)
    }
}
#endif

private enum SignInPalette {
    static var pageBackground: Color {
        #if os(iOS)
        Color(.systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    static var panelBackground: Color {
        Color.primary.opacity(0.035)
    }

    static var debugPanelBackground: Color {
        Color.primary.opacity(0.025)
    }

    static var panelBorder: Color {
        Color.primary.opacity(0.08)
    }
}
