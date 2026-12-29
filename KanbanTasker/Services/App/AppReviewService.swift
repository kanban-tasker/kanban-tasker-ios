import Foundation
import StoreKit

#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum AppReviewService {
    @MainActor
    static func requestReview() {
        #if canImport(UIKit)
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else {
            return
        }
        AppStore.requestReview(in: scene)
        #elseif os(macOS)
        guard let controller = NSApplication.shared.keyWindow?.contentViewController else {
            return
        }
        AppStore.requestReview(in: controller)
        #endif
    }

    static func writeReviewURL(appStoreAppId: String?) -> URL? {
        guard let appStoreAppId = appStoreAppId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !appStoreAppId.isEmpty,
              appStoreAppId.allSatisfy(\.isNumber)
        else {
            return nil
        }
        return URL(string: "https://apps.apple.com/app/id\(appStoreAppId)?action=write-review")
    }
}
