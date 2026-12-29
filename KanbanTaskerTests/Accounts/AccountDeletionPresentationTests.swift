import XCTest
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class AccountDeletionPresentationTests: XCTestCase {
    func testFreshRequestRetainsExplicitConfirmation() {
        let subject = presentation()
        XCTAssertTrue(subject.showsConfirmation)
    }

    func testInitialRecoveryDoesNotClaimDeletionHasStarted() {
        let subject = presentation(working: true, recoveryOnly: true)
        XCTAssertFalse(subject.showsConfirmation)
        XCTAssertEqual(subject.progressLabel, "Checking deletion status…")
    }

    func testAcceptedPendingRequestReplacesConfirmationWithCalmProgress() {
        let subject = presentation(state: "pending", working: true)
        XCTAssertFalse(subject.showsConfirmation)
        XCTAssertEqual(subject.progressLabel, "Deleting account…")
        XCTAssertTrue(subject.statusText.contains("check automatically"))
        XCTAssertFalse(subject.showsRecoveryActions)
        XCTAssertFalse(subject.statusText.contains("not confirmed"))
    }

    func testBoundedObservationEndsWithStatusActionCopyNotEndlessProgress() {
        let subject = presentation(state: "pending")
        XCTAssertFalse(subject.showsConfirmation)
        XCTAssertNil(subject.progressLabel)
        XCTAssertTrue(subject.showsRecoveryActions)
        XCTAssertTrue(subject.statusText.contains("Check its status"))
    }

    func testUncertainAdmissionNeverOffersAnotherConfirmation() {
        let subject = presentation(uncertain: true)
        XCTAssertFalse(subject.showsConfirmation)
        XCTAssertTrue(subject.statusText.contains("local data has been kept"))
    }

    func testReviewAndAppleReauthorizationHaveSpecificRecoveryInstructions() {
        XCTAssertTrue(presentation(state: "reconciliation_required").statusText.contains("support review"))
        XCTAssertTrue(presentation(state: "reauthorization_required").statusText.contains("Confirm with Apple"))
    }

    func testConfirmedCompletionStaysCompleteDuringCleanup() {
        let subject = presentation(state: "completed", complete: true, working: true)
        XCTAssertFalse(subject.showsConfirmation)
        XCTAssertNil(subject.progressLabel)
        XCTAssertFalse(subject.showsRecoveryActions)
        XCTAssertTrue(subject.statusText.contains("Finishing local cleanup"))
    }

    func testRecoveryActionsAreHiddenOnlyWhileWorkingOrComplete() {
        for state in ["pending", "reconciliation_required", "reauthorization_required"] {
            XCTAssertTrue(presentation(state: state).showsRecoveryActions)
            XCTAssertFalse(presentation(state: state, working: true).showsRecoveryActions)
        }
        XCTAssertTrue(presentation(uncertain: true).showsRecoveryActions)
        XCTAssertFalse(presentation(working: true, uncertain: true).showsRecoveryActions)
    }

    func testRecoveryExitDoesNotPermitLeavingDuringWorkOrConfirmedCleanup() {
        XCTAssertFalse(presentation().allowsRecoverySignOut)
        XCTAssertTrue(presentation(uncertain: true).allowsRecoverySignOut)
        XCTAssertTrue(presentation(recoveryOnly: true).allowsRecoverySignOut)
        for state in ["pending", "reconciliation_required", "reauthorization_required"] {
            XCTAssertTrue(presentation(state: state).allowsRecoverySignOut)
            XCTAssertFalse(presentation(state: state, working: true).allowsRecoverySignOut)
        }
        XCTAssertFalse(presentation(state: "completed", complete: true).allowsRecoverySignOut)
    }

    func testSavedRecoveryAvailabilityRequiresRecordAndPreservesCompletionCheckpoint() async throws {
        let baseURL = try XCTUnwrap(URL(string: "https://deletion-ui-test-\(UUID().uuidString).invalid"))
        let storage = AccountDeletionReceiptStore(baseURL: baseURL, accountID: 7)
        addTeardownBlock { try await storage.clear() }
        let initiallySaved = try await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: baseURL)
        XCTAssertFalse(initiallySaved)
        try await storage.write(.init(receipt: nil, requestMayHaveBeenAccepted: true))
        let pendingSaved = try await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: baseURL)
        XCTAssertTrue(pendingSaved)
        let completed = AccountDeletionRecoveryRecord(receipt: nil, requestMayHaveBeenAccepted: false,
                                                       completedOperationID: "qa-completed")
        try await storage.write(completed)
        let completedSaved = try await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: baseURL)
        XCTAssertFalse(completedSaved,
                       "Confirmed deletion must not be presented as an unresolved request")
        let checkpoint = try await storage.read()
        XCTAssertEqual(checkpoint, completed, "Availability must not discard unfinished local cleanup")
        try await storage.clear()
        let cleared = try await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: baseURL)
        XCTAssertFalse(cleared)
    }

    func testRecoveryChangesInvalidateVisibleStateOnCompletionAndCleanup() async throws {
        let baseURL = try XCTUnwrap(URL(string: "https://deletion-change-\(UUID().uuidString).invalid"))
        let storage = AccountDeletionReceiptStore(baseURL: baseURL, accountID: 7)
        addTeardownBlock { try await storage.clear() }
        var revision = AccountDeletionRecoveryChanges.shared.revision
        try await storage.write(.init(receipt: "fixture-only", requestMayHaveBeenAccepted: true))
        XCTAssertGreaterThan(AccountDeletionRecoveryChanges.shared.revision, revision)
        let pendingSaved = try await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: baseURL)
        XCTAssertTrue(pendingSaved)
        revision = AccountDeletionRecoveryChanges.shared.revision
        try await storage.write(.init(receipt: nil, requestMayHaveBeenAccepted: false,
                                completedOperationID: "qa-completed", cleanupStarted: true))
        XCTAssertGreaterThan(AccountDeletionRecoveryChanges.shared.revision, revision)
        let completedSaved = try await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: baseURL)
        XCTAssertFalse(completedSaved)
        let checkpoint = try await storage.read()
        XCTAssertNotNil(checkpoint, "Keep the checkpoint for interrupted local cleanup")
        revision = AccountDeletionRecoveryChanges.shared.revision
        try await storage.clear()
        XCTAssertGreaterThan(AccountDeletionRecoveryChanges.shared.revision, revision)
        let cleared = try await AccountDeletionReceiptStore.hasSavedRecovery(baseURL: baseURL)
        XCTAssertFalse(cleared)
    }

    func testStaleRecoveryCannotOverwriteNewReceiptOrAnotherIndexedOwner() async throws {
        let baseURL = try XCTUnwrap(URL(string: "https://deletion-fence-\(UUID().uuidString).invalid"))
        let first = AccountDeletionReceiptStore(baseURL: baseURL, accountID: 7)
        let other = AccountDeletionReceiptStore(baseURL: baseURL, accountID: 8)
        let scoped = AccountDeletionReceiptStore(baseURL: baseURL, accountID: 7, requiresIndex: true)
        addTeardownBlock {
            try await first.clear()
            try await other.clear()
        }
        let pending = AccountDeletionRecoveryRecord(receipt: "fixture", requestMayHaveBeenAccepted: true)
        try await first.write(pending)
        _ = try await scoped.read()
        var newer = pending
        newer.receipt = "replacement-fixture"
        try await first.write(newer)
        do {
            try await scoped.clear()
            XCTFail("A stale clear must not remove the new recovery record")
        } catch AccountDeletionClientError.ownershipChanged { }
        let latest = try await scoped.read()
        XCTAssertEqual(latest, newer)
        try await other.write(pending)
        do {
            try await scoped.write(pending)
            XCTFail("An old signed-out sheet must not reclaim the environment index")
        } catch AccountDeletionClientError.ownershipChanged { }
        let owner = try await AccountDeletionReceiptStore.latestAccountID(baseURL: baseURL)
        let preserved = try await first.read()
        XCTAssertEqual(owner, 8)
        XCTAssertEqual(preserved, newer)
    }

    func testConfirmationAndSupportRecoveryRenderWithoutDuplicateMacFieldLabel() async throws {
        for width: CGFloat in [320, 600] {
            let content = VStack(alignment: .leading, spacing: 20) {
                AccountDeletionConfirmationField(confirmationText: "DELETE", confirmation: .constant("DELETE"))
                Divider()
                AccountDeletionStatusContent(presentation: presentation(state: "reconciliation_required"))
                AccountDeletionSupportLink()
                Text("Signing out does not cancel deletion. You can check its status from the sign-in screen.")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(width: width)
            .background(.background)
            .environment(\.colorScheme, .light)
            try await capture(content, width: width, name: "Deletion confirmation and recovery \(Int(width))")
        }
    }

    func testStatusContentFitsPhoneTabletAndDesktopWidths() async throws {
        for width: CGFloat in [288, 370, 600] {
            for typeSize: DynamicTypeSize in [.large, .accessibility3] {
                let content = AccountDeletionStatusContent(
                    presentation: presentation(state: "pending", working: true)
                )
                .padding(16)
                .frame(width: width)
                .background(.background)
                .environment(\.dynamicTypeSize, typeSize)
                .environment(\.colorScheme, .light)
                try await capture(content, width: width, name: "Deletion progress \(Int(width)) \(typeSize)")
            }
        }
    }

    private func capture<Content: View>(_ content: Content, width: CGFloat, name: String) async throws {
        #if os(macOS)
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: representation)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(representation)
        #else
        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        let size = host.sizeThatFits(in: CGSize(width: width, height: 1000))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(100))
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        #endif
        XCTAssertEqual(image.size.width, width, accuracy: 1)
        XCTAssertGreaterThan(image.size.height, 70)
        XCTAssertLessThan(image.size.height, 650, "Status must remain readable within a scrollable sheet")
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func presentation(state: String? = nil, complete: Bool = false,
                              working: Bool = false, uncertain: Bool = false,
                              recoveryOnly: Bool = false) -> AccountDeletionPresentation {
        let operation = state.map {
            AccountDeletionOperation(state: $0, deleted: complete, failureCode: nil,
                                     retryAfterSeconds: 5, statusReceipt: nil, operationId: "qa")
        }
        return AccountDeletionPresentation(operation: operation, isComplete: complete,
                                           isWorking: working, hasUncertainRequest: uncertain,
                                           recoveryOnly: recoveryOnly)
    }
}
