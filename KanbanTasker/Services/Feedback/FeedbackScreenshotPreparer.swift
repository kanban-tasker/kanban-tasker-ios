import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct FeedbackScreenshotDraft: Identifiable, Equatable, Sendable {
    var id: UUID
    var fileURL: URL
    var fileName: String
    var contentType: String
    var sizeBytes: Int64
    var sha256: String
    var previewData: Data?

    func descriptor(displayOrder: Int) -> FeedbackScreenshotDescriptor {
        FeedbackScreenshotDescriptor(
            clientAttachmentId: id,
            displayOrder: displayOrder,
            fileName: fileName,
            contentType: contentType,
            sizeBytes: sizeBytes,
            sha256: sha256
        )
    }
}

enum FeedbackScreenshotPreparationError: LocalizedError, Equatable {
    case invalidImage
    case unsupportedType
    case imageTooLarge(Int64)
    case unableToFitImage

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            "That screenshot could not be read as an image."
        case .unsupportedType:
            "Choose a PNG, JPEG, or WebP image."
        case .imageTooLarge(let limit):
            "Each screenshot must be \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)) or smaller."
        case .unableToFitImage:
            "That screenshot could not be prepared within the upload limit."
        }
    }
}

actor FeedbackScreenshotPreparer {
    private let fileManager: FileManager
    private let directory: URL

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.directory = fileManager.temporaryDirectory
            .appendingPathComponent("KanbanTasker-Feedback", isDirectory: true)
    }

    func preparePhotoData(
        _ data: Data,
        suggestedFileName: String?,
        config: FeedbackScreenshotConfig,
        id: UUID = UUID()
    ) throws -> FeedbackScreenshotDraft {
        try prepare(
            data: data,
            suggestedFileName: suggestedFileName,
            config: config,
            mayReencodeToFit: true,
            id: id
        )
    }

    func prepareFile(
        at sourceURL: URL,
        config: FeedbackScreenshotConfig,
        id: UUID = UUID()
    ) throws -> FeedbackScreenshotDraft {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: sourceURL, options: [.mappedIfSafe])
        return try prepare(
            data: data,
            suggestedFileName: sourceURL.lastPathComponent,
            config: config,
            mayReencodeToFit: false,
            id: id
        )
    }

    func removeTemporaryFile(for draft: FeedbackScreenshotDraft) {
        try? fileManager.removeItem(at: draft.fileURL)
    }

    func removeTemporaryFiles(for drafts: [FeedbackScreenshotDraft]) {
        for draft in drafts {
            try? fileManager.removeItem(at: draft.fileURL)
        }
    }

    private func prepare(
        data: Data,
        suggestedFileName: String?,
        config: FeedbackScreenshotConfig,
        mayReencodeToFit: Bool,
        id: UUID
    ) throws -> FeedbackScreenshotDraft {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let sourceType = CGImageSourceGetType(source) as String?
        else {
            throw FeedbackScreenshotPreparationError.invalidImage
        }

        let actualType = UTType(sourceType)
        let actualContentType = actualType?.preferredMIMEType?.lowercased()
        let acceptedTypes = config.effectiveAcceptedContentTypes
        let isAccepted = actualContentType.map(acceptedTypes.contains) == true
        let maxBytes = config.effectiveMaxImageSizeBytes

        let preparedData: Data
        let contentType: String
        let fileExtension: String

        if isAccepted, Int64(data.count) <= maxBytes {
            preparedData = data
            contentType = actualContentType!
            fileExtension = actualType?.preferredFilenameExtension ?? Self.extensionForContentType(contentType)
        } else if mayReencodeToFit, acceptedTypes.contains("image/jpeg") {
            preparedData = try Self.makeJPEG(from: source, maxBytes: maxBytes)
            contentType = "image/jpeg"
            fileExtension = "jpg"
        } else if !isAccepted {
            throw FeedbackScreenshotPreparationError.unsupportedType
        } else {
            throw FeedbackScreenshotPreparationError.imageTooLarge(maxBytes)
        }

        guard Int64(preparedData.count) <= maxBytes else {
            throw FeedbackScreenshotPreparationError.imageTooLarge(maxBytes)
        }

        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let baseName = Self.safeBaseName(suggestedFileName) ?? "Screenshot"
        let fileName = "\(baseName).\(fileExtension)"
        let destination = directory.appendingPathComponent("\(id.uuidString)-\(fileName)")
        try preparedData.write(to: destination, options: [.atomic])

        return FeedbackScreenshotDraft(
            id: id,
            fileURL: destination,
            fileName: fileName,
            contentType: contentType,
            sizeBytes: Int64(preparedData.count),
            sha256: SHA256.hash(data: preparedData).map { String(format: "%02x", $0) }.joined(),
            previewData: Self.makePreview(from: preparedData)
        )
    }

    private static func makeJPEG(from source: CGImageSource, maxBytes: Int64) throws -> Data {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 2_048
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 2_048
        var maxPixelSize = max(max(width, height), 320)

        while maxPixelSize >= 320 {
            guard let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ] as CFDictionary
            ) else {
                throw FeedbackScreenshotPreparationError.invalidImage
            }

            for quality in stride(from: 0.9, through: 0.45, by: -0.1) {
                if let encoded = encodeJPEG(image, quality: quality), Int64(encoded.count) <= maxBytes {
                    return encoded
                }
            }
            maxPixelSize = Int(Double(maxPixelSize) * 0.82)
        }
        throw FeedbackScreenshotPreparationError.unableToFitImage
    }

    private static func makePreview(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 240
                ] as CFDictionary
              )
        else { return nil }
        return encodeJPEG(image, quality: 0.75)
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private static func safeBaseName(_ fileName: String?) -> String? {
        guard let fileName else { return nil }
        let base = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : String(base.prefix(120))
    }

    private static func extensionForContentType(_ contentType: String) -> String {
        switch contentType {
        case "image/png": "png"
        case "image/webp": "webp"
        default: "jpg"
        }
    }
}
