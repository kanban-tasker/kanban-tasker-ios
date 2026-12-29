import SwiftUI
import XCTest
@testable import KanbanTasker

@MainActor
final class ColumnManagementRowPresentationTests: XCTestCase {
    func testNarrowActionButtonsStartBeneathTheColumnHeading() throws {
        for width: CGFloat in [280, 320, 360] {
            let image = try render(width: width, name: "Backlog", textSize: .large)
            #if os(macOS)
            let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #else
            let cgImage = try XCTUnwrap(image.cgImage)
            #endif
            var pixels = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress,
                    width: cgImage.width, height: cgImage.height, bitsPerComponent: 8,
                    bytesPerRow: cgImage.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            }
            let blueXs = stride(from: 0, to: pixels.count, by: 4).compactMap { offset -> Int? in
                guard Int(pixels[offset + 2]) > Int(pixels[offset]) + 64,
                      Int(pixels[offset + 2]) > Int(pixels[offset + 1]) + 24 else { return nil }
                return (offset / 4) % cgImage.width
            }
            let firstBlueX = try XCTUnwrap(blueXs.min(), "The enabled Edit action must be visible")
            let pointsPerPixel = image.size.width / CGFloat(cgImage.width)
            XCTAssertLessThan(CGFloat(firstBlueX) * pointsPerPixel, 64,
                "Compact actions must start at the heading's leading inset, not float on the right")
        }
    }

    func testNarrowColumnRowsReserveASeparateActionLine() throws {
        for width: CGFloat in [280, 320, 360] {
            let image = try render(width: width, name: "In Progress", textSize: .large)
            XCTAssertEqual(image.size.width, width + 32, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 100, "Actions must not squeeze the column title")
        }
    }

    func testWideRowsStayCompactAndAccessibilityTextCanWrap() throws {
        let wide = try render(width: 720, name: "In Progress", textSize: .large)
        XCTAssertLessThan(wide.size.height, 100, "Wide layouts should retain the single-row arrangement")
        let accessible = try render(width: 320,
            name: "Ready for final accessibility and release review", textSize: .accessibility3)
        XCTAssertGreaterThan(accessible.size.height, wide.size.height)
    }

    func testColumnRowsRenderAcrossWidthsAppearancesAndLongNames() throws {
        for width: CGFloat in [280, 360, 520, 800] {
            for scheme in [ColorScheme.light, .dark] {
                for size in [DynamicTypeSize.large, .accessibility3] {
                    _ = try render(width: width,
                        name: "Ready for final accessibility and release review", textSize: size, scheme: scheme)
                }
            }
        }
    }

    #if os(macOS)
    private typealias PlatformImage = NSImage
    #else
    private typealias PlatformImage = UIImage
    #endif

    private func render(width: CGFloat, name: String, textSize: DynamicTypeSize,
                        scheme: ColorScheme = .light) throws -> PlatformImage {
        let column = KanbanColumn(id: 1, boardId: 1, columnName: name, position: 0,
            maxTaskLimit: 10, width: 260, colorHex: "#0C66E4", isArchive: false,
            isCompleted: false, isFuture: false)
        let row = ColumnManagementRow(column: column, editsDisabled: false,
            moveUpDisabled: true, moveDownDisabled: false,
            edit: {}, moveUp: {}, moveDown: {}, delete: {})
            .frame(width: width)
            .padding(16)
            .background(Color.ktGroupedBackground)
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, textSize)
        let renderer = ImageRenderer(content: row)
        #if os(macOS)
        let image = try XCTUnwrap(renderer.nsImage)
        #else
        let image = try XCTUnwrap(renderer.uiImage)
        #endif
        let capture = XCTAttachment(image: image)
        capture.name = "Column row \(Int(width)) \(scheme) \(textSize)"
        capture.lifetime = .keepAlways; add(capture)
        return image
    }
}
