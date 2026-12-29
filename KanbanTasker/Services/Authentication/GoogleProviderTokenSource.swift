import Foundation
import GoogleSignIn

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
final class GoogleProviderTokenSource {
    // Auth owns this helper. Avoid synthesized isolated teardown inside its
    // task-local scope on early iOS 26 (swift#88036); do not sign out in deinit.
    nonisolated deinit {}

    private let clientId: String
    private let serverClientId: String

    init(clientId: String, serverClientId: String) {
        self.clientId = clientId
        self.serverClientId = serverClientId
    }

    func acquireServerAuthorizationCode() async throws -> String {
        guard !clientId.isEmpty, !serverClientId.isEmpty else {
            throw AuthError.googleUnavailable
        }

        GIDSignIn.sharedInstance.configuration = GIDConfiguration(
            clientID: clientId,
            serverClientID: serverClientId
        )

        let result: GIDSignInResult
        do {
            #if os(iOS)
            guard let presenter = Self.presentingViewController else {
                throw AuthError.missingPresentationContext
            }
            result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter)
            #elseif os(macOS)
            guard let presenter = NSApplication.shared.keyWindow else {
                throw AuthError.missingPresentationContext
            }
            result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter)
            #endif
        } catch {
            if Self.isCancellation(error) {
                throw CancellationError()
            }
            throw error
        }

        guard let code = result.serverAuthCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty
        else {
            throw AuthError.missingAuthorizationCode
        }
        return code
    }

    func signOut() {
        GIDSignIn.sharedInstance.signOut()
    }

    /// GoogleSignIn 9.x reports a dismissed account chooser as an NSError rather than
    /// Swift cancellation. Normalize only the SDK's documented domain/code pair so
    /// unrelated provider failures continue through the normal error presentation.
    nonisolated static func isCancellation(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "com.google.GIDSignIn" && nsError.code == -5
    }

    #if os(iOS)
    private static var presentingViewController: UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var controller = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }
    #endif
}
