#if KT_INTERNAL_PURCHASE_CAPTURE && os(iOS)
import XCTest
@testable import KanbanTasker

@MainActor final class InternalPurchaseCaptureTests: XCTestCase {
    func testCapturesOnlyMatchingDecodedResultAndSeparatesTapFromBackground() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let capture = InternalPurchaseCapture(defaults: defaults)
        capture.setEnabled(true)
        let host = "fixture.invalid"
        let result = AppleResolution(version: 1, disposition: "expired_delivery_unconfirmed", finishAllowed: false, subscriptionState: "expired", accountScope: "41", transactionId: "100", environment: "Sandbox", productId: "not logged", productType: "not logged")
        let bg = try XCTUnwrap(capture.begin(host: host, account: 901, id: 101, fromTap: false))
        capture.record(bg, result: result)
        XCTAssertTrue(capture.lines[0].contains("Background / other · transactionId=101 traceId=\(bg.trace) · response transaction mismatch"))
        XCTAssertFalse(capture.lines[0].contains("finishAllowed"))
        capture.tapped()
        let tap = try XCTUnwrap(capture.begin(host: host, account: 901, id: 100, fromTap: true))
        capture.record(tap, result: result)
        XCTAssertTrue(capture.lines[1].hasSuffix("Check purchase status tapped"))
        XCTAssertTrue(capture.lines[2].hasSuffix("Button · transactionId=100 traceId=\(tap.trace) disposition=expired_delivery_unconfirmed subscriptionState=expired finishAllowed=false accountScope=41 environment=sandbox"))
        XCTAssertFalse(capture.lines.joined().contains("not logged"))
    }

    func testConsentIsolationRedactionAndRevocation() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let capture = InternalPurchaseCapture(defaults: defaults)
        let host = "fixture.invalid"
        XCTAssertNil(capture.begin(host: host, account: 901, id: 5, fromTap: true))
        capture.setEnabled(true)
        XCTAssertNil(capture.begin(host: "development", account: 901, id: 5, fromTap: false))
        XCTAssertNil(capture.begin(host: host, account: 42, id: 5, fromTap: false))
        let ticket = try XCTUnwrap(capture.begin(host: host, account: 901, id: 5, fromTap: true))
        let result = AppleResolution(version: 1, disposition: "unsafe", finishAllowed: false, subscriptionState: "unsafe", accountScope: "unsafe", transactionId: "5", environment: "unsafe", productId: "unsafe", productType: "unsafe")
        capture.record(ticket, result: result)
        XCTAssertTrue(capture.lines.last?.contains("Button · transactionId=5") == true)
        XCTAssertFalse(capture.lines.joined().contains("unsafe"))
        XCTAssertTrue(InternalPurchaseCapture(defaults: defaults).enabled)
        let bg = try XCTUnwrap(capture.begin(host: host, account: 901, id: 5, fromTap: false))
        capture.record(bg, result: nil)
        XCTAssertTrue(capture.lines.last?.contains("Background / other") == true)
        capture.setEnabled(false)
        capture.setEnabled(true)
        capture.record(ticket, result: result)
        XCTAssertTrue(capture.lines.isEmpty)
    }
}
#endif
