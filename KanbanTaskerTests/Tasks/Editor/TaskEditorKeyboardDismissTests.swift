#if os(iOS)
import UIKit
import XCTest
@testable import KanbanTasker

@MainActor
final class TaskEditorKeyboardDismissTests: XCTestCase {
    func testComposerDismissalDoesNotCancelOrDelayButtonTouches() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let coordinator = ActivityKeyboardDismissInstaller.Coordinator()
        coordinator.install(on: window)
        defer { coordinator.uninstall() }

        let recognizer = try XCTUnwrap(window.gestureRecognizers?.first {
            $0.delegate === coordinator
        })
        XCTAssertFalse(recognizer.cancelsTouchesInView)
        XCTAssertFalse(recognizer.delaysTouchesEnded)
        XCTAssertTrue(coordinator.gestureRecognizer(
            recognizer,
            shouldRecognizeSimultaneouslyWith: UITapGestureRecognizer()
        ))
    }

    func testComposerDismissalInstallsOnceAndCleansUpOnReplacement() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let first = UIWindow(windowScene: scene)
        let second = UIWindow(windowScene: scene)
        let coordinator = ActivityKeyboardDismissInstaller.Coordinator()
        coordinator.install(on: first)
        coordinator.install(on: first)
        XCTAssertEqual(first.gestureRecognizers?.filter { $0.delegate === coordinator }.count, 1)

        coordinator.install(on: second)
        XCTAssertFalse(first.gestureRecognizers?.contains { $0.delegate === coordinator } ?? false)
        XCTAssertEqual(second.gestureRecognizers?.filter { $0.delegate === coordinator }.count, 1)

        coordinator.uninstall()
        XCTAssertFalse(second.gestureRecognizers?.contains { $0.delegate === coordinator } ?? false)
    }
}
#endif
