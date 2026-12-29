import XCTest
import StoreKit
@testable import KanbanTasker

#if canImport(StoreKitTest)
import StoreKitTest

@MainActor
final class StoreKitLocalConfigurationTests: XCTestCase {
    func testLocalStoreKitProductsCanLoad() async throws {
        throw XCTSkip("Interactive StoreKit local product loading must be verified from Xcode's Run action with the StoreKit configuration selected.")
    }
}
#endif
