import Foundation

/// A location in an immutable document identified by its imported content hash.
struct ReaderSourceLocation: Codable, Hashable, Identifiable {
    struct Box: Codable, Hashable {
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let height: CGFloat

        init(_ rect: CGRect) {
            x = rect.origin.x
            y = rect.origin.y
            width = rect.size.width
            height = rect.size.height
        }

        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    enum Region: Codable, Hashable {
        case page
        case pageRects([Box])
        case cropFraction(Box)
    }

    let docSha: String
    let page: Int
    let region: Region
    var id: Self { self }

    init(docSha: String, page: Int, region: Region = .page) {
        self.docSha = docSha
        self.page = page
        self.region = region
    }

    /// Adapts historical vocabulary and OCR-search rectangles from the existing storage schema.
    init(docSha: String, page: Int, rectsJSON: String?) {
        let boxes = rectsJSON.map(VocabStore.rectsFromJSON)?.filter(Self.isValid).map(Box.init) ?? []
        self.init(docSha: docSha, page: page, region: boxes.isEmpty ? .page : .pageRects(boxes))
    }

    func matches(documentSHA: String, pageCount: Int) -> Bool {
        !docSha.isEmpty && docSha == documentSHA && page >= 0 && page < pageCount
    }

    func pageRectangles(cropBox: CGRect, displayBox: CGRect) -> [CGRect] {
        guard Self.isValid(displayBox) else { return [] }
        let rects: [CGRect]
        switch region {
        case .page:
            return []
        case .pageRects(let boxes):
            rects = boxes.map(\.rect)
        case .cropFraction(let box):
            guard Self.isValid(cropBox), Self.isValid(box.rect) else { return [] }
            let unit = box.rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard Self.isValid(unit) else { return [] }
            rects = [CGRect(x: cropBox.minX + unit.minX * cropBox.width,
                            y: cropBox.minY + unit.minY * cropBox.height,
                            width: unit.width * cropBox.width, height: unit.height * cropBox.height)]
        }
        return rects.filter(Self.isValid).map { $0.intersection(displayBox) }.filter(Self.isValid)
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite &&
            rect.size.width.isFinite && rect.size.height.isFinite && rect.size.width > 0 && rect.size.height > 0
    }
}
