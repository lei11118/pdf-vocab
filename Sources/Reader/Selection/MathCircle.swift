import PDFKit
import UIKit
import Vision

struct MathCircle {
    let path: CGPath
    var bounds: CGRect { path.boundingBoxOfPath }

    /// The original screen samples are validated before projection to the page.
    static func accepts(_ samples: [CGPoint]) -> Bool {
        guard samples.count >= 8, let first = samples.first, let last = samples.last,
              samples.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return false }
        let outline = MathCircle(samples)
        let box = outline.bounds
        let diagonal = hypot(box.width, box.height)
        guard min(box.width, box.height) >= 10, diagonal <= 1_600,
              hypot(first.x - last.x, first.y - last.y) <= min(44, max(13, diagonal * 0.32)) else { return false }
        let twiceArea = zip(samples, samples.dropFirst() + [first]).reduce(CGFloat.zero) { total, pair in
            total + ((pair.0.x - first.x) * (pair.1.y - first.y)
                - (pair.1.x - first.x) * (pair.0.y - first.y))
        }
        return abs(twiceArea) >= box.width * box.height * 0.8
    }

    init(_ samples: [CGPoint]) {
        let outline = CGMutablePath()
        outline.addLines(between: samples)
        outline.closeSubpath()
        path = outline
    }

    func contains(_ point: CGPoint) -> Bool {
        path.contains(point, using: .evenOdd)
    }

    func enclosesCenter(of box: CGRect) -> Bool {
        contains(CGPoint(x: box.midX, y: box.midY))
    }
}

/// Dedicated input recognizer for the active formula tool. Its view is the
/// viewport, so the trace is separate from PDF annotations and saved ink.
final class MathCircleGesture: UIGestureRecognizer {
    var didBegin: ((CGPoint) -> Void)?
    var didTrace: (([CGPoint]) -> Void)?
    var didFinish: (([CGPoint]) -> Void)?
    private var points: [CGPoint] = []
    private var tracked: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard tracked == nil, touches.count == 1, let touch = touches.first,
              let view else {
            state = state == .possible ? .failed : .cancelled
            return
        }
        tracked = touch
        let start = touch.location(in: view)
        points = [start]
        didBegin?(start)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let tracked, touches.contains(tracked), let view else { return }
        for sample in event.coalescedTouches(for: tracked) ?? [tracked] {
            append(sample.location(in: view))
        }
        guard points.count > 1 else { return }
        state = state == .possible ? .began : .changed
        didTrace?(points)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let tracked, touches.contains(tracked), let view else { return }
        append(tracked.location(in: view))
        guard state == .began || state == .changed else { state = .failed; return }
        let trace = points
        state = .ended
        // Applying a selection may disable this gesture in the next view update.
        didFinish?(trace)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = state == .possible ? .failed : .cancelled
    }

    override func reset() {
        super.reset()
        tracked = nil
        points.removeAll(keepingCapacity: true)
        didTrace?([])
    }

    private func append(_ point: CGPoint) {
        guard let previous = points.last, hypot(previous.x - point.x, previous.y - point.y) >= 1.5 else { return }
        if points.count == 512 {
            points = stride(from: 0, to: points.count, by: 2).map { points[$0] }
        }
        points.append(point)
    }
}

/// Recognizes simple scanned expressions and keeps raster output marked for review.
enum ScannedFormulaReading {
    struct FractionRowImage {
        let image: CGImage
        let bounds: CGRect
    }

    struct RecognizedRow: Sendable {
        let text: String
        let bounds: CGRect
        let glyphs: [Glyph]
        let nestedRows: [RecognizedRow]
        let reconstructedLatex: String?

        init(text: String, bounds: CGRect, glyphs: [Glyph], nestedRows: [RecognizedRow] = [], reconstructedLatex: String? = nil) {
            self.text = text
            self.bounds = bounds
            self.glyphs = glyphs
            self.nestedRows = nestedRows
            self.reconstructedLatex = reconstructedLatex
        }

        var latex: String? {
            if nestedRows.count == 2 {
                return ScannedFormulaReading.fractionLatex(numerator: nestedRows[0], denominator: nestedRows[1])
            }
            return reconstructedLatex ?? ScannedFormulaReading.fractionRowLatex(text)
        }

        func applying(_ transform: CGAffineTransform) -> RecognizedRow {
            RecognizedRow(text: text, bounds: bounds.applying(transform), glyphs: glyphs.map {
                Glyph(text: $0.text, bounds: $0.bounds.applying(transform))
            }, nestedRows: nestedRows.map { $0.applying(transform) }, reconstructedLatex: reconstructedLatex)
        }

        struct Glyph: Sendable {
            let text: String
            let bounds: CGRect
        }
    }

    enum Candidate: Sendable {
        case oneLine(RecognizedRow)
        case fraction(numerator: RecognizedRow, denominator: RecognizedRow)
        case uncertain
    }

    static func recognize(in image: CGImage) -> Candidate? {
        guard !Task.isCancelled else { return nil }
        if let fraction = recognizeStackedFraction(in: image) { return fraction }
        if let corrected = ScannedFractionDeskew.correct(image) {
            switch recognizeStackedFraction(in: corrected.image) {
            case .fraction(let numerator, let denominator):
                return .fraction(numerator: numerator.applying(corrected.inverseGeometry),
                                 denominator: denominator.applying(corrected.inverseGeometry))
            default:
                return .uncertain
            }
        }
        guard !Task.isCancelled else { return nil }
        if let radicals = ScannedRadicalLine.separate(in: image) {
            return recognizeRadicalLine(radicals)
        }
        return recognizeSingleLine(in: image)
    }

    private static func recognizeRadicalLine(_ layout: ScannedRadicalLine) -> Candidate {
        guard !Task.isCancelled,
              case .oneLine(let line) = recognizeSingleLine(in: layout.image, allowsCollinearFragments: true)
        else { return .uncertain }
        if let rebuilt = bindRadicals(in: layout, to: line) { return rebuilt }
        guard let corrected = removingRadicalFringe(from: line, layout: layout),
              let rebuilt = bindRadicals(in: layout, to: corrected) else { return .uncertain }
        return rebuilt
    }

    private static func removingRadicalFringe(from line: RecognizedRow,
                                                layout: ScannedRadicalLine) -> RecognizedRow? {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let ink = separatedInkBounds(in: FractionRowImage(image: layout.image, bounds: unit),
                                     minimumGap: 1, splitRaisedComponents: true)
        var text = Array(line.text.filter { !$0.isWhitespace })
        guard ink.count >= 3, text.count == ink.count + 1,
              let index = text.firstIndex(of: ":"), index > 0, index < ink.count,
              text.lastIndex(of: ":") == index
        else { return nil }
        // Vision can report punctuation in the gap occupied by the erased
        // hook. Only ignore it if the next real symbol lies beneath that
        // hook's bar and the preceding real symbol ends before the hook.
        let previous = ink[index - 1], next = ink[index]
        let tolerance = 2 / CGFloat(layout.image.width)
        guard layout.marks.contains(where: { mark in
            previous.maxX <= mark.hook.minX + tolerance
                && mark.hook.maxX <= next.minX + tolerance
                && next.midX > mark.operandBand.minX && next.midX < mark.operandBand.maxX
                && next.maxY <= mark.operandBand.maxY
        }) else { return nil }
        text.remove(at: index)
        guard case .oneLine(let corrected) = alignedSingleLine(String(text), image: layout.image,
                                                               observationBounds: line.bounds),
              corrected.glyphs.count == ink.count else { return nil }
        return corrected
    }

    private static func bindRadicals(in layout: ScannedRadicalLine, to line: RecognizedRow) -> Candidate? {
        let glyphs = line.glyphs
        guard !glyphs.isEmpty else { return nil }
        var scopes: [Int: ClosedRange<Int>] = [:]
        var claimed = Set<Int>()
        for mark in layout.marks {
            let band = mark.operandBand
            let allowanceX = band.height * CGFloat(layout.image.height) / CGFloat(layout.image.width) * 0.13
            let indices = glyphs.indices.filter { index in
                let box = glyphs[index].bounds
                return box.midX > band.minX && box.midX < band.maxX
            }
            guard let first = indices.first, let last = indices.last,
                  indices.count == last - first + 1, claimed.isDisjoint(with: indices),
                  indices.allSatisfy({ index in
                      let box = glyphs[index].bounds
                      return box.minX >= band.minX - allowanceX && box.maxX <= band.maxX + allowanceX
                          && box.maxY <= band.maxY && box.minY >= band.minY - band.height * 0.17
                  }),
                  band.maxX - glyphs[last].bounds.maxX <= allowanceX * 4
            else { return nil }
            let operand = indices.map { glyphs[$0].text }.joined()
            guard NativeFractionReadingSelection.safeParserText(operand) != nil else { return nil }
            scopes[first] = first...last
            claimed.formUnion(indices)
        }
        var surface = ""
        for index in glyphs.indices {
            if let scope = scopes[index] {
                surface += "√{" + glyphs[scope].map(\.text).joined() + "}"
            } else if !claimed.contains(index) {
                surface += glyphs[index].text
            }
        }
        guard let latex = NativeFractionReadingSelection.safeParserText(surface, includesRootScopeMarkers: true),
              MathReadingService.resolve(latex)?.status == .parsedText else { return nil }
        let rootSigns = layout.marks.map { RecognizedRow.Glyph(text: "√", bounds: $0.hook) }
        let bounds = rootSigns.reduce(line.bounds) { $0.union($1.bounds) }
        return .oneLine(.init(text: surface, bounds: bounds, glyphs: glyphs + rootSigns,
                              reconstructedLatex: latex))
    }

    private static func recognizeStackedFraction(in image: CGImage) -> Candidate? {
        guard let rows = stackedFractionRows(in: image) else { return nil }
        guard !Task.isCancelled,
              let numerator = recognizeFractionPart(rows.numerator, original: image, remainingDepth: 1),
              !Task.isCancelled,
              let denominator = recognizeFractionPart(rows.denominator, original: image, remainingDepth: 1)
        else { return .uncertain }
        return .fraction(numerator: numerator, denominator: denominator)
    }

    private static func recognizeFractionPart(_ part: FractionRowImage, original: CGImage,
                                              remainingDepth: Int) -> RecognizedRow? {
        guard !Task.isCancelled else { return nil }
        if let nested = stackedFractionRows(in: part.image) {
            guard remainingDepth > 0 else { return nil }
            func inOriginalCoordinates(_ child: FractionRowImage) -> FractionRowImage {
                let local = child.bounds
                let parent = part.bounds
                let bounds = CGRect(x: parent.minX + local.minX * parent.width, y: parent.minY + local.minY * parent.height,
                                    width: local.width * parent.width, height: local.height * parent.height)
                return FractionRowImage(image: child.image, bounds: bounds)
            }
            guard let numerator = recognizeFractionPart(inOriginalCoordinates(nested.numerator), original: original,
                                                        remainingDepth: remainingDepth - 1),
                  let denominator = recognizeFractionPart(inOriginalCoordinates(nested.denominator), original: original,
                                                          remainingDepth: remainingDepth - 1) else { return nil }
            return RecognizedRow(text: fractionText(numerator: numerator, denominator: denominator), bounds: part.bounds,
                                 glyphs: [], nestedRows: [numerator, denominator])
        }
        guard !hasPrintedCancellation(in: original, rowBounds: [part.bounds]) else { return nil }
        if let radical = radicalBands(in: part) {
            guard let operand = recognizeFractionRow(radical.operand), let operandLatex = operand.latex else { return nil }
            var text = "√(\(operand.text))"
            var latex = "\\sqrt{\(operandLatex)}"
            var glyphs = [RecognizedRow.Glyph(text: "√", bounds: radical.hook)] + operand.glyphs
            if let suffix = radical.suffix {
                guard let tail = recognizeFractionRow(suffix), let first = tail.text.first,
                      "+-".contains(first), let tailLatex = tail.latex else { return nil }
                text += tail.text
                latex += tailLatex
                glyphs += tail.glyphs
            }
            return RecognizedRow(text: text, bounds: part.bounds, glyphs: glyphs, reconstructedLatex: latex)
        }
        return recognizeFractionRow(part)
    }

    /// The overbar determines where the root operand ends. A visible hook to
    /// the left and background separation below the bar are required.
    static func radicalBands(in row: FractionRowImage)
        -> (hook: CGRect, operand: FractionRowImage, suffix: FractionRowImage?)? {
        let width = row.image.width, height = row.image.height
        guard width >= 30, height >= 20,
              let context = grayscaleContext(for: row.image, width: width, height: height),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return withExtendedLifetime(context) {
            let stride = context.bytesPerRow
            var bar = 0..<0
            var top = 0
            for y in 0..<max(1, height / 5) {
                var start = 0
                for x in 0...width where x == width || bytes[y * stride + x] >= 150 {
                    if x - start > bar.count { bar = start..<x; top = y }
                    start = x + 1
                }
            }
            guard bar.count >= max(18, Int(Double(width) * 0.28)),
                  bar.lowerBound >= max(4, height / 7), bar.lowerBound <= width / 3 else { return nil }
            let end = bar.upperBound
            var below = top + 1
            let center = (bar.lowerBound + end) / 2
            while below < height && bytes[below * stride + center] < 150 { below += 1 }
            guard below - top <= max(4, height / 7) else { return nil }

            var radicalInk = (0..<(width * height)).map { index in
                bytes[(index / width) * stride + index % width] < 150
            }
            let seed = top * width + bar.lowerBound
            var pending = [seed]
            radicalInk[seed] = false
            var hookBottom = top, hookLeft = bar.lowerBound
            while let next = pending.popLast() {
                let x = next % width, y = next / width
                if x > end + 1 || (x > bar.lowerBound + 2 && y > below + max(3, height / 14)) { return nil }
                bytes[y * stride + x] = 255
                if x <= bar.lowerBound + 2 {
                    hookLeft = min(hookLeft, x)
                    hookBottom = max(hookBottom, y)
                }
                for neighborY in max(0, y - 1)...min(height - 1, y + 1) {
                    for neighborX in max(0, x - 1)...min(width - 1, x + 1) {
                        let index = neighborY * width + neighborX
                        if radicalInk[index] {
                            radicalInk[index] = false
                            pending.append(index)
                        }
                    }
                }
            }
            guard hookLeft <= bar.lowerBound / 3, hookBottom > height * 2 / 3 else { return nil }

            func inkBox(xRange: Range<Int>, firstY: Int) -> CGRect? {
                var left = width, right = -1, upper = height, lower = -1
                for y in firstY..<height {
                    for x in xRange where bytes[y * stride + x] < 150 {
                        left = min(left, x); right = max(right, x)
                        upper = min(upper, y); lower = max(lower, y)
                    }
                }
                guard left <= right, upper <= lower else { return nil }
                return CGRect(x: left, y: upper, width: right - left + 1, height: lower - upper + 1)
            }
            guard let operand = inkBox(xRange: 0..<end, firstY: below), operand.height >= 8,
                  let bitmap = context.makeImage(), let operandImage = bitmap.cropping(to: operand) else { return nil }
            func pageBounds(_ box: CGRect) -> CGRect {
                CGRect(x: row.bounds.minX + box.minX / CGFloat(width) * row.bounds.width,
                       y: row.bounds.minY + (1 - box.maxY / CGFloat(height)) * row.bounds.height,
                       width: box.width / CGFloat(width) * row.bounds.width,
                       height: box.height / CGFloat(height) * row.bounds.height)
            }
            var suffix: FractionRowImage?
            if let outside = inkBox(xRange: end..<width, firstY: below) {
                guard outside.minX - operand.maxX >= 2, let outsideImage = bitmap.cropping(to: outside) else { return nil }
                suffix = FractionRowImage(image: outsideImage, bounds: pageBounds(outside))
            }
            let hook = CGRect(x: hookLeft, y: top, width: bar.lowerBound - hookLeft, height: hookBottom - top + 1)
            return (pageBounds(hook), FractionRowImage(image: operandImage, bounds: pageBounds(operand)), suffix)
        }
    }

    private static func fractionText(numerator: RecognizedRow, denominator: RecognizedRow) -> String {
        "(\(numerator.text))/(\(denominator.text))"
    }

    private static func fractionLatex(numerator: RecognizedRow, denominator: RecognizedRow) -> String? {
        guard let top = numerator.latex, let bottom = denominator.latex else { return nil }
        return "\\frac{\(top)}{\(bottom)}"
    }

    private static func recognizeSingleLine(in image: CGImage, allowsCollinearFragments: Bool = false) -> Candidate? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            return .uncertain
        }
        let lines = (request.results ?? []).sorted { $0.boundingBox.minX < $1.boundingBox.minX }
        guard let first = lines.first, lines.count == 1 || (allowsCollinearFragments && lines.count <= 6) else {
            return visibleInkHeight(image) > 0 ? .uncertain : nil
        }
        let reference = first.boundingBox
        let glyphBounds = lines.count > 1 ? separatedInkBounds(
            in: FractionRowImage(image: image, bounds: CGRect(x: 0, y: 0, width: 1, height: 1)),
            minimumGap: 1
        ) : []
        var text: [String] = []
        var bounds = CGRect.null
        for line in lines {
            let piece = line.boundingBox
            let verticalOverlap = min(reference.maxY, piece.maxY) - max(reference.minY, piece.minY)
            guard verticalOverlap >= min(reference.height, piece.height) * 0.78,
                  let best = line.topCandidates(1).first, best.confidence >= 0.5
            else { return .uncertain }
            if !bounds.isNull, piece.minX < bounds.maxX {
                let overlap = bounds.maxX - piece.minX
                let seam = (bounds.maxX + piece.minX) / 2
                // Vision can pad adjacent fragments into the same gap.
                // Reject meaningful overlap and seams that cut through ink.
                guard overlap <= min(0.024, piece.width * 0.08), !glyphBounds.isEmpty,
                      !glyphBounds.contains(where: { ($0.minX...$0.maxX).contains(seam) })
                else { return .uncertain }
            }
            let trimmed = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .uncertain }
            text.append(trimmed)
            bounds = bounds.union(piece)
        }
        // A stacked equation can produce an OCR observation of only its
        // middle row. Do not accept partial coverage.
        let inkHeight = visibleInkHeight(image)
        guard inkHeight > 0 else { return nil }
        guard inkHeight <= max(1.45 * bounds.height, bounds.height + 0.12) else { return .uncertain }
        return alignedSingleLine(text.joined(separator: " "), image: image, observationBounds: bounds)
    }

    static func alignedSingleLine(_ recognizedText: String, image: CGImage, observationBounds: CGRect) -> Candidate {
        var text = recognizedText
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let horizontalScale = CGFloat(image.height) / CGFloat(image.width)
        let visible = text.filter { !$0.isWhitespace }
        let ink = visible.count <= 120
            ? separatedInkBounds(in: FractionRowImage(image: image, bounds: unit), minimumGap: 1, splitRaisedComponents: true)
            : []
        var glyphs: [RecognizedRow.Glyph] = []
        if ink.count == visible.count {
            glyphs = zip(visible, ink).map { .init(text: String($0.0), bounds: $0.1) }
            if let baseline = ScanBaseline(glyphs: glyphs), text.contains("*") {
                var characters = Array(text)
                let offsets = characters.indices.filter { !characters[$0].isWhitespace }
                for index in glyphs.indices.dropFirst() where glyphs[index].text == "*" {
                    let box = ink[index]
                    guard baseline.acceptsBase(glyphs[index - 1]), baseline.raised(box, after: ink[index - 1], horizontalScale: horizontalScale),
                          box.height >= baseline.height * 0.37 else { continue }
                    guard !Task.isCancelled,
                          let digit = readIsolatedDigit(in: image, bounds: box, nearby: glyphs) else { return .uncertain }
                    characters[offsets[index]] = digit
                    glyphs[index] = .init(text: String(digit), bounds: box)
                }
                text = String(characters)
            }
        } else if ink.count == visible.count + 1,
                  let position = omittedScriptPosition(text: visible, ink: ink, horizontalScale: horizontalScale) {
            let knownBounds = ink.indices.filter { $0 != position }.map { ink[$0] }
            let known = zip(visible, knownBounds).map { RecognizedRow.Glyph(text: String($0.0), bounds: $0.1) }
            guard !Task.isCancelled,
                  let symbol = readIsolatedDigit(in: image, bounds: ink[position], nearby: known) else { return .uncertain }
            var characters = Array(text)
            let offsets = characters.indices.filter { !characters[$0].isWhitespace }
            characters.insert(symbol, at: position < offsets.count ? offsets[position] : characters.count)
            text = String(characters)
            glyphs = zip(text.filter { !$0.isWhitespace }, ink).map { .init(text: String($0.0), bounds: $0.1) }
        }
        let relationText = restoreApproximateRelations(in: text, image: image, glyphs: &glyphs)
        let surface = restoreRaisedNumbers(in: relationText, glyphs: glyphs, horizontalScale: horizontalScale)
        if surface != relationText {
            glyphs = zip(surface.filter { !$0.isWhitespace }, glyphs).map {
                .init(text: String($0.0), bounds: $0.1.bounds)
            }
        }
        let bounds = glyphs.reduce(observationBounds) { $0.union($1.bounds) }
        return .oneLine(RecognizedRow(text: surface, bounds: bounds, glyphs: glyphs))
    }

    private struct ScanBaseline {
        let height: CGFloat
        let y: CGFloat

        init?(glyphs: [RecognizedRow.Glyph]) {
            let numbers = glyphs.filter { "0123456789".contains($0.text) }
            guard let largest = numbers.map(\.bounds.height).max(), largest > 0 else { return nil }
            let bottoms = numbers.filter { $0.bounds.height >= largest * 0.84 }.map(\.bounds.minY).sorted()
            guard bottoms.count >= 2, let bottom = bottoms.first, let top = bottoms.last,
                  top - bottom <= largest * 0.15 else { return nil }
            height = largest
            y = bottoms[bottoms.count / 2]
        }

        func acceptsBase(_ glyph: RecognizedRow.Glyph) -> Bool {
            guard let character = glyph.text.first,
                  character.isLetter || character.isNumber || ")]".contains(character) else { return false }
            let minimum = height * (character.isLowercase ? 0.55 : 0.72)
            let bottom = glyph.bounds.minY - y
            // Delimiters extend below the numeral baseline. Their centers
            // must still line up with the body of the baseline characters.
            if ")]".contains(character) {
                return (-0.33...0.17).contains(bottom / height)
                    && (0.22...0.72).contains((glyph.bounds.midY - y) / height)
                    && glyph.bounds.height >= minimum
            }
            return abs(bottom) <= height * 0.17 && glyph.bounds.height >= minimum
        }

        func raised(_ box: CGRect, after previous: CGRect, horizontalScale: CGFloat) -> Bool {
            box.minY >= y + height * 0.38 && box.midY >= y + height * 0.67
                && box.height <= height * 0.82 && box.minX - previous.maxX <= height * horizontalScale * 0.47
        }
    }

    private static func omittedScriptPosition(text: String, ink: [CGRect], horizontalScale: CGFloat) -> Int? {
        let characters = Array(text)
        guard !characters.isEmpty else { return nil }
        let options = (1..<ink.count).filter { index in
            let box = ink[index], previous = ink[index - 1]
            guard box.minY > previous.midY, box.midY > previous.maxY - previous.height * 0.3 else { return false }
            let remaining = ink.indices.filter { $0 != index }.map { ink[$0] }
            let glyphs = zip(characters, remaining).map { RecognizedRow.Glyph(text: String($0.0), bounds: $0.1) }
            guard let baseline = ScanBaseline(glyphs: glyphs), baseline.acceptsBase(glyphs[index - 1]),
                  box.height >= baseline.height * 0.37 else { return false }
            return baseline.raised(box, after: previous, horizontalScale: horizontalScale)
        }
        return options.count == 1 ? options.first : nil
    }

    private static func readIsolatedDigit(in image: CGImage, bounds: CGRect,
                                          nearby: [RecognizedRow.Glyph]) -> Character? {
        guard let crop = bitmapCrop(image, bounds: bounds) else { return nil }
        let scale = min(4, max(1, 44 / CGFloat(crop.height)))
        let sample = grayscaleContext(for: crop, width: Int(CGFloat(crop.width) * scale),
                                      height: Int(CGFloat(crop.height) * scale))?.makeImage() ?? crop
        if let digit = recognizeFractionRow(.init(image: sample, bounds: bounds)),
           digit.text.count == 1, let character = digit.text.first, "0123456789".contains(character) {
            return character
        }
        if let printed = PrintedMathDigit.recognize(crop) { return printed }
        guard !Task.isCancelled, let baseline = ScanBaseline(glyphs: nearby),
              let reference = nearby.first(where: { "0123456789".contains($0.text) && baseline.acceptsBase($0) }),
              let anchor = bitmapCrop(image, bounds: reference.bounds) else { return nil }
        // A short numeric row is more reliable than a glyph in isolation.
        // Recognize it in both orders and verify the known digit each time.
        guard let leading = readDigitPair(crop, anchor: anchor, known: reference.text, unknownFirst: true),
              !Task.isCancelled,
              let trailing = readDigitPair(crop, anchor: anchor, known: reference.text, unknownFirst: false),
              leading == trailing else { return nil }
        return leading
    }

    private static func readDigitPair(_ unknown: CGImage, anchor: CGImage, known: String,
                                      unknownFirst: Bool) -> Character? {
        let height = 56
        let first = unknownFirst ? unknown : anchor
        let second = unknownFirst ? anchor : unknown
        let left = max(1, first.width * height / first.height)
        let right = max(1, second.width * height / second.height)
        let gap = 6
        let width = left + gap + right
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(first, in: CGRect(x: 0, y: 0, width: left, height: height))
        context.draw(second, in: CGRect(x: left + gap, y: 0, width: right, height: height))
        guard let pair = context.makeImage(),
              let reading = recognizeFractionRow(.init(image: pair, bounds: CGRect(x: 0, y: 0, width: 1, height: 1))),
              reading.text.count == 2 else { return nil }
        let characters = Array(reading.text)
        guard String(characters[unknownFirst ? 1 : 0]) == known else { return nil }
        let digit = characters[unknownFirst ? 0 : 1]
        return "0123456789".contains(digit) ? digit : nil
    }

    static func restoreRaisedNumbers(in text: String, glyphs: [RecognizedRow.Glyph],
                                     horizontalScale: CGFloat = 1) -> String {
        let characters = Array(text)
        let offsets = characters.indices.filter { !characters[$0].isWhitespace }
        guard offsets.count == glyphs.count, glyphs.count >= 4 else { return text }
        let digits = "0123456789"
        let superscript = Dictionary(uniqueKeysWithValues: zip("0123456789+-−", "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁻"))
        guard let baseline = ScanBaseline(glyphs: glyphs) else { return text }
        var result = characters
        var scriptSpaces = Set<Int>()
        var index = 1
        while index < glyphs.count {
            let start = index
            guard baseline.acceptsBase(glyphs[start - 1]) else { index += 1; continue }
            while index < glyphs.count, superscript[characters[offsets[index]]] != nil,
                  baseline.raised(glyphs[index].bounds, after: glyphs[index - 1].bounds, horizontalScale: horizontalScale) {
                index += 1
            }
            guard index > start else { index += 1; continue }
            let group = (start..<index).map { characters[offsets[$0]] }
            let number = group.first.map { "+-−".contains($0) } == true ? group.dropFirst() : group[...]
            guard !number.isEmpty, number.count <= 4, number.allSatisfy({ digits.contains($0) }) else { continue }
            for position in start..<index {
                if let formatted = superscript[characters[offsets[position]]] {
                    result[offsets[position]] = formatted
                    scriptSpaces.formUnion((offsets[position - 1] + 1)..<offsets[position])
                }
            }
        }
        return String(result.indices.filter { !scriptSpaces.contains($0) }.map { result[$0] })
    }

    static func restoreApproximateRelations(in text: String, image: CGImage,
                                            glyphs: inout [RecognizedRow.Glyph]) -> String {
        guard text.contains("="), !glyphs.isEmpty else { return text }
        var characters = Array(text)
        let offsets = characters.indices.filter { !characters[$0].isWhitespace }
        guard offsets.count == glyphs.count else { return text }
        for index in glyphs.indices where glyphs[index].text == "=" {
            let box = glyphs[index].bounds
            guard let crop = bitmapCrop(image, bounds: box), hasTwoMatchingWaves(in: crop) else { continue }
            characters[offsets[index]] = "≈"
            glyphs[index] = .init(text: "≈", bounds: box)
        }
        return String(characters)
    }

    private static func bitmapCrop(_ image: CGImage, bounds: CGRect) -> CGImage? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let bitmap = CGRect(x: bounds.minX * width, y: (1 - bounds.maxY) * height,
                            width: bounds.width * width, height: bounds.height * height).integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !bitmap.isEmpty, !bitmap.isNull else { return nil }
        return image.cropping(to: bitmap)
    }

    private static func hasTwoMatchingWaves(in image: CGImage) -> Bool {
        let scale = min(1, 96 / CGFloat(max(image.width, image.height)))
        let width = Int(CGFloat(image.width) * scale), height = Int(CGFloat(image.height) * scale)
        guard width >= 18, height >= 12,
              let context = grayscaleContext(for: image, width: width, height: height),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        return withExtendedLifetime(context) {
            var upper = [[Double]](repeating: [], count: 6)
            var lower = upper
            let stride = context.bytesPerRow
            for x in 0..<width {
                var starts: [Int] = [], ends: [Int] = []
                var previous = false
                for y in 0...height {
                    let ink = y < height && bytes[y * stride + x] < 150
                    if ink && !previous { starts.append(y) }
                    if !ink && previous { ends.append(y - 1) }
                    previous = ink
                }
                guard starts.count == 2 else { continue }
                upper[x * 6 / width].append(Double(starts[0] + ends[0]) * 0.5)
                lower[x * 6 / width].append(Double(starts[1] + ends[1]) * 0.5)
            }
            guard upper.allSatisfy({ $0.count >= 2 }), upper.reduce(0, { $0 + $1.count }) >= width * 3 / 4 else { return false }
            let top = upper.map { $0.sorted()[$0.count / 2] }
            let bottom = lower.map { $0.sorted()[$0.count / 2] }
            let direction = top[4] >= top[1] ? 1.0 : -1.0
            let size = Double(height)
            func curves(_ row: [Double]) -> Bool {
                direction * (row[0] - row[1]) >= size * 0.065
                    && direction * (row[4] - row[1]) >= size * 0.16
                    && direction * (row[4] - row[5]) >= size * 0.08
            }
            let spacing = zip(top, bottom).map { $0.1 - $0.0 }
            return curves(top) && curves(bottom)
                && (spacing.max() ?? 0) - (spacing.min() ?? 0) <= size * 0.14
        }
    }

    static func readingResult(for candidate: Candidate) -> MathReadingResult {
        let text: String?
        switch candidate {
        case .uncertain: text = nil
        case .fraction(let top, let bottom):
            let source = fractionText(numerator: top, denominator: bottom)
            text = source
            if let latex = fractionLatex(numerator: top, denominator: bottom),
               let parsed = MathReadingService.resolve(latex),
               parsed.status == .parsedText {
                return MathReadingResult(sourceText: source, latex: parsed.latex, unicode: nil,
                    explanation: "已按原图中的横线分开识别分子和分母。请核对数字、符号和单位。",
                    status: .parsedOCR, ast: parsed.ast)
            }
        case .oneLine(let recognized):
            let line = recognized.text
            text = line
            if let parsed = MathReadingService.resolve(recognized.reconstructedLatex ?? line), parsed.status == .parsedText {
                return MathReadingResult(sourceText: line, latex: parsed.latex, unicode: parsed.unicode,
                    explanation: "这是扫描识别的候选排版。请对照原图核对字母大小写、上下标和符号。",
                    status: .parsedOCR, ast: parsed.ast)
            }
        }
        let explanation = text == nil
            ? "扫描图中的符号或结构仍待确认。可对照圈内原图。"
            : "这是扫描图的候选文字，大小写、上下标和分式结构请以原图为准。"
        return MathReadingResult(sourceText: text ?? "圈选的扫描公式", latex: nil, unicode: nil,
                                 explanation: explanation, status: .needsReview, ast: nil)
    }

    static func fractionRowLatex(_ text: String) -> String? {
        guard text.count <= 48 else { return nil }
        let normalized = text.replacingOccurrences(of: "−", with: "-")
        let decimal = #"[0-9]{1,12}(?:\.[0-9]{1,8})?"#
        let quantity = "^([+-]?\(decimal))\\s+(h|min|s|S|ms|m|km|cm|mm|kg|g)$"
        if let expression = try? NSRegularExpression(pattern: quantity),
           let match = expression.firstMatch(in: normalized, range: NSRange(location: 0, length: normalized.utf16.count)),
           let value = Range(match.range(at: 1), in: normalized),
           let unit = Range(match.range(at: 2), in: normalized) {
            return "\(normalized[value])\\,\\mathrm{\(normalized[unit])}"
        }
        if normalized.range(of: "^[+-]?\(decimal)°$", options: .regularExpression) != nil {
            return String(normalized.dropLast()) + #"^{\circ}"#
        }

        // Require an actual operator between variables. Adjacent letters may
        // be prose or a misread unit, and a digit after a letter may be a script.
        guard normalized.range(of: #"[0-9.]\s+[0-9.]"#, options: .regularExpression) == nil else { return nil }
        let compact = normalized.filter { !$0.isWhitespace }
        let letter = #"[A-Za-zα-ωΑ-Ω]"#
        let operand = "(?:\(decimal)\(letter)?|\(letter))"
        let expression = "^[+-]?\(operand)(?:[+×⋅·-]\(operand))*$"
        guard compact.range(of: expression, options: .regularExpression) != nil else { return nil }
        return NativeFractionReadingSelection.safeParserText(compact)
    }

    private struct SeparatedArithmetic {
        let ink: [CGRect]
        let characters: [Character?]

        func reading(in page: CGRect) -> RecognizedRow? {
            let verified = characters.compactMap { $0 }
            guard verified.count == ink.count, verified[0].isNumber || verified[2].isNumber else { return nil }
            let glyphs = zip(verified, ink).map { character, box in
                RecognizedRow.Glyph(text: String(character),
                                    bounds: CGRect(x: page.minX + box.minX * page.width, y: page.minY + box.minY * page.height,
                                                   width: box.width * page.width, height: box.height * page.height))
            }
            return RecognizedRow(text: String(verified), bounds: page, glyphs: glyphs)
        }

        func agrees(with reading: String) -> Bool {
            let visible = reading.filter { !$0.isWhitespace }.replacingOccurrences(of: "−", with: "-")
            guard visible.count == ink.count else { return false }
            return zip(characters, visible).allSatisfy { verified, candidate in verified == nil || verified == candidate }
        }
    }

    private static func separatedArithmetic(_ row: FractionRowImage) -> SeparatedArithmetic? {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let ink = separatedInkBounds(in: FractionRowImage(image: row.image, bounds: unit), minimumGap: 2)
        guard ink.count == 3 else { return nil }
        let baseline = max(ink[0].height, ink[2].height)
        guard abs(ink[0].minY - ink[2].minY) <= baseline * 0.22,
              abs(ink[1].midY - (ink[0].minY + ink[2].minY + baseline) / 2) <= baseline * 0.24,
              let center = bitmapCrop(row.image, bounds: ink[1]),
              let operation = PrintedMathDigit.mathOperator(in: center), "+-".contains(operation),
              !Task.isCancelled else { return nil }
        let left = bitmapCrop(row.image, bounds: ink[0]).flatMap(PrintedMathDigit.operand(in:))
        let right = bitmapCrop(row.image, bounds: ink[2]).flatMap(PrintedMathDigit.operand(in:))
        guard left.map({ $0.isLetter || $0.isNumber }) != false,
              right.map({ $0.isLetter || $0.isNumber }) != false else { return nil }
        return SeparatedArithmetic(ink: ink, characters: [left, operation, right])
    }

    static func readSeparatedArithmetic(_ row: FractionRowImage) -> RecognizedRow? {
        separatedArithmetic(row)?.reading(in: row.bounds)
    }

    private static func recognizeFractionRow(_ row: FractionRowImage) -> RecognizedRow? {
        // Vision can confidently reorder a short expression. Check each
        // separable operand against its own ink before accepting the sequence.
        let arithmetic = separatedArithmetic(row)
        if let geometry = arithmetic?.reading(in: row.bounds) { return geometry }
        let width = row.image.width
        let height = row.image.height
        let margin = max(6, height / 4)
        guard let context = CGContext(data: nil, width: width + 2 * margin, height: height + 2 * margin,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.draw(row.image, in: CGRect(x: margin, y: margin, width: width, height: height))
        guard let padded = context.makeImage() else { return nil }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        guard (try? VNImageRequestHandler(cgImage: padded).perform([request])) != nil,
              let lines = request.results, lines.count == 1, let line = lines.first,
              let first = line.topCandidates(1).first, first.confidence >= 0.75 else { return nil }
        let raw = first.string
        var surface = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Require the observation to cover the crop, including a possible leading sign.
        guard line.boundingBox.width * CGFloat(context.width) >= CGFloat(width) * 0.78,
              fractionRowLatex(surface) != nil, arithmetic?.agrees(with: surface) != false else { return nil }
        // Accurate Vision observations are word-sized. Use the existing
        // fast character pass only when its reading matches the accurate text.
        let horizontalPadding = CGFloat(margin) / CGFloat(width) * row.bounds.width
        let verticalPadding = CGFloat(margin) / CGFloat(height) * row.bounds.height
        let paddedBounds = row.bounds.insetBy(dx: -horizontalPadding, dy: -verticalPadding)
        let visibleCharacters = surface.filter { !$0.isWhitespace }
        let separated = separatedGlyphs(in: row, text: visibleCharacters)
        var glyphs = separated
            ?? fractionGlyphs(in: padded, paddedBounds: paddedBounds, rowBounds: row.bounds, text: surface)
        if surface.range(of: #"^[+-]?[0-9]+(?:\.[0-9]+)?\s+[sS]$"#, options: .regularExpression) != nil,
           let separated, let last = separated.last {
            // For seconds versus siemens, Vision can select the other case.
            // Compare actual ink to the shared baseline and digit height.
            let digits = separated.dropLast().filter { "0123456789".contains($0.text) }
            if digits.count >= 2, let reference = digits.map(\.bounds.height).max(), reference > 0,
               digits.allSatisfy({ abs($0.bounds.minY - last.bounds.minY) <= reference * 0.12 }) {
                let ratio = last.bounds.height / reference
                let unit: String
                switch ratio {
                case ..<0.80: unit = "s"
                case 0.92...: unit = "S"
                default: unit = last.text
                }
                surface = String(surface.dropLast()) + unit
                glyphs[glyphs.count - 1] = RecognizedRow.Glyph(text: unit, bounds: last.bounds)
            }
        }
        return RecognizedRow(text: surface.replacingOccurrences(of: "−", with: "-"), bounds: row.bounds, glyphs: glyphs)
    }

    /// Colored slashes on conversion units are part of the printed equation.
    /// Their geometry is checked on the color source, before grayscale OCR.
    static func hasPrintedCancellation(in image: CGImage, rowBounds: [CGRect]) -> Bool {
        let scale = min(1, 420 / CGFloat(max(image.width, image.height)))
        let width = Int(CGFloat(image.width) * scale)
        let height = Int(CGFloat(image.height) * scale)
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        let stride = context.bytesPerRow
        return withExtendedLifetime(context) {
            rowBounds.contains { row in
                let left = max(0, Int(row.minX * CGFloat(width)))
                let right = min(width, Int(ceil(row.maxX * CGFloat(width))))
                let top = max(0, Int((1 - row.maxY) * CGFloat(height)))
                let bottom = min(height, Int(ceil((1 - row.minY) * CGFloat(height))))
                guard right > left, bottom > top else { return false }
                var count = 0.0, sumX = 0.0, sumY = 0.0, squaresX = 0.0, squaresY = 0.0, products = 0.0
                var minX = right, maxX = left, minY = bottom, maxY = top
                for y in top..<bottom {
                    for x in left..<right {
                        let offset = y * stride + 4 * x
                        let red = Int(bytes[offset]), green = Int(bytes[offset + 1]), blue = Int(bytes[offset + 2])
                        guard red >= 128, red - green >= 48, red - blue >= 20 else { continue }
                        let dx = Double(x), dy = Double(y)
                        count += 1
                        sumX += dx
                        sumY += dy
                        squaresX += dx * dx
                        squaresY += dy * dy
                        products += dx * dy
                        minX = min(minX, x)
                        maxX = max(maxX, x)
                        minY = min(minY, y)
                        maxY = max(maxY, y)
                    }
                }
                guard count >= 8, Double(maxX - minX) >= Double(right - left) * 0.25,
                      Double(maxY - minY) >= Double(bottom - top) * 0.12 else { return false }
                let spreadX = squaresX - sumX * sumX / count
                let spreadY = squaresY - sumY * sumY / count
                let covariance = products - sumX * sumY / count
                guard spreadX > 0 else { return false }
                let slope = abs(covariance / spreadX)
                let error = sqrt(max(0, spreadY - covariance * covariance / spreadX) / count)
                return (0.12...1.8).contains(slope) && error <= max(1.6, Double(bottom - top) * 0.06)
            }
        }
    }

    private static func grayscaleContext(for image: CGImage, width: Int, height: Int) -> CGContext? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        return context
    }

    private static func separatedGlyphs(in row: FractionRowImage, text: String) -> [RecognizedRow.Glyph]? {
        let bounds = separatedInkBounds(in: row, minimumGap: 2)
        guard bounds.count == text.count else { return nil }
        let minimumDigitHeight = row.bounds.height * max(0.44, 5 / CGFloat(row.image.height))
        guard zip(text, bounds).allSatisfy({ !$0.0.isNumber || $0.1.height >= minimumDigitHeight }) else { return nil }
        return zip(text, bounds).map { .init(text: String($0.0), bounds: $0.1) }
    }

    private static func separatedInkBounds(in row: FractionRowImage, minimumGap: Int,
                                           splitRaisedComponents: Bool = false) -> [CGRect] {
        let scale = min(1, 960 / CGFloat(max(row.image.width, row.image.height)))
        let width = Int(CGFloat(row.image.width) * scale)
        let height = max(1, Int(CGFloat(row.image.height) * scale))
        guard let context = grayscaleContext(for: row.image, width: width, height: height),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        return withExtendedLifetime(context) {
            let stride = context.bytesPerRow
            var spans: [Range<Int>] = []
            var start: Int?
            for x in 0...width {
                let containsInk = x < width && (0..<height).contains { y in bytes[y * stride + x] < 150 }
                if containsInk {
                    start = start ?? x
                } else if let first = start {
                    spans.append(first..<x)
                    start = nil
                }
            }
            guard spans.allSatisfy({ $0.count >= 2 }),
                  zip(spans, spans.dropFirst()).allSatisfy({ previous, next in
                      next.lowerBound - previous.upperBound >= minimumGap
                  }) else { return [] }
            return spans.flatMap { span -> [CGRect] in
                var top = height
                var bottom = 0
                for y in 0..<height where span.contains(where: { bytes[y * stride + $0] < 150 }) {
                    top = min(top, y)
                    bottom = y + 1
                }
                let pixelBox = CGRect(x: span.lowerBound, y: top, width: span.count, height: bottom - top)
                let parts = splitRaisedComponents
                    ? detachedRaisedComponents(in: pixelBox, bytes: bytes, stride: stride) : nil
                return (parts ?? [pixelBox]).map { part in
                    CGRect(x: row.bounds.minX + part.minX / CGFloat(width) * row.bounds.width,
                           y: row.bounds.minY + (1 - part.maxY / CGFloat(height)) * row.bounds.height,
                           width: part.width / CGFloat(width) * row.bounds.width,
                           height: part.height / CGFloat(height) * row.bounds.height)
                }
            }
        }
    }

    private static func detachedRaisedComponents(in pixelBox: CGRect, bytes: UnsafePointer<UInt8>, stride: Int) -> [CGRect]? {
        let width = Int(pixelBox.width), height = Int(pixelBox.height)
        guard width >= 12, height >= 16, width * height <= 12_000 else { return nil }
        let originX = Int(pixelBox.minX), originY = Int(pixelBox.minY)
        var ink = (0..<(width * height)).map { id in bytes[(originY + id / width) * stride + originX + id % width] < 150 }
        var components: [CGRect] = []
        for first in ink.indices where ink[first] {
            ink[first] = false
            var pending = [first]
            var minX = width, minY = height, maxX = 0, maxY = 0, area = 0
            while let next = pending.popLast() {
                let x = next % width, y = next / width
                minX = min(minX, x); minY = min(minY, y)
                maxX = max(maxX, x); maxY = max(maxY, y)
                area += 1
                for neighborY in max(0, y - 1)...min(height - 1, y + 1) {
                    for neighborX in max(0, x - 1)...min(width - 1, x + 1) {
                        let neighbor = neighborY * width + neighborX
                        if ink[neighbor] {
                            ink[neighbor] = false
                            pending.append(neighbor)
                        }
                    }
                }
            }
            if area >= 7 {
                components.append(CGRect(x: originX + minX, y: originY + minY,
                                         width: maxX - minX + 1, height: maxY - minY + 1))
                if components.count > 2 { return nil }
            }
        }
        guard components.count == 2 else { return nil }
        components.sort { $0.midX < $1.midX }
        let base = components[0], script = components[1]
        guard script.midX - base.midX >= base.width * 0.6,
              script.maxY <= base.midY,
              (0.36...0.84).contains(script.height / base.height) else { return nil }
        return components
    }

    private static func fractionGlyphs(in padded: CGImage, paddedBounds: CGRect,
                                       rowBounds: CGRect, text: String) -> [RecognizedRow.Glyph] {
        if text.count == 1 { return [.init(text: text, bounds: rowBounds)] }
        guard let observed = try? OCRCharacterRefiner.fastEvidence(in: padded, roi: paddedBounds),
              observed.count == 1, let first = observed.first, first.confidence >= 0.55,
              first.text == text, first.characters.count == text.count else { return [] }
        let glyphs = first.characters.compactMap { evidence -> RecognizedRow.Glyph? in
            guard let text = evidence.fastSpan.substring(in: first.text), let box = evidence.pageRect?.cgRect
            else { return nil }
            let clipped = box.intersection(rowBounds)
            guard !clipped.isNull, !clipped.isEmpty,
                  clipped.width >= box.width * 0.7, clipped.height >= box.height * 0.7 else { return nil }
            return .init(text: text, bounds: clipped)
        }
        guard glyphs.count == first.characters.count,
              zip(glyphs, glyphs.dropFirst()).allSatisfy({ lhs, rhs in
                  lhs.bounds.midX < rhs.bounds.midX &&
                      max(0, lhs.bounds.maxX - rhs.bounds.minX) < min(lhs.bounds.width, rhs.bounds.width) * 0.2
              }) else { return [] }
        return glyphs
    }

    /// Finds one isolated full-width fraction bar and two bands of ink.
    /// The strict bounds reject nearby text, multi-line equations and nested bars.
    static func stackedFractionRows(in image: CGImage) -> (numerator: FractionRowImage, denominator: FractionRowImage)? {
        let scale = min(1, 540 / CGFloat(max(image.width, image.height)))
        let width = Int(CGFloat(image.width) * scale)
        let height = Int(CGFloat(image.height) * scale)
        guard min(width, height) >= 24 else { return nil }
        guard let context = grayscaleContext(for: image, width: width, height: height),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return withExtendedLifetime(context) {
            let stride = context.bytesPerRow
            func ink(in rows: Range<Int>) -> CGRect {
                var minX = width, minY = height, maxX = -1, maxY = -1
                for y in rows {
                    for x in 0..<width where bytes[y * stride + x] < 150 {
                        minX = min(minX, x)
                        maxX = max(maxX, x)
                        minY = min(minY, y)
                        maxY = max(maxY, y)
                    }
                }
                guard maxX >= minX, maxY >= minY else { return .null }
                return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            }
            let content = ink(in: 0..<height)
            guard !content.isNull, content.width >= 18, content.height >= 24, content.width <= content.height * 2.8 else { return nil }
            let firstY = Int(content.minY)
            let lastY = Int(content.maxY)
            var barRows: [Int] = []
            let minimumRun = max(15, Int(content.width * 0.83))
            for y in firstY..<lastY {
                var run = 0
                for x in 0..<width {
                    run = bytes[y * stride + x] < 150 ? run + 1 : 0
                    if run >= minimumRun {
                        barRows.append(y)
                        break
                    }
                }
            }
            guard let barTop = barRows.first, let barBottom = barRows.last,
                  barTop > firstY, barBottom + 1 < lastY,
                  barBottom - barTop + 1 == barRows.count,
                  barRows.count <= max(4, Int(content.height * 0.12)),
                  (content.height * 0.25...content.height * 0.75).contains(CGFloat(barTop - firstY))
            else { return nil }
            let bar = ink(in: barTop..<(barBottom + 1))
            let numerator = ink(in: firstY..<barTop)
            let denominator = ink(in: (barBottom + 1)..<lastY)
            let tolerance = max(2, bar.width * 0.07)
            guard [numerator, denominator].allSatisfy({
                $0.height >= 7 && $0.width >= 4
                    && $0.minX >= bar.minX - tolerance && $0.maxX <= bar.maxX + tolerance
                    && abs($0.midX - bar.midX) <= bar.width * 0.18
            }),
            CGFloat(barTop) - numerator.maxY >= 2, denominator.minY - CGFloat(barBottom) >= 3,
            let upright = context.makeImage(),
            let top = upright.cropping(to: numerator), let bottom = upright.cropping(to: denominator)
            else { return nil }
            func rowImage(_ image: CGImage, _ pixels: CGRect) -> FractionRowImage {
                let normalized = CGRect(x: pixels.minX / CGFloat(width), y: 1 - pixels.maxY / CGFloat(height),
                                        width: pixels.width / CGFloat(width), height: pixels.height / CGFloat(height))
                return FractionRowImage(image: image, bounds: normalized)
            }
            return (rowImage(top, numerator), rowImage(bottom, denominator))
        }
    }

    private static func visibleInkHeight(_ image: CGImage) -> CGFloat {
        let width = min(384, image.width)
        let height = min(160, image.height)
        guard width > 0, height > 0 else { return 0 }
        var gray = [UInt8](repeating: 255, count: width * height)
        return gray.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 1 }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            var first: Int?
            var last = 0
            for row in 0..<height {
                let start = row * width
                guard bytes[start..<(start + width)].lazy.filter({ $0 < 180 }).prefix(3).count == 3 else { continue }
                first = first ?? row
                last = row
            }
            guard let first else { return 0 }
            return CGFloat(last - first + 1) / CGFloat(height)
        }
    }
}

