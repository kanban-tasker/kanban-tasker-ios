import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import KanbanTasker

@MainActor
final class FeedbackScreenshotTests: XCTestCase {
    func testAcceptedPNGAndJPEGBytesArePreservedAndHashedExactly() async throws {
        let preparer = FeedbackScreenshotPreparer()
        let config = makeConfig()

        for type in [UTType.png, .jpeg] {
            let data = try makeImageData(type: type)
            let id = UUID()
            let draft = try await preparer.preparePhotoData(
                data,
                suggestedFileName: "Selected image.\(type.preferredFilenameExtension ?? "img")",
                config: config,
                id: id
            )

            XCTAssertEqual(try Data(contentsOf: draft.fileURL), data)
            XCTAssertEqual(draft.id, id)
            XCTAssertEqual(draft.contentType, type.preferredMIMEType)
            XCTAssertEqual(draft.sha256, sha256(data))
            XCTAssertEqual(draft.descriptor(displayOrder: 2).displayOrder, 2)
            await preparer.removeTemporaryFile(for: draft)
        }
    }

    func testAcceptedWebPBytesArePreservedWhenPlatformCanDecodeWebP() async throws {
        let webP = try XCTUnwrap(Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEAAUAmJaQAA3AA/v89WAAAAA=="))
        guard CGImageSourceCreateWithData(webP as CFData, nil) != nil else {
            throw XCTSkip("This test runtime does not decode WebP.")
        }
        let preparer = FeedbackScreenshotPreparer()

        let draft = try await preparer.preparePhotoData(
            webP,
            suggestedFileName: "web-image.webp",
            config: makeConfig()
        )

        XCTAssertEqual(draft.contentType, "image/webp")
        XCTAssertEqual(try Data(contentsOf: draft.fileURL), webP)
        XCTAssertEqual(draft.sha256, sha256(webP))
        await preparer.removeTemporaryFile(for: draft)
    }

    func testUnsupportedPhotoFormatIsConvertedToMetadataFreeJPEG() async throws {
        let gif = try makeImageData(type: .gif)
        let preparer = FeedbackScreenshotPreparer()

        let draft = try await preparer.preparePhotoData(
            gif,
            suggestedFileName: "animated.gif",
            config: makeConfig()
        )

        let converted = try Data(contentsOf: draft.fileURL)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(converted as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        XCTAssertEqual(draft.contentType, "image/jpeg")
        XCTAssertLessThanOrEqual(draft.sizeBytes, makeConfig().effectiveMaxImageSizeBytes)
        XCTAssertEqual(draft.sha256, sha256(converted))
        await preparer.removeTemporaryFile(for: draft)
    }

    func testFilesRejectOversizedAcceptedImagesRatherThanModifyingThem() async throws {
        let png = try makeImageData(type: .png)
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("png")
        try png.write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let preparer = FeedbackScreenshotPreparer()
        var config = makeConfig()
        config.maxImageSizeBytes = Int64(png.count - 1)

        do {
            _ = try await preparer.prepareFile(at: sourceURL, config: config)
            XCTFail("Expected an oversized file error")
        } catch let error as FeedbackScreenshotPreparationError {
            XCTAssertEqual(error, .imageTooLarge(config.maxImageSizeBytes))
        }
    }

    func testDefensiveConfigDefaultsAndDisabledAvailability() {
        let config = FeedbackScreenshotConfig(
            enabled: false,
            available: true,
            maxImages: 0,
            maxImageSizeBytes: 0,
            maxTotalSizeBytes: 0,
            acceptedContentTypes: []
        )

        XCTAssertFalse(config.supportsUploads)
        XCTAssertEqual(config.effectiveMaxImages, 3)
        XCTAssertEqual(config.effectiveMaxImageSizeBytes, 5 * 1_024 * 1_024)
        XCTAssertEqual(config.effectiveMaxTotalSizeBytes, 15 * 1_024 * 1_024)
        XCTAssertEqual(config.effectiveAcceptedContentTypes, ["image/png", "image/jpeg", "image/webp"])
    }

    func testSubmissionDescriptorsUseUniqueOneBasedDisplayOrder() {
        let ids = [
            UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        ]
        let drafts = ids.enumerated().map { index, id in
            FeedbackScreenshotDraft(
                id: id,
                fileURL: URL(fileURLWithPath: "/tmp/screenshot-\(index + 1).png"),
                fileName: "screenshot-\(index + 1).png",
                contentType: "image/png",
                sizeBytes: 1_024,
                sha256: "hash-\(index + 1)",
                previewData: nil
            )
        }

        let descriptors = FeedbackSubmissionCoordinator.submissionDescriptors(for: drafts)

        XCTAssertEqual(descriptors.map(\.clientAttachmentId), ids)
        XCTAssertEqual(descriptors.map(\.displayOrder), [1, 2, 3])
        XCTAssertEqual(Set(descriptors.map(\.clientAttachmentId)).count, 3)
        XCTAssertEqual(Set(descriptors.map(\.displayOrder)).count, 3)
    }

    private func makeConfig() -> FeedbackScreenshotConfig {
        FeedbackScreenshotConfig(
            enabled: true,
            available: true,
            maxImages: 3,
            maxImageSizeBytes: 5 * 1_024 * 1_024,
            maxTotalSizeBytes: 15 * 1_024 * 1_024,
            acceptedContentTypes: ["image/png", "image/jpeg", "image/webp"]
        )
    }

    private func makeImageData(type: UTType) throws -> Data {
        let pixels = Data([0x0C, 0x66, 0xE4, 0xFF])
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let image = try XCTUnwrap(CGImage(
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
