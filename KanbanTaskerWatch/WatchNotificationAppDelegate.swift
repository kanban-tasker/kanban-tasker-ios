import Foundation
import UserNotifications
import WatchKit

@MainActor
final class WatchNotificationAppDelegate: NSObject, WKApplicationDelegate, UNUserNotificationCenterDelegate {
    static var notificationTaskHandler: ((Int) -> Void)? {
        didSet { deliverPendingTaskIfPossible() }
    }
    private static var pendingTaskID: Int?

    func applicationDidFinishLaunching() {
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let taskID = Self.taskID(from: response.notification.request.content.userInfo) else { return }
        await MainActor.run {
            Self.handle(taskID)
        }
    }

    private static func handle(_ taskID: Int) {
        if let notificationTaskHandler {
            notificationTaskHandler(taskID)
        } else {
            pendingTaskID = taskID
        }
    }

    private static func deliverPendingTaskIfPossible() {
        guard let pendingTaskID, let notificationTaskHandler else { return }
        self.pendingTaskID = nil
        notificationTaskHandler(pendingTaskID)
    }

    nonisolated private static func taskID(from userInfo: [AnyHashable: Any]) -> Int? {
        let data = userInfo["data"] as? [AnyHashable: Any]
        let value = data?["taskId"] ?? userInfo["taskId"]
        return switch value {
        case let id as Int where id > 0:
            id
        case let number as NSNumber where number.intValue > 0:
            number.intValue
        case let string as String:
            Int(string).flatMap { $0 > 0 ? $0 : nil }
        default:
            nil
        }
    }
}
