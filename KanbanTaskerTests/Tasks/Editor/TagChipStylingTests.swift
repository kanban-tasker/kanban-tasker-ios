import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class TagChipStylingTests: XCTestCase {
    func testUnresolvedTagColorsNeverInventAnAccentColor() throws {
        for hex in [nil, "", " ", "bad-color", "#123", "#12345678"] as [String?] {
            XCTAssertNil(ColorParser.resolvedColor(hex: hex))
        }
        XCTAssertNil(TagChip(name: "Pending metadata").color)
        for hex in ["#0C66E4", "#FFAA00", "#8000FF", "#000000", "#FFFFFF"] {
            let resolved = try XCTUnwrap(ColorParser.resolvedColor(hex: hex))
            XCTAssertEqual(ColorParser.hex(from: resolved), hex)
            XCTAssertEqual(resolved, ColorParser.color(hex: hex), "Existing resolved colors stay unchanged")
        }
    }

    func testMetadataArrivalKeepsNormalAndCompactBadgeGeometryStable() {
        for compact in [false, true] {
            for size in [DynamicTypeSize.large, .accessibility3] {
                let pending = fittedSize(TagChip(name: "Release", color: nil, isCompact: compact)
                    .environment(\.dynamicTypeSize, size))
                let resolved = fittedSize(TagChip(name: "Release", color: .orange, isCompact: compact)
                    .environment(\.dynamicTypeSize, size))
                XCTAssertEqual(pending.width, resolved.width, accuracy: 0.5)
                XCTAssertEqual(pending.height, resolved.height, accuracy: 0.5)
            }
        }
    }

    func testPendingBadgeHasNoBluePixelsButResolvedBlueTagDoes() throws {
        XCTAssertEqual(try bluePixelCount(color: nil), 0)
        XCTAssertGreaterThan(try bluePixelCount(color: ColorParser.resolvedColor(hex: "#0000FF")), 0,
            "Blue is displayed only when it is the tag's actual color")
    }

    func testPendingAndResolvedBadgesRenderWithoutLayoutOrLabelChanges() throws {
        for scheme in [ColorScheme.light, .dark] {
            for size in [DynamicTypeSize.large, .accessibility3] {
                let view = VStack(alignment: .leading, spacing: 12) {
                    TagChip(name: "Awaiting color", color: nil)
                    TagChip(name: "Actual amber", color: ColorParser.resolvedColor(hex: "#FFAA00"))
                    TagChip(name: "Compact pending", color: nil, isCompact: true)
                    TagChip(name: "Actual purple", color: ColorParser.resolvedColor(hex: "#8000FF"), isCompact: true)
                    SelectedTagChip(name: "Selected pending", color: nil) {}
                    SelectedTagChip(name: "Selected purple", color: ColorParser.resolvedColor(hex: "#8000FF")) {}
                }
                .padding(20).frame(width: 360, height: 380, alignment: .topLeading)
                .background(Color.ktGroupedBackground)
                .environment(\.colorScheme, scheme).environment(\.dynamicTypeSize, size)
                let renderer = ImageRenderer(content: view)
                #if os(macOS)
                let image = try XCTUnwrap(renderer.nsImage)
                #else
                let image = try XCTUnwrap(renderer.uiImage)
                #endif
                let shot = XCTAttachment(image: image)
                shot.name = "Tag metadata pending and resolved \(scheme) \(size)"
                shot.lifetime = .keepAlways
                add(shot)
            }
        }
    }

    private func fittedSize<V: View>(_ view: V) -> CGSize {
        #if os(macOS)
        NSHostingView(rootView: view).fittingSize
        #else
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 320, height: 200))
        #endif
    }

    private func bluePixelCount(color: Color?) throws -> Int {
        let renderer = ImageRenderer(content: TagChip(name: "Metadata", color: color)
            .frame(width: 180, height: 50).background(Color.white).environment(\.colorScheme, .light))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return stride(from: 0, to: pixels.count, by: 4).filter {
            Int(pixels[$0 + 2]) > Int(pixels[$0]) + 16 && Int(pixels[$0 + 2]) > Int(pixels[$0 + 1]) + 16
        }.count
    }

    func testShortTagRemainsContentSized() {
        let view = TagChip(name: "test", color: .yellow)
            .environment(\.dynamicTypeSize, .large)
        #if os(macOS)
        let size = NSHostingView(rootView: view).fittingSize
        #else
        let size = UIHostingController(rootView: view)
            .sizeThatFits(in: CGSize(width: 320, height: 200))
        #endif
        XCTAssertLessThan(size.width, 100)
        XCTAssertLessThan(size.height, 36, "Only the painted badge, not a touch target")
    }

    func testPaletteRendersWithReadableLabelsInBothAppearances() throws {
        for scheme in [ColorScheme.light, .dark] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                let view = VStack(alignment: .leading, spacing: 12) {
                    FlowLayout(spacing: 8) {
                        TagChip(name: "Amber", color: .yellow)
                        TagChip(name: "Cyan", color: .cyan)
                        TagChip(name: "Blue", color: .blue)
                        TagChip(name: "White", color: .white)
                        TagChip(name: "Black", color: .black)
                        TagChip(name: "Compact amber", color: .yellow, isCompact: true)
                        TagChip(name: "Release checklist", color: .purple)
                    }
                    SelectedTagChip(name: "Selected amber", color: .yellow) {}
                }
                .padding(20).frame(width: 360, height: 340, alignment: .topLeading)
                .background(Color.ktGroupedBackground)
                .environment(\.colorScheme, scheme)
                .environment(\.dynamicTypeSize, typeSize)
                let renderer = ImageRenderer(content: view)
                #if os(macOS)
                let image = try XCTUnwrap(renderer.nsImage)
                #else
                let image = try XCTUnwrap(renderer.uiImage)
                #endif
                let shot = XCTAttachment(image: image)
                shot.name = "Tag palette \(scheme) \(typeSize)"
                shot.lifetime = .keepAlways
                add(shot)
            }
        }
    }
}
