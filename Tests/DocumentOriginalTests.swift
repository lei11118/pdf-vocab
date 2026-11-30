import Foundation
import GRDB
import XCTest
@testable import PdfVocab

final class DocumentOriginalTests: XCTestCase {
    @MainActor
    func testWrongOriginalCannotReplaceLinkAndMatchingOriginalRepairsMissingCopy() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let store = DocumentStore(db: try AppDatabase(url: folder.appendingPathComponent("test.sqlite")))
        let source = folder.appendingPathComponent("original.pdf")
        var contents = HumanReadingAuditFixture.nativePDF()
        contents.append(Data("\n% \(UUID().uuidString)\n".utf8))
        try contents.write(to: source)
        let sha = try DocumentStore.sha256(ofFileAt: source)
        let document = DocumentRecord(sha256: sha, title: "Original PDF",
            fileName: sha + ".pdf", pageCount: 2, hasTextLayer: true, importedAt: Date(),
            lastPage: 1, pageX: 0.2, pageY: 0.4, zoom: 2, zoomAuto: false)
        try store.db.dbQueue.write { try document.insert($0) }
        defer { try? store.delete(document) }

        XCTAssertTrue(try store.linkOriginal(at: source, for: document))
        let linked = try XCTUnwrap(store.original(for: document))
        XCTAssertEqual(linked.fileName, "original.pdf")
        XCTAssertNotNil(linked.bookmark)
        let copy = try store.pdfURL(for: document)
        XCTAssertEqual(try Data(contentsOf: copy), contents)
        XCTAssertFalse(try store.verifyLinkedOriginal(for: document))
        let verifiedBookmark = try store.original(for: document)?.bookmark

        let wrong = folder.appendingPathComponent("revised.pdf")
        try Data("Changed original".utf8).write(to: wrong)
        XCTAssertThrowsError(try store.linkOriginal(at: wrong, for: document)) { error in
            guard case DocumentOriginalError.differentContents = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try store.original(for: document)?.bookmark, verifiedBookmark)

        try fm.removeItem(at: copy)
        XCTAssertTrue(try store.verifyLinkedOriginal(for: document))
        XCTAssertEqual(try Data(contentsOf: copy), contents)
        XCTAssertEqual(try store.document(sha256: sha)?.readingState, document.readingState)

        try store.unlinkOriginal(for: document)
        XCTAssertNil(try store.original(for: document))
        XCTAssertTrue(fm.fileExists(atPath: copy.path))
    }
}
