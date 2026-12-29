import Foundation
import Observation

struct WorkspaceExportPackage: Identifiable, Equatable, Sendable {
    let id = UUID()
    var fileURL: URL
    var fileName: String
}

enum WorkspaceExportProgress: Equatable, Sendable {
    case idle
    case waiting
    case packaging
    case downloading
    case ready
    case failed(String)
    case canceled

    var message: String? {
        switch self {
        case .idle, .ready, .canceled: nil
        case .waiting: "Waiting to export..."
        case .packaging: "Packaging workspace..."
        case .downloading: "Downloading export..."
        case .failed(let message): message
        }
    }

    var isWorking: Bool {
        switch self {
        case .waiting, .packaging, .downloading: true
        default: false
        }
    }
}

actor WorkspaceExportDownloadClient {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func download(from url: URL, suggestedFileName: String) async throws -> WorkspaceExportPackage {
        var lastError: (any Error)?
        for attempt in 0..<3 {
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = 120
                let (temporaryURL, response) = try await session.download(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw WorkspaceExportError.downloadFailed
                }

                let fileName = Self.sanitizedFileName(suggestedFileName)
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    .appendingPathComponent(fileName)
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
                return WorkspaceExportPackage(fileURL: destination, fileName: fileName)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                guard attempt < 2 else { break }
                try await Task.sleep(for: .milliseconds(350 * (attempt + 1)))
            }
        }
        throw lastError ?? WorkspaceExportError.downloadFailed
    }

    func remove(_ package: WorkspaceExportPackage) {
        try? FileManager.default.removeItem(at: package.fileURL.deletingLastPathComponent())
    }

    nonisolated static func sanitizedFileName(_ proposedName: String) -> String {
        let trimmed = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)
        let parts = trimmed.components(separatedBy: invalid).filter { !$0.isEmpty }
        var result = parts.joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEmpty { result = "Kanban-Workspace-Export.zip" }
        if result.lowercased().hasSuffix(".zip") { result.removeLast(4) }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        var stem = ""
        for character in result.prefix(176) {
            guard stem.utf8.count + character.utf8.count <= 240 else { break }
            stem.append(character)
        }
        return (stem.isEmpty ? "Kanban-Workspace-Export" : stem) + ".zip"
    }
}

@MainActor
@Observable
final class WorkspaceExportCoordinator {
    private(set) var progress: WorkspaceExportProgress = .idle
    private(set) var job: WorkspaceExportJob?
    var package: WorkspaceExportPackage?

    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private let downloader: WorkspaceExportDownloadClient
    @ObservationIgnored private var api: KanbanAPIProviding?

    init(downloader: WorkspaceExportDownloadClient = WorkspaceExportDownloadClient()) {
        self.downloader = downloader
    }

    func start(workspace: Workspace, api: KanbanAPIProviding) {
        guard progress == .idle else { return }
        cleanupPackage()
        self.api = api
        progress = .waiting
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                var current = try await api.createWorkspaceExport(workspace.id)
                guard !Task.isCancelled else { return }
                job = current
                while !Task.isCancelled {
                    switch current.state {
                    case .queued:
                        progress = .waiting
                    case .processing:
                        progress = .packaging
                    case .completed:
                        progress = .downloading
                        let link = try await api.getWorkspaceExportDownloadLink(current.id)
                        guard !Task.isCancelled else { return }
                        let download = try await downloader.download(from: link.url, suggestedFileName: link.fileName)
                        guard !Task.isCancelled else {
                            await downloader.remove(download)
                            return
                        }
                        package = download
                        progress = .ready
                        operation = nil
                        return
                    case .failed:
                        throw WorkspaceExportError.backend(current.errorMessage ?? "Workspace export failed. Please try again.")
                    case .canceled:
                        progress = .canceled
                        operation = nil
                        return
                    case .expired:
                        throw WorkspaceExportError.backend("This workspace export expired. Start a new export and try again.")
                    case .unknown:
                        throw WorkspaceExportError.backend("The workspace export returned an unknown status.")
                    }
                    try await Task.sleep(for: .milliseconds(750))
                    current = try await api.getWorkspaceExport(current.id)
                    guard !Task.isCancelled else { return }
                    job = current
                }
            } catch is CancellationError {
                guard !Task.isCancelled else { return }
                progress = .canceled
            } catch {
                guard !Task.isCancelled else { return }
                progress = .failed(APIError.userFacingMessage(for: error))
            }
            operation = nil
        }
    }

    func cancel() async {
        operation?.cancel()
        operation = nil
        progress = .canceled
        if let job, job.state == .queued || job.state == .processing {
            try? await api?.cancelWorkspaceExport(job.id)
        }
    }

    func reset() {
        operation?.cancel()
        operation = nil
        cleanupPackage()
        job = nil
        progress = .idle
        api = nil
    }

    func cleanupPackage() {
        guard let package else { return }
        self.package = nil
        Task { await downloader.remove(package) }
    }
}

private enum WorkspaceExportError: LocalizedError {
    case downloadFailed
    case backend(String)

    var errorDescription: String? {
        switch self {
        case .downloadFailed: "The workspace export could not be downloaded. Please try again."
        case .backend(let message): message
        }
    }
}

#if os(macOS)
enum WorkspaceExportFileSaver {
    // Copy next to the destination first, so a failed copy leaves the previous backup intact.
    nonisolated static func save(from source: URL, to destination: URL) throws {
        let files = FileManager.default
        if !files.fileExists(atPath: destination.path) {
            try files.copyItem(at: source, to: destination)
            return
        }
        let directory = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true
        )
        defer { try? files.removeItem(at: directory) }
        let staged = directory.appendingPathComponent("workspace.zip")
        try files.copyItem(at: source, to: staged)
        _ = try files.replaceItemAt(destination, withItemAt: staged)
    }
}
#endif
