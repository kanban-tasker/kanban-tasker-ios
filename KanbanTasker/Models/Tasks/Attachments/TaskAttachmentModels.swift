import Foundation

nonisolated struct TaskAttachment: Identifiable, Codable, Equatable, Sendable {
    var id: Int
    var workspaceId: Int?
    var taskId: Int
    var fileName: String
    var originalFileName: String?
    var contentType: String?
    var sizeBytes: Int64
    var uploadStatus: String?
    var isCloudAttachment: Bool?
    var createdAt: Date?
    var completedAt: Date?
    var deletedAt: Date?

    var displayName: String {
        let candidate = originalFileName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate?.isEmpty == false ? candidate! : fileName
    }

    var isActive: Bool {
        uploadStatus?.localizedCaseInsensitiveCompare("active") == .orderedSame
            || completedAt != nil
    }
}

struct CreateAttachmentUploadRequest: Codable, Equatable, Sendable {
    var fileName: String
    var contentType: String
    var sizeBytes: Int64
    var sha256: String?
    var clientUploadId: String?
}

struct CompleteAttachmentUploadRequest: Codable, Equatable, Sendable {
    var sha256: String?
    var eTag: String?
    var sizeBytes: Int64?
}

nonisolated struct AttachmentUploadSession: Codable, Equatable, Sendable {
    var attachment: TaskAttachment
    var uploadUrl: URL?
    var expiresAt: Date?
    var transferMode: String?
    var singleUploadThresholdBytes: Int64?
    var blockSizeBytes: Int64?
    var blockUploadConcurrency: Int?
    var maxFileSizeBytes: Int64?
    var requiredHeaders: [String: String]?

    nonisolated var usesBlockUpload: Bool {
        transferMode?.localizedCaseInsensitiveCompare("block") == .orderedSame
    }

    private enum CodingKeys: String, CodingKey {
        case attachment, uploadUrl, expiresAt, transferMode
        case singleUploadThresholdBytes, blockSizeBytes, blockUploadConcurrency, maxFileSizeBytes, requiredHeaders
    }
}

extension AttachmentUploadSession {
    nonisolated init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        attachment = try values.decode(TaskAttachment.self, forKey: .attachment)
        let rawURL = try values.decodeIfPresent(String.self, forKey: .uploadUrl)
        if let rawURL, !rawURL.isEmpty {
            guard let url = URL(string: rawURL) else {
                throw DecodingError.dataCorruptedError(forKey: .uploadUrl, in: values,
                    debugDescription: "Invalid attachment upload URL.")
            }
            uploadUrl = url
        } else {
            // An idempotent create may return an already-active receipt, with no transfer URL.
            uploadUrl = nil
        }
        expiresAt = try values.decodeIfPresent(Date.self, forKey: .expiresAt)
        transferMode = try values.decodeIfPresent(String.self, forKey: .transferMode)
        singleUploadThresholdBytes = try values.decodeIfPresent(Int64.self, forKey: .singleUploadThresholdBytes)
        blockSizeBytes = try values.decodeIfPresent(Int64.self, forKey: .blockSizeBytes)
        blockUploadConcurrency = try values.decodeIfPresent(Int.self, forKey: .blockUploadConcurrency)
        maxFileSizeBytes = try values.decodeIfPresent(Int64.self, forKey: .maxFileSizeBytes)
        requiredHeaders = try values.decodeIfPresent([String: String].self, forKey: .requiredHeaders)
    }
}

struct AttachmentDownloadLink: Codable, Equatable, Sendable {
    var downloadUrl: URL
    var expiresAt: Date?
    var fileName: String
    var contentType: String?
    var sizeBytes: Int64?
}

struct AttachmentTransferResult: Equatable, Sendable {
    var eTag: String?
    var sizeBytes: Int64
}

enum AttachmentUploadPresentationStatus: String, Codable, Equatable, Sendable {
    case queued
    case uploading
    case verifying
    case complete
    case failed
    case canceled
}

struct AttachmentUploadSource: Identifiable, Equatable, Sendable {
    var id = UUID()
    var fileURL: URL
    var fileName: String
    var contentType: String
    var sizeBytes: Int64
}

struct TaskAttachmentUploadRow: Identifiable, Equatable, Sendable {
    var id = UUID()
    var clientUploadId: String
    var source: AttachmentUploadSource
    var status: AttachmentUploadPresentationStatus
    var progress: Double
    var attachmentId: Int?
    var errorMessage: String?

    var fileName: String { source.fileName }
    var sizeBytes: Int64 { source.sizeBytes }
}
