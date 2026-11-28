import PDFKit
import UIKit
import XCTest
@testable import PdfVocab

final class LinkOutlinePolicyTests: XCTestCase {
    @MainActor
    func testOriginalDenseIndexProjectsAllVisibleLinksThroughZoomAndRotation() async throws {
        guard let url = Bundle(for: Self.self).url(forResource: "OpenStax-CalculusVolume1-OP", withExtension: "pdf") else {
            throw XCTSkip("The reader-tools workflow fetches the original PDF.")
        }
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 871))
        let links = page.annotations.filter { $0.type == "Link" }.map(\.bounds)
        XCTAssertEqual(links.count, 216)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        let view = VocabPDFView(frame: window.bounds)
        controller.view = view
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        view.displayMode = .singlePage
        view.document = document
        view.go(to: page)
        view.autoScales = true
        view.layoutDocumentView()
        try await Task.sleep(for: .milliseconds(200))

        func verifyVisibleOutlines() throws -> Int {
            view.refreshLinkOutlines()
            let viewport = view.convert(view.bounds, to: page)
            let expected = links.filter { viewport.intersects($0) }.map { view.convert($0, from: page) }
            let shape = try XCTUnwrap(view.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.last)
            let path = try XCTUnwrap(shape.path)
            var actual: [CGRect] = []
            var corners: [CGPoint] = []
            path.applyWithBlock { element in
                switch element.pointee.type {
                case .moveToPoint, .addLineToPoint: corners.append(element.pointee.points[0])
                case .closeSubpath:
                    let x = corners.map(\.x), y = corners.map(\.y)
                    if let left = x.min(), let top = y.min(), let right = x.max(), let bottom = y.max() {
                        actual.append(CGRect(x: left, y: top, width: right - left, height: bottom - top))
                    }
                    corners.removeAll(keepingCapacity: true)
                default: XCTFail("Link outlines should contain rectangles only")
                }
            }
            XCTAssertEqual(actual.count, expected.count)
            for (rect, reference) in zip(actual, expected) {
                XCTAssertEqual(rect.minX, reference.minX, accuracy: 0.5)
                XCTAssertEqual(rect.minY, reference.minY, accuracy: 0.5)
                XCTAssertEqual(rect.width, reference.width, accuracy: 0.5)
                XCTAssertEqual(rect.height, reference.height, accuracy: 0.5)
            }
            return actual.count
        }

        XCTAssertGreaterThan(try verifyVisibleOutlines(), 160)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "openstax-index-all-link-outlines"
        attachment.lifetime = .keepAlways
        add(attachment)

        page.rotation = 90
        view.autoScales = false
        view.scaleFactor *= 1.2
        view.layoutDocumentView()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertGreaterThan(try verifyVisibleOutlines(), 0)
        XCTAssertEqual(page.annotations.filter { $0.type == "Link" }.count, 216)
    }
}
