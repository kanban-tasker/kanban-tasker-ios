import Foundation

struct FeedbackScreenshotConfig: Codable, Equatable, Sendable {
    var enabled: Bool
    var available: Bool
    var maxImages: Int
    var maxImageSizeBytes: Int64
    var maxTotalSizeBytes: Int64
    var acceptedContentTypes: [String]

    static let unavailable = FeedbackScreenshotConfig(
        enabled: false,
        available: false,
        maxImages: 3,
        maxImageSizeBytes: 5 * 1_024 * 1_024,
        maxTotalSizeBytes: 15 * 1_024 * 1_024,
        acceptedContentTypes: ["image/png", "image/jpeg", "image/webp"]
    )

    nonisolated var effectiveMaxImages: Int { maxImages > 0 ? min(maxImages, 3) : 3 }
    nonisolated var supportsUploads: Bool { enabled && available }
    nonisolated var effectiveMaxImageSizeBytes: Int64 {
        maxImageSizeBytes > 0 ? maxImageSizeBytes : 5 * 1_024 * 1_024
    }
    nonisolated var effectiveMaxTotalSizeBytes: Int64 {
        maxTotalSizeBytes > 0 ? maxTotalSizeBytes : 15 * 1_024 * 1_024
    }
    nonisolated var effectiveAcceptedContentTypes: Set<String> {
        let supported = Set(["image/png", "image/jpeg", "image/webp"])
        let configured = Set(acceptedContentTypes.map { $0.lowercased() }).intersection(supported)
        return configured.isEmpty ? supported : configured
    }
}

struct FeedbackScreenshotDescriptor: Codable, Equatable, Sendable {
    var clientAttachmentId: UUID
    var displayOrder: Int
    var fileName: String
    var contentType: String
    var sizeBytes: Int64
    var sha256: String
}

struct CreateFeedbackSubmissionRequest: Encodable, Equatable, Sendable {
    var category: String
    var message: String
    var canContact: Bool
    var workspaceId: Int?
    var clientKind: String?
    var appVersion: String?
    var pageOrView: String?
    var osOrBrowser: String?
    var clientSubmissionId: UUID
    var screenshots: [FeedbackScreenshotDescriptor]
}

struct FeedbackScreenshotUploadSession: Codable, Equatable, Sendable {
    var attachmentId: Int64
    var clientAttachmentId: UUID
    var displayOrder: Int
    var fileName: String
    var uploadUrl: URL
    var expiresAt: Date
    var requiredHeaders: [String: String]
}

struct FeedbackSubmission: Codable, Equatable, Sendable {
    var feedbackId: Int64
    var clientSubmissionId: UUID
    var submissionState: String
    var uploads: [FeedbackScreenshotUploadSession]
}

struct UserFeedbackAttachment: Codable, Identifiable, Equatable, Sendable {
    var id: Int64
    var clientAttachmentId: UUID
    var displayOrder: Int
    var fileName: String
    var contentType: String
    var sizeBytes: Int64
    var width: Int
    var height: Int
    var uploadState: String
    var retentionExpiresAt: Date
    var expiredAt: Date?
}
