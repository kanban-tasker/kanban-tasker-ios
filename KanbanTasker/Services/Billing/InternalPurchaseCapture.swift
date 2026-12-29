#if KT_INTERNAL_PURCHASE_CAPTURE && os(iOS)
import Foundation
import SwiftUI

/// Compiled only into the internal-only archive. No OS logging, signed data,
/// Apple account tokens, HTTP headers/bodies, or automatic reporting.
nonisolated enum PurchaseCaptureOrigin {
    @TaskLocal static var statusTap = false
    @TaskLocal static var verifiedID: UInt64?
}

@Observable @MainActor final class InternalPurchaseCapture {
    static let shared = InternalPurchaseCapture(defaults: .standard)
    static let preference = "InternalTF15.CaptureTestAccount"
    private let defaults: UserDefaults
    private var epoch = UUID()
    private(set) var enabled: Bool
    private(set) var lines: [String] = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.preference)
    }

    nonisolated static func permits(host: String?, account: Int?) -> Bool {
        #if DEBUG
        host == "fixture.invalid" && account == 901
        #else
        false
        #endif
    }

    func setEnabled(_ value: Bool) {
        epoch = UUID()
        lines.removeAll()
        enabled = value
        defaults.set(value, forKey: Self.preference)
    }

    nonisolated struct Ticket: Sendable {
        let epoch: UUID
        let id: UInt64
        let fromTap: Bool
        let trace = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func begin(host: String?, account: Int?, id: UInt64?, fromTap: Bool) -> Ticket? {
        guard enabled, Self.permits(host: host, account: account), let id, id > 0 else { return nil }
        return Ticket(epoch: epoch, id: id, fromTap: fromTap)
    }

    func tapped() {
        if enabled { append("Check purchase status tapped") }
    }

    func record(_ ticket: Ticket, result: AppleResolution?) {
        guard enabled, ticket.epoch == epoch else { return }
        let prefix = "\(ticket.fromTap ? "Button" : "Background / other") · transactionId=\(ticket.id) traceId=\(ticket.trace)"
        guard let r = result else { append(prefix + " · no decoded resolution"); return }
        let dispositions = ["verify_required", "delivered", "expired_previously_delivered", StoreKitProcessedTransaction.historicalCompletion, "expired_delivery_unconfirmed", "missed_purchase_available", "recovery_required", "recovery_processing", "different_owner", "ownership_unknown", "recovery_review_required", "recovery_unavailable", "revoked"]
        let states = ["active", "expired", "billing_retry", "grace_period", "revoked", "unknown"]
        let state = r.subscriptionState.map { states.contains($0) ? $0 : "other" } ?? "null"
        let env = r.environment.lowercased()
        guard UInt64(r.transactionId) == ticket.id else { append(prefix + " · response transaction mismatch"); return }
        append(prefix + " disposition=\(dispositions.contains(r.disposition) ? r.disposition : "other") subscriptionState=\(state) finishAllowed=\(r.finishAllowed) accountScope=\(r.accountScope == "41" ? "41" : "other") environment=\(["production", "sandbox"].contains(env) ? env : "other")")
    }

    private func append(_ message: String) {
        lines.append("\(Date().ISO8601Format()) \(message)")
        if lines.count > 40 { lines.removeFirst(lines.count - 40) }
    }
}

struct InternalPurchaseCaptureView: View {
    private let capture = InternalPurchaseCapture.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Capture purchase diagnostics", isOn: Binding(get: { capture.enabled }, set: capture.setEnabled))
            Text("Internal testing only. Capture continues on relaunch; results stay in memory until you close the app or switch capture off. Turning it on does not check or restore purchases.")
                .font(.footnote).foregroundStyle(.secondary)
            if capture.enabled {
                if capture.lines.isEmpty {
                    Text("Waiting for a purchase status request…").font(.footnote)
                } else {
                    ShareLink(item: capture.lines.joined(separator: "\n")) { Label("Share redacted results", systemImage: "square.and.arrow.up") }
                    Text(capture.lines.suffix(8).joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .padding()
    }
}
#endif
