import Foundation
import Observation

enum FeedbackSubmissionPhase: Equatable, Sendable {
    case idle
    case preparing
    case creating
    case uploading(current: Int, total: Int, progress: Double)
    case verifying

    var isWorking: Bool { self != .idle }

    var statusText: String? {
        switch self {
        case .idle: nil
        case .preparing: "Preparing screenshots…"
        case .creating: "Preparing feedback…"
        case .uploading(let current, let total, _): "Uploading screenshot \(current) of \(total)…"
        case .verifying: "Verifying screenshots…"
        }
    }
}

@MainActor
@Observable
final class FeedbackSubmissionCoordinator {
    private(set) var config = FeedbackScreenshotConfig.unavailable
    private(set) var screenshots: [FeedbackScreenshotDraft] = []
    private(set) var phase: FeedbackSubmissionPhase = .idle
    private(set) var isLoadingConfig = false
    private(set) var didLoadConfig = false
    var errorMessage: String?

    @ObservationIgnored private let api: any KanbanAPIProviding
    @ObservationIgnored private let preparer: FeedbackScreenshotPreparer
    @ObservationIgnored private let transferClient: DirectBlobTransferClient
    @ObservationIgnored private var clientSubmissionId = UUID()
    @ObservationIgnored private var feedbackId: Int64?

    init(
        api: any KanbanAPIProviding,
        preparer: FeedbackScreenshotPreparer = FeedbackScreenshotPreparer(),
        transferClient: DirectBlobTransferClient = DirectBlobTransferClient()
    ) {
        self.api = api
        self.preparer = preparer
        self.transferClient = transferClient
    }

    var totalSizeBytes: Int64 { screenshots.reduce(0) { $0 + $1.sizeBytes } }
    var remainingSlots: Int { max(0, config.effectiveMaxImages - screenshots.count) }
    var canAddScreenshots: Bool { config.supportsUploads && remainingSlots > 0 && !phase.isWorking }

    func loadConfig() async {
        guard !isLoadingConfig else { return }
        isLoadingConfig = true
        defer {
            isLoadingConfig = false
            didLoadConfig = true
        }
        do {
            config = try await api.getFeedbackScreenshotConfig()
        } catch {
            config = .unavailable
            #if DEBUG
            print("Feedback screenshot config unavailable: \(error)")
            #endif
        }
    }

    func payloadDidChange() {
        guard !phase.isWorking else { return }
        invalidateSubmission()
    }

    func addPhotoData(_ data: Data, suggestedFileName: String?) async {
        guard canAddScreenshots else { return }
        phase = .preparing
        errorMessage = nil
        defer { phase = .idle }
        do {
            let draft = try await preparer.preparePhotoData(
                data,
                suggestedFileName: suggestedFileName,
                config: config
            )
            try append(draft)
        } catch {
            errorMessage = Self.selectionMessage(for: error)
        }
    }

    func addFiles(_ urls: [URL]) async {
        guard canAddScreenshots else { return }
        phase = .preparing
        errorMessage = nil
        defer { phase = .idle }

        for url in urls.prefix(remainingSlots) {
            do {
                let draft = try await preparer.prepareFile(at: url, config: config)
                try append(draft)
            } catch {
                errorMessage = Self.selectionMessage(for: error)
                break
            }
        }
    }

    func removeScreenshot(_ id: UUID) {
        guard !phase.isWorking, let index = screenshots.firstIndex(where: { $0.id == id }) else { return }
        let draft = screenshots.remove(at: index)
        Task { await preparer.removeTemporaryFile(for: draft) }
        invalidateSubmission()
    }

    func moveScreenshot(_ id: UUID, by offset: Int) {
        guard !phase.isWorking,
              let sourceIndex = screenshots.firstIndex(where: { $0.id == id })
        else { return }
        let destinationIndex = sourceIndex + offset
        guard screenshots.indices.contains(destinationIndex) else { return }
        screenshots.swapAt(sourceIndex, destinationIndex)
        invalidateSubmission()
    }

    func submit(baseRequest: SubmitUserFeedbackRequest) async throws -> UserFeedback {
        guard !phase.isWorking else { throw CancellationError() }
        errorMessage = nil
        phase = .creating

        do {
            let request = CreateFeedbackSubmissionRequest(
                category: baseRequest.category,
                message: baseRequest.message,
                canContact: baseRequest.canContact,
                workspaceId: baseRequest.workspaceId,
                clientKind: baseRequest.clientKind,
                appVersion: baseRequest.appVersion,
                pageOrView: baseRequest.pageOrView,
                osOrBrowser: baseRequest.osOrBrowser,
                clientSubmissionId: clientSubmissionId,
                screenshots: Self.submissionDescriptors(for: screenshots)
            )
            let submission = try await api.createFeedbackSubmission(request)
            feedbackId = submission.feedbackId

            let sessions = Dictionary(uniqueKeysWithValues: submission.uploads.map { ($0.clientAttachmentId, $0) })
            for (index, screenshot) in screenshots.enumerated() {
                try Task.checkCancellation()
                guard let uploadSession = sessions[screenshot.id] else {
                    throw FeedbackSubmissionClientError.missingUploadSession
                }
                phase = .uploading(current: index + 1, total: screenshots.count, progress: 0)
                _ = try await transferClient.upload(
                    fileURL: screenshot.fileURL,
                    sizeBytes: screenshot.sizeBytes,
                    contentType: screenshot.contentType,
                    uploadURL: uploadSession.uploadUrl,
                    requiredHeaders: uploadSession.requiredHeaders
                ) { [weak self] progress in
                    Task { @MainActor in
                        guard let self else { return }
                        self.phase = .uploading(
                            current: index + 1,
                            total: self.screenshots.count,
                            progress: progress
                        )
                    }
                }
            }

            phase = .verifying
            let feedback = try await api.completeFeedbackSubmission(submission.feedbackId)
            phase = .idle
            feedbackId = nil
            clientSubmissionId = UUID()
            let completedDrafts = screenshots
            screenshots = []
            Task { await preparer.removeTemporaryFiles(for: completedDrafts) }
            return feedback
        } catch {
            phase = .idle
            if Self.isTerminal(error) {
                feedbackId = nil
                clientSubmissionId = UUID()
            }
            if !(error is CancellationError) {
                errorMessage = Self.submissionMessage(for: error)
            }
            throw error
        }
    }

    func cancelActiveSubmission() async {
        let id = feedbackId
        feedbackId = nil
        clientSubmissionId = UUID()
        phase = .idle
        guard let id else { return }
        try? await api.cancelFeedbackSubmission(id)
    }

    func cleanup() async {
        if phase.isWorking || feedbackId != nil {
            await cancelActiveSubmission()
        }
        await preparer.removeTemporaryFiles(for: screenshots)
    }

    private func append(_ draft: FeedbackScreenshotDraft) throws {
        guard screenshots.count < config.effectiveMaxImages else {
            Task { await preparer.removeTemporaryFile(for: draft) }
            throw FeedbackSubmissionClientError.tooManyImages(config.effectiveMaxImages)
        }
        guard !screenshots.contains(where: { $0.sha256 == draft.sha256 }) else {
            Task { await preparer.removeTemporaryFile(for: draft) }
            throw FeedbackSubmissionClientError.duplicateImage
        }
        guard totalSizeBytes + draft.sizeBytes <= config.effectiveMaxTotalSizeBytes else {
            Task { await preparer.removeTemporaryFile(for: draft) }
            throw FeedbackSubmissionClientError.totalTooLarge(config.effectiveMaxTotalSizeBytes)
        }
        screenshots.append(draft)
        invalidateSubmission()
    }

    private func invalidateSubmission() {
        clientSubmissionId = UUID()
        guard let id = feedbackId else { return }
        feedbackId = nil
        Task { try? await api.cancelFeedbackSubmission(id) }
    }

    static func submissionDescriptors(
        for screenshots: [FeedbackScreenshotDraft]
    ) -> [FeedbackScreenshotDescriptor] {
        screenshots.enumerated().map { index, draft in
            // The feedback API uses a one-based display order. Sending zero for the
            // first item causes the backend to normalize it to one, colliding with
            // the second item's order in a multi-image submission.
            draft.descriptor(displayOrder: index + 1)
        }
    }

    private static func isTerminal(_ error: Error) -> Bool {
        guard let code = (error as? APIError)?.problemCode else { return false }
        return [
            "feedback_submission_conflict",
            "feedback_submission_closed",
            "feedback_upload_expired",
            "invalid_feedback_image",
            "duplicate_feedback_image",
            "feedback_image_too_large",
            "feedback_images_too_large"
        ].contains(code)
    }

    private static func selectionMessage(for error: Error) -> String {
        if let error = error as? LocalizedError, let message = error.errorDescription {
            return message
        }
        return APIError.userFacingMessage(for: error)
    }

    private static func submissionMessage(for error: Error) -> String {
        if let apiError = error as? APIError {
            switch apiError.problemCode {
            case "feedback_images_unavailable":
                return "Screenshot uploads are temporarily unavailable. Remove the screenshots to send text-only feedback."
            case "feedback_upload_expired", "feedback_submission_closed":
                return "The screenshot upload session expired. Try sending again."
            case "invalid_feedback_image":
                return "One of the screenshots could not be verified. Remove it or choose another image."
            case "duplicate_feedback_image":
                return "The same screenshot was selected more than once."
            case "feedback_image_too_large", "feedback_images_too_large":
                return "The selected screenshots exceed the upload size limit."
            default:
                return APIError.userFacingMessage(for: apiError)
            }
        }
        if error is FeedbackSubmissionClientError {
            return error.localizedDescription
        }
        return APIError.userFacingMessage(for: error)
    }
}

enum FeedbackSubmissionClientError: LocalizedError, Equatable {
    case tooManyImages(Int)
    case duplicateImage
    case totalTooLarge(Int64)
    case missingUploadSession

    var errorDescription: String? {
        switch self {
        case .tooManyImages(let maximum):
            "You can attach up to \(maximum) screenshots."
        case .duplicateImage:
            "That screenshot is already attached."
        case .totalTooLarge(let maximum):
            "Screenshots can total up to \(ByteCountFormatter.string(fromByteCount: maximum, countStyle: .file))."
        case .missingUploadSession:
            "A screenshot upload could not be started. Try sending again."
        }
    }
}
