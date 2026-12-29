import SwiftUI
import XCTest
@testable import KanbanTasker

/// Exercise the actual Kora screen, not just the entitlement and region models separately.
@MainActor
final class KoraRegionalPresentationTests: XCTestCase {
    func testFreeAndPersonalRegionalPresentations() async throws {
        defer { URLProtocolMock.requestHandler = nil }

        for personal in [false, true] {
            for reason in [nil, "ai_region_unsupported", "ai_region_unverified", "ai_region_check_unavailable"] {
                try await checkScreen(personal: personal, reason: reason)
            }
        }
    }

    private func checkScreen(personal: Bool, reason: String?) async throws {
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://region-fixture.invalid")!
        configuration.authMode = .localDevelopment

        let expected = AiAvailability(available: reason == nil, reason: reason, policyVersion: "fixture")
        let policyBody = try JSONEncoder().encode(expected)
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [URLProtocolMock.self]
        URLProtocolMock.requestHandler = { request in
            let isPolicy = request.url?.path == "/api/v1/ai/availability"
            let response = HTTPURLResponse(
                url: request.url!, statusCode: isPolicy ? 200 : 404, httpVersion: nil, headerFields: nil
            )!
            return (response, isPolicy ? policyBody : Data())
        }

        let store = WorkspaceStore(configuration: configuration)
        store.api = KanbanAPIClient(
            baseURL: configuration.apiBaseURL,
            authService: LocalDevAuthService(userName: "regional-fixture"),
            session: URLSession(configuration: transport)
        )
        let billing = BillingStore(configuration: configuration)
        billing.apply(overview: BillingOverview(
            plans: [], status: nil,
            entitlements: BackendBillingEntitlements(
                productCode: "kanban_tasker", accountId: "qa",
                planCode: personal ? "personal_monthly" : "free",
                subscriptionStatus: personal ? "active" : "inactive",
                features: ["ai_assistant": .bool(personal), "workspace_access": .bool(true)]
            ),
            usageSummary: nil, storageUsage: nil, aiCredits: nil
        ))
        let kora = KoraPresentationCoordinator()
        let view = AiAssistantView()
            .environment(store)
            .environment(billing)
            .environment(kora)
            .environment(SubscriptionPresentationCoordinator())
            .environment(WorkspaceAccessRefreshCoordinator())
            .environment(\.ktPlatformContext, KTPlatformContext.current(horizontalSizeClass: nil))
            .environment(\.locale, Locale(identifier: "en_US"))

        #if os(macOS)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 760),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        #endif

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while kora.viewModel.region.decision != expected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(kora.viewModel.region.decision, expected)
        XCTAssertEqual(
            AiRegionalOffer(kora.viewModel.region.decision),
            reason == nil ? .available : .blocked(expected.message)
        )
        // Capture the committed window frame for separate visual review. Do not
        // use device OCR as a pass/fail oracle for small footnotes on iPad.
        try await Task.sleep(for: .milliseconds(150))
        #if os(macOS)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: host.bounds.size)
        #else
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        #endif
        let attachment = XCTAttachment(image: image)
        attachment.name = "\(personal ? "Personal" : "Free") \(reason ?? "supported")"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
