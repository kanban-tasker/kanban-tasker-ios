import Foundation

/// Owns only a private copy made by the picker. A row or a URL is never a
/// deletion capability: UI snapshots can outlive the editor and its retries.
nonisolated final class StagedAttachmentUpload: Sendable {
    let source: AttachmentUploadSource
    private let directory: URL

    convenience init(copying original: URL, fileName: String, contentType: String) throws {
        try self.init(fileName: fileName, contentType: contentType) { destination in
            guard try original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            try FileManager.default.copyItem(at: original, to: destination)
        }
    }

    convenience init(data: Data, fileName: String, contentType: String) throws {
        try self.init(fileName: fileName, contentType: contentType) { destination in
            try data.write(to: destination, options: .withoutOverwriting)
        }
    }

    private init(fileName: String, contentType: String, write: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "KanbanTasker-Upload-" + UUID().uuidString,
                                                            directoryHint: .isDirectory)
        let file = directory.appending(component: "source", directoryHint: .notDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        do {
            try write(file)
            guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                throw CocoaError(.fileReadUnknown)
            }
            self.directory = directory
            source = AttachmentUploadSource(fileURL: file, fileName: fileName,
                                            contentType: contentType, sizeBytes: Int64(size))
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}
