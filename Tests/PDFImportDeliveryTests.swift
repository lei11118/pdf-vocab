import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import PdfVocab

final class PDFImportDeliveryTests: XCTestCase {
    @MainActor
    func testProviderCopySurvivesDeliveryAndImportsWithoutRemovingSource() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }

        let source = folder.appendingPathComponent("Physics.pdf")
        var data = HumanReadingAuditFixture.nativePDF()
        data.append(Data("\n% \(UUID().uuidString)\n".utf8))
        try data.write(to: source)
        let provider = NSItemProvider()
        provider.suggestedName = "../Physics.pdf"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [],
                                            visibility: .all) { deliver in
            deliver(source, false, nil)
            return nil
        }

        let failed = NSItemProvider()
        failed.suggestedName = "Unavailable"
        failed.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [],
                                          visibility: .all) { deliver in
            deliver(nil, false, CocoaError(.fileReadNoSuchFile))
            return nil
        }
        let stream = PDFImportDelivery.droppedPDFs([provider, failed])
        var deliveries: [PDFImportDelivery] = []
        for await delivery in stream { deliveries.append(delivery) }
        defer { for delivery in deliveries { if let url = delivery.cleanupURL { try? fm.removeItem(at: url) } } }

        XCTAssertEqual(deliveries.count, 2)
        let success = try XCTUnwrap(deliveries.first { $0.name == "Physics.pdf" })
        let copy = try success.file.get()
        let ownedDirectory = try XCTUnwrap(success.cleanupURL)
        XCTAssertTrue(ownedDirectory.lastPathComponent.hasPrefix("PDFDrop-"))
        XCTAssertEqual(copy, ownedDirectory.appendingPathComponent("Physics.pdf"))
        XCTAssertNotEqual(copy, source)
        XCTAssertEqual(try Data(contentsOf: copy), data)
        let failure = try XCTUnwrap(deliveries.first { $0.name == "Unavailable.pdf" })
        XCTAssertThrowsError(try failure.file.get())
        XCTAssertNil(failure.cleanupURL)

        let store = DocumentStore(db: try AppDatabase(url: folder.appendingPathComponent("import.sqlite")))
        let a = Task.detached { try store.importFile(from: copy) }
        let b = Task.detached { try store.importFile(from: copy) }
        let first = try await a.value
        defer { try? store.delete(first) }
        let second = try await b.value
        XCTAssertEqual(first.sha256, second.sha256)
        XCTAssertEqual(first.fileName, second.fileName)
        XCTAssertEqual(first.readingState, second.readingState)
        XCTAssertEqual(first.title, "Physics")
        XCTAssertEqual(try store.allDocuments().map(\.sha256), [first.sha256])
        XCTAssertEqual(try Data(contentsOf: store.pdfURL(for: first)), data)
        try fm.removeItem(at: ownedDirectory)
        XCTAssertEqual(try Data(contentsOf: source), data)
    }
}
