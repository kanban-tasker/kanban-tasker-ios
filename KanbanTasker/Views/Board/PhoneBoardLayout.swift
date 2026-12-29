import SwiftUI

enum PhoneBoardLayout: String {
    case list, board

    func showsColumns(on platform: KTPlatformContext) -> Bool {
        switch platform.deviceClass {
        case .phone: self == .board
        case .tablet: platform.layoutWidth == .regular
        case .desktop: true
        }
    }
}
