import Foundation
import XCTest
@testable import KanbanTasker

final class AttachmentPresentationTests: XCTestCase {
    @MainActor
    func testAbandonedPickerBatchReleasesOnlyItsOwnTemporaryFiles() throws {
        let data = Data("photo".utf8)
        let name = "folder/../same.png"
        let other = try StagedAttachmentUpload(data: data, fileName: name, contentType: "image/png")
        let missing = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        var abandoned: URL?
        @MainActor func stageBatch() throws -> [StagedAttachmentUpload] {
            let first = try StagedAttachmentUpload(data: data, fileName: name, contentType: "image/png")
            abandoned = first.source.fileURL
            XCTAssertNotEqual(first.source.fileURL, other.source.fileURL)
            XCTAssertEqual(first.source.fileName, name)
            XCTAssertEqual(first.source.sizeBytes, Int64(data.count))
            return [first, try StagedAttachmentUpload(copying: missing, fileName: name, contentType: "image/png")]
        }
        XCTAssertThrowsError(try stageBatch())
        let directory = try XCTUnwrap(abandoned).deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(try Data(contentsOf: other.source.fileURL), data)
    }

    func testSmallAttachmentsShowExactLocalizedBytes() {
        let locale = Locale(identifier: "en_US")
        for count: Int64 in [0, 1, 52, 499, 999] {
            let label = AttachmentSize.label(count, locale: locale)
            XCTAssertEqual(label.split(whereSeparator: \.isWhitespace).map(String.init),
                           [String(count), count == 1 ? "byte" : "bytes"])
        }
        for count: Int64 in [1_000, 1_234_567, 2_000_000_000] {
            XCTAssertEqual(AttachmentSize.label(count, locale: locale),
                           count.formatted(.byteCount(style: .file, allowedUnits: [.kb, .mb, .gb]).locale(locale)))
        }
    }

    func testReadableLeafNamesKeepDownloadTypeAndDoNotInterpretPaths() {
        let cases = [
            ("Release #1 – café 50%.pdf", "storage.pdf", "Release #1 – café 50%.pdf"),
            ("../../folder\\Status.txt", "object.txt", "Status.txt"),
            ("Resume.exe", "safe.pdf", "Resume.pdf"),
            ("report", "file.txt", "report.txt"),
            ("Draft 1.txt", "object", "Draft 1.txt"),
            ("foo/\u{0301}folder/status.txt", "object.txt", "status.txt"),
            ("../..", "/file.txt", "file.txt"),
            ("..", ".", "Attachment"),
            (".bad:\u{202E}name\u{0}.txt", "meta.txt", "badname.txt"),
            ("README", "README", "README")
        ]
        for (display, download, expected) in cases {
            XCTAssertEqual(AttachmentPreviewFile.fileName(displayName: display, downloadName: download), expected)
        }
        let longName = String(repeating: "🗂️", count: 140) + ".zip"
        let bounded = AttachmentPreviewFile.fileName(displayName: longName, downloadName: "data.zip")
        XCTAssertTrue(bounded.hasSuffix(".zip"))
        XCTAssertLessThanOrEqual(bounded.utf8.count, 240)
    }

    func testOnlyCompleteDownloadsCanBePreviewedOrShared() throws {
        let file = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let url = try XCTUnwrap(URL(string: "https://storage.example.test/attachment"))
        func validate(_ status: Int, _ bytes: Int64) throws {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            try AttachmentPreviewFile.validateDownload(file, response: response, expectedBytes: bytes)
        }
        try Data().write(to: file, options: .withoutOverwriting)
        XCTAssertNoThrow(try validate(200, 0))
        XCTAssertThrowsError(try validate(204, 0))
        XCTAssertThrowsError(try validate(200, 7))
        try Data("fixture".utf8).write(to: file)
        XCTAssertNoThrow(try validate(200, 7))
        XCTAssertThrowsError(try validate(200, 8))
        XCTAssertThrowsError(try validate(206, 7))
        XCTAssertThrowsError(try validate(403, 7))
        let nonHTTP = URLResponse(url: url, mimeType: nil, expectedContentLength: 7, textEncodingName: nil)
        XCTAssertThrowsError(try AttachmentPreviewFile.validateDownload(file, response: nonHTTP, expectedBytes: 7))
    }

    func testPreviewFilesAreDistinctAndCleanedUpIndividually() throws {
        func makeFile(_ body: String) throws -> AttachmentPreviewFile {
            let source = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            try Data(body.utf8).write(to: source, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: source) }
            return try AttachmentPreviewFile(download: source, displayName: "QA #1.txt", downloadName: "cloud.txt")
        }
        let first = try makeFile("first")
        var second: AttachmentPreviewFile? = try makeFile("second")
        let otherURL = try XCTUnwrap(second?.url)
        XCTAssertEqual(first.url.lastPathComponent, "QA #1.txt")
        XCTAssertEqual(otherURL.lastPathComponent, first.url.lastPathComponent)
        XCTAssertNotEqual(otherURL.deletingLastPathComponent(), first.url.deletingLastPathComponent())
        XCTAssertEqual(try Data(contentsOf: otherURL), Data("second".utf8))
        second = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherURL.deletingLastPathComponent().path))
        XCTAssertEqual(try Data(contentsOf: first.url), Data("first".utf8))
        let retained = first
        let sibling = try makeFile("independent")
        first.discard()
        retained.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: retained.url.deletingLastPathComponent().path))
        XCTAssertEqual(try Data(contentsOf: sibling.url), Data("independent".utf8))
    }
}
