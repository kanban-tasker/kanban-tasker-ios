import SwiftUI
import XCTest
@testable import KanbanTasker

@MainActor
final class CreditPackOfferContentTests: XCTestCase {
    @MainActor @Observable fileprivate final class Inputs {
        var presentation = AICreditSectionPresentation.checkingRegion
    }

    private struct TapProbe: PrimitiveButtonStyle {
        @Environment(\.isEnabled) private var enabled
        let presentation: AICreditSectionPresentation
        let observe: (AICreditSectionPresentation, Bool, @escaping () -> Void) -> Void

        func makeBody(configuration: Configuration) -> some View {
            configuration.label.onChange(of: presentation, initial: true) { _, value in
                observe(value, enabled, configuration.trigger)
            }
        }
    }

    func testRepeatedRegionalRefreshKeepsSameEnabledButtonUntilDenial() async throws {
        let inputs = Inputs()
        let packs = PresentedCreditPacks(accountGeneration: 1, productIDs: ["credits500"])
        var mounts = 0, unmounts = 0, taps = 0
        var observed: AICreditSectionPresentation?
        var trigger: (() -> Void)?
        let content = VStack {
            Text("AI credits").onAppear { observed = .checkingRegion }
            Harness(inputs: inputs, packs: packs) { presentation in
                Button("Buy Credits") { taps += 1 }
                    .buttonStyle(TapProbe(presentation: presentation) { state, enabled, action in
                        observed = state
                        trigger = enabled ? action : nil
                    })
                    .onAppear { mounts += 1 }
                    .onDisappear { unmounts += 1; trigger = nil }
            }
        }
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); window.contentView = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: content)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif

        func waitFor(_ predicate: () -> Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(predicate(), line: line)
        }
        try await waitFor { observed == .checkingRegion }
        XCTAssertEqual(mounts, 0)
        for _ in 0..<3 {
            inputs.presentation = .allowedWithProducts
            try await waitFor { observed == .allowedWithProducts }
            inputs.presentation = .checkingRegion
            try await waitFor { observed == .checkingRegion }
            try XCTUnwrap(trigger)()
        }
        XCTAssertEqual(taps, 3)
        XCTAssertEqual(mounts, 1)
        XCTAssertEqual(unmounts, 0)
        inputs.presentation = .regionUnavailable("Unavailable")
        try await waitFor { unmounts == 1 }
        XCTAssertNil(trigger)
    }

    private struct Harness<Content: View>: View {
        let inputs: Inputs
        let packs: PresentedCreditPacks
        @ViewBuilder let button: (AICreditSectionPresentation) -> Content

        var body: some View {
            let state = inputs.presentation
            CreditPackOfferContent(catalog: packs, presentation: state) { button(state) }
        }
    }
}
