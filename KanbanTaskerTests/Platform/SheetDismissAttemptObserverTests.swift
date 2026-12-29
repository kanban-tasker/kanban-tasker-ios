#if os(iOS)
import UIKit
import XCTest
@testable import KanbanTasker

@MainActor
final class SheetDismissAttemptObserverTests: XCTestCase {
    func testDirtySwipeIsBlockedAndNotifiesBothObserverAndOriginalDelegate() {
        let presentation = UIPresentationController(presentedViewController: UIViewController(), presenting: UIViewController())
        let original = DismissalDelegateFixture()
        presentation.delegate = original
        let observer = SheetDismissAttemptObserver.Coordinator()
        var attempts = 0
        observer.isEnabled = true
        observer.onAttempt = { attempts += 1 }
        observer.install(on: presentation)
        XCTAssertFalse(observer.presentationControllerShouldDismiss(presentation))
        observer.presentationControllerDidAttemptToDismiss(presentation)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(original.attempts, 1)
        observer.uninstall()
        XCTAssertTrue(presentation.delegate === original)
    }

    func testCleanSheetPreservesOriginalDismissalPolicyWithoutPrompting() {
        let presentation = UIPresentationController(presentedViewController: UIViewController(), presenting: UIViewController())
        let original = DismissalDelegateFixture()
        presentation.delegate = original
        let observer = SheetDismissAttemptObserver.Coordinator()
        observer.onAttempt = { XCTFail("A clean sheet must not prompt") }
        observer.install(on: presentation)
        XCTAssertTrue(observer.presentationControllerShouldDismiss(presentation))
        original.allowsDismiss = false
        XCTAssertFalse(observer.presentationControllerShouldDismiss(presentation))
        observer.presentationControllerDidAttemptToDismiss(presentation)
        observer.uninstall()
    }

    func testTeardownNeverOverwritesAReplacementDelegate() {
        let presentation = UIPresentationController(presentedViewController: UIViewController(), presenting: UIViewController())
        let original = DismissalDelegateFixture(), replacement = DismissalDelegateFixture()
        presentation.delegate = original
        let observer = SheetDismissAttemptObserver.Coordinator()
        observer.install(on: presentation)
        presentation.delegate = replacement
        observer.uninstall()
        XCTAssertTrue(presentation.delegate === replacement)
    }

    func testObserverForwardsNativeAdaptationAndCompletedDismissalCallbacks() {
        let presentation = UIPresentationController(presentedViewController: UIViewController(), presenting: UIViewController())
        let original = DismissalDelegateFixture()
        presentation.delegate = original
        let observer = SheetDismissAttemptObserver.Coordinator()
        observer.install(on: presentation)
        XCTAssertEqual(presentation.delegate?.adaptivePresentationStyle?(for: presentation), .fullScreen)
        presentation.delegate?.presentationControllerWillDismiss?(presentation)
        presentation.delegate?.presentationControllerDidDismiss?(presentation)
        XCTAssertEqual(original.completedDismissals, 1)
        XCTAssertEqual(original.startingDismissals, 1)
        observer.uninstall()
    }

    func testObserverDoesNotInventAnAdaptiveStyleWhenOriginalDelegateHasNone() {
        let presentation = UIPresentationController(presentedViewController: UIViewController(), presenting: UIViewController())
        let original = PlainDismissalDelegateFixture()
        presentation.delegate = original
        let observer = SheetDismissAttemptObserver.Coordinator()
        observer.install(on: presentation)
        XCTAssertNil(presentation.delegate?.adaptivePresentationStyle?(for: presentation),
            "Native adaptation must retain its original default, not a fabricated .none style")
        observer.uninstall()
    }
}

@MainActor
private final class PlainDismissalDelegateFixture: NSObject, UIAdaptivePresentationControllerDelegate {}

@MainActor
private final class DismissalDelegateFixture: NSObject, UIAdaptivePresentationControllerDelegate {
    var allowsDismiss = true
    var attempts = 0
    var startingDismissals = 0
    var completedDismissals = 0
    func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool { allowsDismiss }
    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) { attempts += 1 }
    func presentationControllerWillDismiss(_ presentationController: UIPresentationController) { startingDismissals += 1 }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { completedDismissals += 1 }
    func adaptivePresentationStyle(for controller: UIPresentationController) -> UIModalPresentationStyle { .fullScreen }
}
#endif
