import PDFKit
import UIKit
import XCTest
@testable import PdfVocab

final class ReaderSourceLocationTests: XCTestCase {
    func testGraphRegionUsesCropOriginAndClipsToVisiblePage() throws {
        let location = ReaderSourceLocation(docSha: "source", page: 1,
            region: .cropFraction(.init(CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))))
        let crop = CGRect(x: 40, y: 60, width: 400, height: 200)
        let display = CGRect(x: 160, y: 40, width: 200, height: 300)

        XCTAssertEqual(location.pageRectangles(cropBox: crop, displayBox: display),
                       [CGRect(x: 160, y: 110, width: 180, height: 100)])
        XCTAssertEqual(try JSONDecoder().decode(ReaderSourceLocation.self, from: JSONEncoder().encode(location)),
                       location)
    }

    func testLegacyRectsPreservePageCoordinates() {
        let rect = CGRect(x: 45, y: 60, width: 22, height: 11)
        let location = ReaderSourceLocation(docSha: "source", page: 0, rectsJSON: VocabStore.rectsToJSON([rect]))
        let page = CGRect(x: 0, y: 0, width: 600, height: 800)
        XCTAssertEqual(location.pageRectangles(cropBox: page, displayBox: page), [rect])
        XCTAssertTrue(location.matches(documentSHA: "source", pageCount: 1))
        XCTAssertFalse(location.matches(documentSHA: "different", pageCount: 1))
        XCTAssertFalse(location.matches(documentSHA: "source", pageCount: 0))
    }

    #if DEBUG
    @MainActor
    func testSourceJumpHighlightsWithoutModifyingPDFAnnotations() throws {
        let document = try XCTUnwrap(PDFDocument(data: HumanReadingAuditFixture.nativePDF()))
        let first = try XCTUnwrap(document.page(at: 0))
        let second = try XCTUnwrap(document.page(at: 1))
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 800, height: 900))
        view.displayMode = .singlePage
        view.document = document
        view.layoutDocumentView()
        view.go(to: first)

        let coordinator = ReaderCoordinator(onPageChanged: { _ in }, onSelectionInfo: { _ in })
        coordinator.pdfView = view
        coordinator.docSha = "source"
        XCTAssertFalse(coordinator.jumpToSource(target: ReaderSourceLocation(docSha: "other", page: 1)))
        XCTAssertFalse(coordinator.jumpToSource(target: ReaderSourceLocation(docSha: "source", page: 2)))
        XCTAssertEqual(view.currentPage, first)

        XCTAssertTrue(coordinator.jumpToSource(target: ReaderSourceLocation(docSha: "source", page: 1)))
        XCTAssertEqual(view.currentPage, second)
        let annotationCount = second.annotations.count
        let rect = CGRect(x: 54, y: 606, width: 80, height: 40)
        XCTAssertTrue(coordinator.jumpToSource(target: ReaderSourceLocation(docSha: "source", page: 1,
            region: .pageRects([.init(rect)]))))
        XCTAssertTrue(view.layer.sublayers?.contains { $0.name == "reader-source-highlight" } == true)
        XCTAssertEqual(second.annotations.count, annotationCount)

        coordinator.dismissSelection()
        XCTAssertFalse(view.layer.sublayers?.contains { $0.name == "reader-source-highlight" } == true)
    }
    #endif
}
