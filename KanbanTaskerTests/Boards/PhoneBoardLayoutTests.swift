import XCTest
@testable import KanbanTasker

@MainActor
final class PhoneBoardLayoutTests: XCTestCase {
    func testLayoutChoiceOnlyOverridesPhoneRegardlessOfWidth() {
        for width: KTLayoutWidth in [.compact, .regular] {
            let phone = KTPlatformContext(deviceClass: .phone, layoutWidth: width)
            XCTAssertFalse(PhoneBoardLayout.list.showsColumns(on: phone))
            XCTAssertTrue(PhoneBoardLayout.board.showsColumns(on: phone))

            for choice: PhoneBoardLayout in [.list, .board] {
                XCTAssertEqual(choice.showsColumns(on: .init(deviceClass: .tablet, layoutWidth: width)), width == .regular)
                XCTAssertTrue(choice.showsColumns(on: .init(deviceClass: .desktop, layoutWidth: width)))
            }
        }
    }

    func testSizingAndVisibilityAgreeOnPartlyVisibleNeighbors() {
        let slots = (1...8).map {
            BoardColumnLayoutIdentity(id: $0, position: $0, name: "Lane", taskCount: 0)
        }
        for screenWidth: CGFloat in [320, 375, 402, 440] {
            let width = BoardHorizontalColumnLayout.columnWidth(containerWidth: screenWidth, isPhone: true)
            XCTAssertLessThan(width, screenWidth)
            XCTAssertEqual((screenWidth - width) / 2, BoardHorizontalColumnLayout.padding)
            let stride = width + BoardHorizontalColumnLayout.spacing
            XCTAssertEqual(BoardHorizontalColumnLayout.visibleIDs(in: slots, offset: 2 * stride + BoardHorizontalColumnLayout.padding,
                viewportWidth: screenWidth, columnWidth: width), [3, 4])
            XCTAssertEqual(BoardHorizontalColumnLayout.columnWidth(containerWidth: screenWidth, isPhone: false), 320)
        }
    }

    func testRefreshRemembersTheCenteredPhoneLaneRatherThanItsTwoPointNeighbor() {
        let slots = (1...5).map {
            BoardColumnLayoutIdentity(id: $0, position: $0, name: "Lane", taskCount: 0)
        }
        let metrics = BoardHorizontalColumnLayout.Metrics(offset: 768, viewportWidth: 402, columnWidth: 370)
        let visible = BoardHorizontalColumnLayout.visibleIDs(in: slots, offset: metrics.offset,
            viewportWidth: metrics.viewportWidth, columnWidth: metrics.columnWidth)

        XCTAssertEqual(visible, [2, 3, 4])
        XCTAssertEqual(metrics.refreshAnchor(in: slots, visibleIDs: visible, isPhone: true), .centered(3))
        XCTAssertEqual(metrics.refreshAnchor(in: slots, visibleIDs: visible, isPhone: false), .leading(2))

        let landscape = BoardHorizontalColumnLayout.Metrics(offset: 768, viewportWidth: 820, columnWidth: 420)
        XCTAssertEqual(landscape.refreshAnchor(in: slots, visibleIDs: visible, isPhone: true), .leading(2))
    }

    func testToolbarDestinationUsesCurrentWidthAndColumnOrderAtTheSameOffset() {
        let slots = (1...4).map {
            BoardColumnLayoutIdentity(id: $0, position: $0, name: "Lane", taskCount: 0)
        }
        let portrait = BoardHorizontalColumnLayout.Metrics(offset: 0, viewportWidth: 375, columnWidth: 329)
        let landscape = BoardHorizontalColumnLayout.Metrics(offset: 0, viewportWidth: 820, columnWidth: 360)
        XCTAssertEqual(portrait.centeredColumn(in: slots)?.id, 1)
        XCTAssertEqual(landscape.centeredColumn(in: slots)?.id, 2)
        XCTAssertEqual(landscape.centeredColumn(in: Array(slots.reversed()))?.id, 3)
        XCTAssertEqual(landscape.centeredColumn(in: [slots[0]])?.id, 1)
        XCTAssertNil(landscape.centeredColumn(in: []))
    }
}
