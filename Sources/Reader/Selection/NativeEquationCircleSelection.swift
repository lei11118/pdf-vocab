import PDFKit

struct FormulaCircleDetail {
    let selection: PDFSelection?
    let region: CGRect
    let readingResult: MathReadingResult?
    let fractionDetail: NativeFractionReadingSelection.Detail?
    let isGlyph: Bool

    init(selection: PDFSelection?, region: CGRect,
         readingResult: MathReadingResult?, fractionDetail: NativeFractionReadingSelection.Detail?, isGlyph: Bool) {
        self.selection = selection
        self.region = region
        self.readingResult = readingResult
        self.fractionDetail = fractionDetail
        self.isGlyph = isGlyph
    }

    init(region: CGRect, result: MathReadingResult, isGlyph: Bool = false) {
        self.init(selection: nil, region: region,
                  readingResult: result, fractionDetail: nil, isGlyph: isGlyph)
    }

    init(fraction: NativeFractionReadingSelection.Detail, region: CGRect, isGlyph: Bool = false) {
        self.init(selection: fraction.selection, region: region,
                  readingResult: fraction.readingResult, fractionDetail: fraction, isGlyph: isGlyph)
    }

    init(fraction: NativeFractionReadingSelection.Detail, layout: NativeFractionLayout.Fraction, on page: PDFPage) {
        switch fraction.scope {
        case .whole:
            self.init(fraction: fraction, region: layout.region)
        case .row:
            self.init(fraction: fraction, region: SelectionGeometry.placedBounds(of: fraction.selection, on: page))
        case .glyph(_, let sourceIndex):
            let region = layout.orderedGlyphs.first { $0.sourceIndex == sourceIndex }?.glyph.rect
                ?? fraction.selection.bounds(for: page)
            self.init(fraction: fraction, region: region, isGlyph: true)
        }
    }
}

/// A single visual equation assembled from exact PDF glyphs and stacked fraction bars.
struct NativeEquationCircleSelection {
    private struct FractionPart {
        let layout: NativeFractionLayout.Fraction
        let result: MathReadingResult
    }

    let whole: FormulaCircleDetail
    private let fractions: [FractionPart]
    private let inlineGlyphs: [PDFTextLayout.Glyph]

    static func build(glyphs: [PDFTextLayout.Glyph], enclosedIndices: Set<Int>,
                      fractions: [NativeFractionLayout.Fraction]) -> Self? {
        guard !fractions.isEmpty, enclosedIndices.count <= 64 else { return nil }
        let fractionIndices = fractions.flatMap { $0.orderedGlyphs.map(\.sourceIndex) }
        let claimed = Set(fractionIndices)
        guard claimed.count == fractionIndices.count, claimed.isSubset(of: enclosedIndices) else { return nil }
        let inline = enclosedIndices.subtracting(claimed).map { glyphs[$0] }.sorted { $0.rect.midX < $1.rect.midX }
        // A sentence period after a stacked fraction is outside the equation.
        var equationGlyphs = inline
        if let period = inline.last, period.text == ".",
           let finalFractionEdge = fractions.map(\.region.maxX).max(),
           let precedingGlyph = inline.dropLast().last,
           precedingGlyph.rect.maxX <= finalFractionEdge, finalFractionEdge <= period.rect.midX {
            equationGlyphs.removeLast()
        }
        guard let equal = equationGlyphs.first(where: { $0.text == "=" }),
              let layout = inlineLayout(equationGlyphs, baseline: equal.baseline.y, fontHeight: equal.rect.height),
              fractions.allSatisfy({ fraction in
                  let barY = (fraction.rule.start.y + fraction.rule.end.y) / 2
                  return abs(barY - equal.rect.midY) <= max(2, equal.rect.height * 0.45)
              }) else { return nil }

        let parts = fractions.compactMap { fraction in
            NativeFractionReadingSelection.geometryResult(for: fraction).map {
                FractionPart(layout: fraction, result: $0)
            }
        }
        guard parts.count == fractions.count else { return nil }
        var components = parts.enumerated().map {
            (x: $0.element.layout.region.midX, glyph: nil as PDFTextLayout.Glyph?, fraction: $0.offset)
        }
        components += layout.map { (x: $0.rect.midX, glyph: $0, fraction: -1) }
        components.sort { $0.x < $1.x }
        var surface = ""
        var latex = ""
        var fragment = ""
        for component in components {
            if let glyph = component.glyph {
                fragment += glyph.text
                continue
            }
            if !fragment.isEmpty {
                guard let converted = NativeFractionReadingSelection.safeParserText(fragment) else { return nil }
                surface += fragment
                latex += converted
                fragment = ""
            }
            let reading = parts[component.fraction].result
            guard let fractionLatex = reading.latex else { return nil }
            surface += reading.sourceText
            latex += fractionLatex
        }
        if !fragment.isEmpty {
            guard let converted = NativeFractionReadingSelection.safeParserText(fragment) else { return nil }
            surface += fragment
            latex += converted
        }
        guard let result = MathReadingService.resolve(latex), result.status == .parsedText else { return nil }

        let region = equationGlyphs.reduce(fractions.reduce(CGRect.null) { $0.union($1.region) }) { $0.union($1.rect) }
        let original = MathReadingResult(sourceText: surface, latex: result.latex, unicode: result.unicode,
                                         explanation: result.explanation, status: result.status, ast: result.ast)
        return Self(whole: FormulaCircleDetail(region: region, result: original), fractions: parts, inlineGlyphs: equationGlyphs)
    }

    static func buildVectorRadicals(glyphs source: [PDFTextLayout.Glyph],
                                    marks: [PDFTextLayout.RadicalMark]) -> Self? {
        var glyphs = source.sorted { $0.rect.midX < $1.rect.midX }
        if glyphs.count >= 5, glyphs[1].text == ".", glyphs.contains(where: { $0.text == "=" }),
           hasLeadingProblemLabel(glyphs[0].text, label: glyphs[0].rect, period: glyphs[1].rect, next: glyphs[2].rect) {
            glyphs.removeFirst(2)
        }
        guard !marks.isEmpty, !glyphs.isEmpty, glyphs.count <= 64,
              let baseline = glyphs.first(where: { $0.text == "=" })
                ?? glyphs.max(by: { $0.rect.height < $1.rect.height }),
              let layout = inlineLayout(glyphs, baseline: baseline.baseline.y,
                                        fontHeight: baseline.rect.height) else { return nil }
        var surface = ""
        var starts: [Int: String] = [:]
        var claimed = Set<Int>()
        for mark in marks {
            let indices = layout.indices.filter { index in
                let glyph = layout[index]
                return glyph.rect.midX > mark.overbar.start.x && glyph.rect.midX < mark.overbar.end.x
                    && glyph.baseline.y < mark.overbar.start.y
                    && glyph.baseline.y >= mark.region.minY - mark.overbar.lineWidth
            }
            guard let first = indices.first, let last = indices.last,
                  indices.count == last - first + 1, claimed.isDisjoint(with: indices),
                  let left = indices.map({ layout[$0].rect.minX }).min(),
                  let right = indices.map({ layout[$0].rect.maxX }).max(),
                  left >= mark.overbar.start.x - mark.overbar.lineWidth,
                  right <= mark.overbar.end.x + mark.overbar.lineWidth,
                  mark.overbar.end.x - right <= mark.region.height * 0.50 else { return nil }
            let operand = indices.map { layout[$0].text }.joined()
            guard NativeFractionReadingSelection.safeParserText(operand) != nil else { return nil }
            starts[first] = "√{" + operand + "}"
            claimed.formUnion(indices)
        }
        for index in layout.indices {
            if let root = starts[index] {
                surface += root
            } else if !claimed.contains(index) {
                surface += layout[index].text
            }
        }
        guard let latex = NativeFractionReadingSelection.safeParserText(surface, includesRootScopeMarkers: true),
              let result = MathReadingService.resolve(latex), result.status == .parsedText else { return nil }
        let region = glyphs.reduce(marks.reduce(CGRect.null) { $0.union($1.region) }) { $0.union($1.rect) }
        let original = MathReadingResult(sourceText: surface, latex: result.latex, unicode: result.unicode,
                                         explanation: result.explanation, status: result.status, ast: result.ast)
        let radicalGlyphs = marks.map { mark in
            let sign = CGRect(x: mark.region.minX, y: mark.region.minY,
                              width: mark.overbar.start.x - mark.region.minX, height: mark.region.height)
            return PDFTextLayout.Glyph(text: "√", rect: sign, baseline: baseline.baseline)
        }
        return Self(whole: FormulaCircleDetail(region: region, result: original),
                    fractions: [], inlineGlyphs: glyphs + radicalGlyphs)
    }

    /// A printed exercise marker is followed by separation from the math.
    /// The distance checks also exclude decimal points and punctuation inside an expression.
    static func hasLeadingProblemLabel(_ text: String, label: CGRect, period: CGRect, next: CGRect) -> Bool {
        guard text.count == 1, let character = text.first,
              "abcdefghijklmnopqrstuvwxyz123456789".contains(character),
              label.height > 0, period.height <= label.height * 1.3 else { return false }
        return period.minX - label.maxX <= label.height * 0.35
            && next.minX - period.maxX >= label.height * 0.60
    }

    private static func inlineBaseline(in glyphs: [PDFTextLayout.Glyph]) -> PDFTextLayout.Glyph? {
        if let equal = glyphs.first(where: { $0.text == "=" }) { return equal }
        // For a standalone expression, the base glyph is larger than a separately
        // printed index. Spacing accent glyphs are drawn at the full font size.
        return glyphs.filter {
            $0.text.count == 1 && ($0.text.first?.isLetter == true || $0.text.first?.isNumber == true)
        }.max { $0.rect.height < $1.rect.height }
    }

    static func hasPositionedNotation(_ glyphs: [PDFTextLayout.Glyph]) -> Bool {
        guard let anchor = inlineBaseline(in: glyphs) else { return false }
        return glyphs.contains { glyph in
            detachedAccent(for: glyph.text) != nil ||
                (abs(glyph.baseline.y - anchor.baseline.y) > max(1.5, anchor.rect.height * 0.20)
                    && glyph.rect.height <= anchor.rect.height * 0.95)
        }
    }

    static func buildInlineEquation(_ glyphs: [PDFTextLayout.Glyph]) -> Self? {
        guard glyphs.count <= 64, let anchor = inlineBaseline(in: glyphs) else { return nil }
        var input = glyphs.sorted { $0.rect.midX < $1.rect.midX }
        if input.last?.text == "." { input.removeLast() }
        guard let detailGlyphs = mergingDetachedAccents(input),
              let layout = inlineLayout(detailGlyphs, baseline: anchor.baseline.y, fontHeight: anchor.rect.height) else { return nil }
        let surface = layout.map(\.text).joined()
        guard let latex = NativeFractionReadingSelection.safeParserText(surface),
              let result = MathReadingService.resolve(latex), result.status == .parsedText else { return nil }
        let original = MathReadingResult(sourceText: surface, latex: result.latex, unicode: result.unicode,
                                         explanation: result.explanation, status: result.status, ast: result.ast)
        let region = input.reduce(CGRect.null) { $0.union($1.rect) }
        return Self(whole: FormulaCircleDetail(region: region, result: original),
                    fractions: [], inlineGlyphs: detailGlyphs)
    }

    private static func detachedAccent(for text: String) -> String? {
        switch text {
        case "˙": return "\u{0307}"
        case "¨": return "\u{0308}"
        default: return nil
        }
    }

    private static func mergingDetachedAccents(_ glyphs: [PDFTextLayout.Glyph]) -> [PDFTextLayout.Glyph]? {
        let accents = glyphs.filter { detachedAccent(for: $0.text) != nil }
        guard !accents.isEmpty else { return glyphs }
        var bases = glyphs.filter { detachedAccent(for: $0.text) == nil }
        var changed = Set<Int>()
        for accent in accents {
            let candidates = bases.indices.filter { index in
                let base = bases[index]
                let offset = accent.baseline.y - base.baseline.y
                return base.text.count == 1 && base.text.first?.isLetter == true
                    && (base.rect.minX...base.rect.maxX).contains(accent.rect.midX)
                    && accent.rect.width <= base.rect.width * 0.75
                    && (-base.rect.height * 0.08...base.rect.height * 0.58).contains(offset)
            }
            guard candidates.count == 1, let index = candidates.first, changed.insert(index).inserted,
                  let mark = detachedAccent(for: accent.text) else { return nil }
            let base = bases[index]
            bases[index] = .init(text: base.text + mark, rect: base.rect.union(accent.rect), baseline: base.baseline)
        }
        return bases
    }

    // Recover positioned scripts before PDFKit flattens the glyphs into reading order.
    static func inlineLayout(_ glyphs: [PDFTextLayout.Glyph], baseline: CGFloat,
                                     fontHeight: CGFloat) -> [PDFTextLayout.Glyph]? {
        let baselineTolerance = max(1.5, fontHeight * 0.20)
        let raised = Dictionary(uniqueKeysWithValues: zip("0123456789+−-", "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁻"))
        let lowered = Dictionary(uniqueKeysWithValues: zip("0123456789+−-", "₀₁₂₃₄₅₆₇₈₉₊₋₋"))
        guard let merged = mergingDetachedAccents(glyphs) else { return nil }
        var pending = merged.sorted { $0.rect.midX < $1.rect.midX }
        var output: [PDFTextLayout.Glyph] = []
        while let first = pending.first {
            pending.removeFirst()
            let text: String
            var bounds = first.rect
            var glyphBaseline = first.baseline
            if ["⎛", "⎝", "⎞", "⎠"].contains(first.text) {
                let isLeft = first.text == "⎛" || first.text == "⎝"
                let isUpper = first.text == "⎛" || first.text == "⎞"
                let mate = isLeft ? (isUpper ? "⎝" : "⎛") : (isUpper ? "⎠" : "⎞")
                guard let next = pending.first, next.text == mate,
                      abs(next.rect.midX - first.rect.midX) <= max(0.7, first.rect.width * 0.2),
                      (isUpper ? first.rect.midY > next.rect.midY : first.rect.midY < next.rect.midY),
                      abs(next.rect.midY - first.rect.midY) <= fontHeight * 1.25 else { return nil }
                pending.removeFirst()
                bounds = bounds.union(next.rect)
                glyphBaseline.y = baseline
                text = isLeft ? "(" : ")"
            } else if abs(first.baseline.y - baseline) <= baselineTolerance {
                text = first.text
            } else {
                let offset = first.baseline.y - baseline
                let script = offset > 0 ? raised : lowered
                guard let last = output.last, let preceding = last.text.last,
                      abs(offset) <= fontHeight * 0.9,
                      first.rect.height <= fontHeight * 0.95,
                      (-fontHeight * 0.18...fontHeight * 0.36).contains(first.rect.minX - last.rect.maxX),
                      first.text.count == 1, let value = first.text.first,
                      let positioned = script[value] else { return nil }
                let previousOffset = last.baseline.y - baseline
                if abs(previousOffset) > baselineTolerance {
                    guard abs(previousOffset - offset) <= baselineTolerance,
                          script.values.contains(preceding), value.isNumber else { return nil }
                } else {
                    guard preceding.isLetter || preceding.isNumber || ")]".contains(preceding) else { return nil }
                }
                if !value.isNumber {
                    guard let next = pending.first, next.text.count == 1, next.text.first?.isNumber == true,
                          abs(next.baseline.y - first.baseline.y) <= baselineTolerance else { return nil }
                }
                text = String(positioned)
            }
            output.append(.init(text: text, rect: bounds, baseline: glyphBaseline))
        }
        return output
    }

    func detail(at point: CGPoint) -> FormulaCircleDetail? {
        let glyphs = inlineGlyphs.filter { $0.rect.contains(point) }
        if let glyph = glyphs.first, glyphs.count == 1 {
            return FormulaCircleDetail(region: glyph.rect, result: MathSymbolReading.detail(glyph.text), isGlyph: true)
        }
        let candidates = fractions.filter { $0.layout.region.contains(point) }
        guard candidates.count == 1, let part = candidates.first, let hit = part.layout.hitTest(point) else { return nil }
        return NativeFractionReadingSelection.geometryDetail(for: hit, fraction: part.layout)
    }
}
