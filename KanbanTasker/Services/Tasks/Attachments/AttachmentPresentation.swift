import Foundation

nonisolated enum AttachmentSize {
    static func label(_ bytes: Int64, locale: Locale = .autoupdatingCurrent) -> String {
        let units: ByteCountFormatStyle.Units = bytes < 1_000 ? .bytes : [.kb, .mb, .gb]
        return bytes.formatted(.byteCount(style: .file, allowedUnits: units, spellsOutZero: false).locale(locale))
    }
}

/// The presentation owns this file. Identically named downloads never share a directory.
nonisolated final class AttachmentPreviewFile: Identifiable, Sendable {
    let url: URL

    static func validateDownload(_ download: URL, response: URLResponse, expectedBytes: Int64) throws {
        // Preview and Share request a full blob, never a byte range. A 204,
        // truncated success, or storage error must not become a user file.
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let size = try FileManager.default.attributesOfItem(atPath: download.path)[.size] as? NSNumber,
              size.int64Value == expectedBytes else { throw URLError(.badServerResponse) }
    }

    init(download: URL, displayName: String, downloadName: String) throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let name = Self.fileName(displayName: displayName, downloadName: downloadName)
        url = folder.appending(component: name, directoryHint: .notDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        do {
            try manager.moveItem(at: download, to: url)
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    // SwiftUI may retain an old view value after Quick Look dismisses.
    // Remove only this presentation's directory; deinit covers abandoned opens.
    func discard() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    deinit { discard() }

    static func fileName(displayName: String, downloadName: String) -> String {
        // Treat both names as untrusted. Keep a single visible component and the
        // download link's extension (the same Quick Look type as before).
        func leaf(_ value: String) -> String {
            let last = value.components(separatedBy: CharacterSet(charactersIn: "/\\")).last ?? ""
            return String(last.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != ":" })
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        }
        let original = leaf(displayName)
        let server = leaf(downloadName)
        let name = original.isEmpty ? server : original
        let serverExtension = (server as NSString).pathExtension
        let ext = serverExtension.isEmpty ? (name as NSString).pathExtension : serverExtension
        let suffix = ext.isEmpty || ext.utf8.count > 32 ? "" : "." + ext
        let base = (name as NSString).deletingPathExtension
        var stem = ""
        for character in base {
            guard stem.utf8.count + character.utf8.count + suffix.utf8.count <= 240 else { break }
            stem.append(character)
        }
        return (stem.isEmpty ? "Attachment" : stem) + suffix
    }
}
