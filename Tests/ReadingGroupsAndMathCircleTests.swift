import PDFKit
import SwiftUI
import UIKit
import XCTest
import Vision
@testable import PdfVocab

final class ReadingPhraseGrouperTests: XCTestCase {
    func testReadingGroupsFromProseAndAcademicSentences() throws {
        XCTAssertNotNil(EnglishReadingTagger.bundled, "The reading group tagger must work with packaged assets and no system downloads.")
        let examples: [(String, String, String?)] = [
            ("She looked up the unfamiliar word before class.", "looked", "looked up"),
            ("She looked up the unfamiliar word before class.", "up", "looked up"),
            ("She looked up the unfamiliar word before class.", "word", "unfamiliar word"),
            ("She looked up at the sky.", "looked", nil),
            ("She looked up the chimney.", "looked", nil),
            ("They carried out the experiment twice.", "out", "carried out"),
            ("She took into account the measurement error.", "account", "took into account"),
            ("The board turned the offer down after the vote.", "turned", "turned the offer down"),
            ("The crew put the fire out before dawn.", "out", "put the fire out"),
            ("The driver turned the car down the street.", "turned", nil),
            ("The researchers did not rule out a sampling error.", "not", "did not rule out"),
            ("The report does not completely rule out a leak.", "completely", "does not completely rule out"),
            ("The researchers did not rule out a sampling error.", "out", "did not rule out"),
            ("The results don't support that conclusion.", "don't", "don't support"),
            ("The shear load could not explain the failure.", "explain", "could not explain"),
            ("The two readings didn't differ by much.", "differ", "didn't differ by much"),
            ("The normal force does no work along this path.", "work", "does no work"),
            ("I could hardly hear the announcement.", "hardly", "could hardly hear"),
            ("The coefficient of friction did not change under load.", "friction", "coefficient of friction"),
            ("The small trial found no statistically significant difference.", "difference", "no statistically significant difference"),
            ("A statistically significant result is not necessarily useful.", "necessarily", "not necessarily"),
            ("A high-frequency signal was recorded.", "signal", "high-frequency signal"),
            ("The bank financed the path along the river bank.", "river", "river bank"),
            ("The result, based on three trials, was published.", "result", nil),
            ("Wait, for once, before answering.", "Wait", nil),
            ("charge charge 3.2 +", "charge", nil),
            ("omega delta", "omega", nil),
        ]
        for (sentence, selected, expected) in examples {
            XCTAssertEqual(try group(in: sentence, selected: selected)?.sourceSurface, expected,
                           "\(sentence) • \(selected)")
        }
    }

    func testWrapAndExactOccurrenceKeepOriginalUTF16Coordinates() throws {
        let text = "😀 The trial shows the rate\nof change over time. The new rate of change is lower."
        let result = try XCTUnwrap(group(in: text, selected: "rate", origin: 41, allowWrap: true))
        XCTAssertEqual(result.sourceSurface, "rate of change")
        XCTAssertEqual(result.sourceSpan.location, 41 + (text as NSString).range(of: "rate").location)
        XCTAssertEqual(result.sourceSpan.length, "rate\nof change".utf16.count)
        XCTAssertNil(try group(in: text, selected: "rate", origin: 41, allowWrap: false))
        XCTAssertNil(try group(in: "An estimate of\n\nchange was reported.", selected: "change", allowWrap: false))
    }

    @MainActor
    func testNativePDFPhraseWrapRequiresTrustedSingleColumn() throws {
        for secondLineX in [50.0, 330.0] {
            let doc = try XCTUnwrap(PDFDocument(data: UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 720, height: 780))
                .pdfData { context in
                    context.beginPage()
                    let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 17)]
                    ("The controller reports the rate" as NSString).draw(at: CGPoint(x: 50, y: 100), withAttributes: attributes)
                    ("of change once every few seconds." as NSString).draw(at: CGPoint(x: secondLineX, y: 121), withAttributes: attributes)
                }))
            let page = try XCTUnwrap(doc.page(at: 0))
            let source = try XCTUnwrap(page.string)
            let raw = source as NSString
            let anchor = try XCTUnwrap(UTF16Span(range: raw.range(of: "rate"), in: source))
            let end = NSMaxRange(raw.range(of: "change"))
            let span = UTF16Span(location: anchor.location, length: end - anchor.location)
            let selection = try XCTUnwrap(page.selection(for: try XCTUnwrap(span.nsRange(in: source))))
            let contextual = ContextSelectionRouter.route(selection: selection, page: page,
                documentSHA256: "wrapped", pageIndex: 0, displaySurface: "rate of change", geometryQuality: .word,
                generation: 1, verifiedPhraseGroupSpan: span, verifiedPhraseAnchorSpan: anchor)
            if secondLineX == 50.0 {
                let context = try XCTUnwrap(contextual?.sentenceContext)
                XCTAssertEqual(try ContextualTranslationRequest.make(from: context, verifiedPhraseGroupSpan: span)
                    .selectedSourcePhrase, "rate of change")
            } else {
                XCTAssertNil(contextual)
            }
        }
    }

    private func group(in source: String, selected: String, origin: Int = 0, allowWrap: Bool = false) throws
        -> ReadingPhraseGroup? {
        let range = (source as NSString).range(of: selected)
        let absolute = UTF16Span(location: origin + range.location, length: range.length)
        let span = UTF16Span(location: origin, length: source.utf16.count)
        let context = SentenceContext(documentSHA256: "fixture", pageIndex: 0, blockID: "page",
                                     text: source, displayLineText: source, displaySentenceText: source,
                                     sourceSpan: span, displaySpan: UTF16Span(location: 0, length: span.length),
                                     selectedSourceSpans: [absolute], selectedDisplaySpans: [], kind: .layoutBlock)
        return ReadingPhraseGrouper.group(in: context, selected: absolute,
                                          sourceText: nil, allowsLineWrap: allowWrap)
    }
}

final class MathCircleTests: XCTestCase {
    func testCircleAcceptsLooseClosingStrokeAndUsesActualOutline() {
        let bounds = CGRect(x: 100, y: 50, width: 125, height: 65)
        let points = Self.ellipse(in: bounds, revolution: 0.94)
        XCTAssertTrue(MathCircle.accepts(points))
        XCTAssertTrue(MathCircle(points).contains(CGPoint(x: bounds.midX, y: bounds.midY)))
        XCTAssertFalse(MathCircle(points).contains(CGPoint(x: bounds.minX + 1, y: bounds.minY + 1)))
        XCTAssertFalse(MathCircle.accepts(Self.ellipse(in: bounds, revolution: 0.5)))
        XCTAssertFalse(MathCircle.accepts(Self.ellipse(in: bounds.insetBy(dx: 0, dy: 29))))
        XCTAssertFalse(MathCircle.accepts((0..<20).map { CGPoint(x: $0 * 6, y: $0 * 2) }))
    }

    @MainActor
    func testScannedFractionReadsNumeratorAndDenominatorFromSeparateImageRows() throws {
        func makeImage(withTrailingText: Bool) throws -> CGImage {
            let size = CGSize(width: 210, height: 150)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor.black.setFill()
                context.fill(CGRect(x: 26, y: 73, width: 122, height: 3))
                let font = UIFont.monospacedSystemFont(ofSize: 43, weight: .regular)
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.black]
                ("73" as NSString).draw(at: CGPoint(x: 61, y: 12), withAttributes: attributes)
                ("91" as NSString).draw(at: CGPoint(x: 61, y: 83), withAttributes: attributes)
                if withTrailingText {
                    ("=" as NSString).draw(at: CGPoint(x: 167, y: 46), withAttributes: attributes)
                }
            }
            return try XCTUnwrap(image.cgImage)
        }

        let image = try makeImage(withTrailingText: false)
        let rows = try XCTUnwrap(ScannedFormulaReading.stackedFractionRows(in: image))
        XCTAssertLessThan(rows.numerator.image.width, 122)
        XCTAssertLessThan(rows.denominator.image.width, 122)
        let candidate = try XCTUnwrap(ScannedFormulaReading.recognize(in: image))
        let result = ScannedFormulaReading.readingResult(for: candidate)
        XCTAssertEqual(result.status, .parsedOCR)
        XCTAssertEqual(result.latex, #"\frac{73}{91}"#)
        guard case let .fraction(numerator, denominator) = candidate else { return XCTFail("Expected two OCR rows") }
        XCTAssertGreaterThan(numerator.bounds.minY, denominator.bounds.maxY)
        let rightDigit = try XCTUnwrap(denominator.glyphs.last)
        let crop = CGRect(x: 100, y: 200, width: 210, height: 150)
        let hit = CGPoint(x: crop.minX + rightDigit.bounds.midX * crop.width,
                          y: crop.minY + rightDigit.bounds.midY * crop.height)
        let detail = try XCTUnwrap(ReaderCoordinator.scannedFractionDetail(at: hit, crop: crop,
                                                                          rows: [numerator, denominator]))
        XCTAssertTrue(detail.isGlyph)
        XCTAssertEqual(detail.readingResult?.sourceText, "1")
        XCTAssertNil(ScannedFormulaReading.stackedFractionRows(in: try makeImage(withTrailingText: true)))
    }

    func testScannedFractionRowsPreserveOperatorsAndRecognizedUnits() throws {
        XCTAssertEqual(ScannedFormulaReading.fractionRowLatex("r + H"), "r+H")
        XCTAssertEqual(ScannedFormulaReading.fractionRowLatex("2x − 1"), "2x-1")
        XCTAssertEqual(ScannedFormulaReading.fractionRowLatex("360°"), #"360^{\circ}"#)
        XCTAssertEqual(ScannedFormulaReading.fractionRowLatex("60 min"), #"60\,\mathrm{min}"#)
        XCTAssertEqual(ScannedFormulaReading.fractionRowLatex("120 S"), #"120\,\mathrm{S}"#)
        for text in ["m in", "abc", "x2", "4 5", "3 .4", "(a+b", "123 seconds"] {
            XCTAssertNil(ScannedFormulaReading.fractionRowLatex(text), text)
        }

        let top = ScannedFormulaReading.RecognizedRow(text: "360°", bounds: .zero, glyphs: [])
        let bottom = ScannedFormulaReading.RecognizedRow(text: "24 h", bounds: .zero, glyphs: [])
        let result = ScannedFormulaReading.readingResult(for: .fraction(numerator: top, denominator: bottom))
        XCTAssertEqual(result.status, .parsedOCR)
        XCTAssertTrue(try XCTUnwrap(result.latex).contains(#"\frac"#))
        XCTAssertTrue(try XCTUnwrap(result.latex).contains(#"\mathrm"#))
    }

    @MainActor
    func testRasterizedOpenStaxFractionPreservesTheExactRadicalScope() async throws {
        guard let url = Bundle(for: Self.self).url(forResource: "OpenStax-CalculusVolume1-OP", withExtension: "pdf") else {
            throw XCTSkip("The reader-tools workflow fetches the original PDF.")
        }
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 172)?.pageRef)
        let crop = CGRect(x: 154.1, y: 263, width: 43.7, height: 28)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 8
        let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: crop.size))
            context.cgContext.translateBy(x: -crop.minX, y: crop.maxY)
            context.cgContext.scaleBy(x: 1, y: -1)
            context.cgContext.drawPDFPage(page)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "OpenStax-scanned-radical-in-fraction"
        attachment.lifetime = .keepAlways
        add(attachment)
        let bitmap = try XCTUnwrap(image.cgImage)
        let rows = try XCTUnwrap(ScannedFormulaReading.stackedFractionRows(in: bitmap))
        let radical = try XCTUnwrap(ScannedFormulaReading.radicalBands(in: rows.numerator))
        for (name, part) in [("operand", radical.operand), ("tail", try XCTUnwrap(radical.suffix)), ("denominator", rows.denominator)] {
            let margin = max(6, part.image.height / 4)
            let size = CGSize(width: part.image.width + 2 * margin, height: part.image.height + 2 * margin)
            let padding = UIGraphicsImageRendererFormat()
            padding.scale = 1
            let isolated = UIGraphicsImageRenderer(size: size, format: padding).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIImage(cgImage: part.image).draw(at: CGPoint(x: margin, y: margin))
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.recognitionLanguages = ["en-US"]
            try VNImageRequestHandler(cgImage: XCTUnwrap(isolated.cgImage)).perform([request])
            let observed = (request.results ?? []).compactMap { result in
                result.topCandidates(1).first.map { "\($0.string) (\($0.confidence), width=\(result.boundingBox.width))" }
            }
            let ordered = ScannedFormulaReading.readSeparatedArithmetic(part)?.text
            print("OpenStax radical \(name), ink \(part.image.width)x\(part.image.height): \(observed), ordered=\(ordered ?? "unconfirmed")")
        }
        let candidate = try XCTUnwrap(ScannedFormulaReading.recognize(in: bitmap))
        let result = ScannedFormulaReading.readingResult(for: candidate)
        XCTAssertEqual(result.status, .parsedOCR)
        XCTAssertEqual(result.latex?.filter { !$0.isWhitespace }, #"\frac{\sqrt{x+2}-1}{x+1}"#, result.sourceText)
        guard case .fraction(let numerator, let denominator) = candidate else { return XCTFail("Expected a fraction") }
        XCTAssertEqual(numerator.glyphs.first?.text, "√")
        try await attachScannedFormulaCard(result, source: image, name: "OpenStax-scanned-radical-formula-card")

        let originalDigit = try XCTUnwrap(denominator.glyphs.last).bounds
        let angle = CGFloat.pi / 90
        let tiltedSize = CGSize(width: image.size.width + 4, height: image.size.height + 4)
        let tilted = UIGraphicsImageRenderer(size: tiltedSize, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: tiltedSize))
            context.cgContext.translateBy(x: tiltedSize.width / 2, y: tiltedSize.height / 2)
            context.cgContext.rotate(by: angle)
            image.draw(at: CGPoint(x: -image.size.width / 2, y: -image.size.height / 2))
        }
        let tiltedCandidate = try XCTUnwrap(ScannedFormulaReading.recognize(in: XCTUnwrap(tilted.cgImage)))
        XCTAssertEqual(ScannedFormulaReading.readingResult(for: tiltedCandidate).latex, result.latex)
        guard case .fraction(let tiltedNumerator, let tiltedDenominator) = tiltedCandidate else {
            return XCTFail("Expected the same fraction after correcting a two-degree photo tilt")
        }
        let relative = CGPoint(x: (originalDigit.midX - 0.5) * image.size.width,
                               y: (0.5 - originalDigit.midY) * image.size.height)
            .applying(CGAffineTransform(rotationAngle: angle))
        let hit = CGPoint(x: 0.5 + relative.x / tiltedSize.width, y: 0.5 - relative.y / tiltedSize.height)
        let detail = ReaderCoordinator.scannedFractionDetail(at: hit, crop: CGRect(x: 0, y: 0, width: 1, height: 1),
                                                            rows: [tiltedNumerator, tiltedDenominator])
        XCTAssertTrue(detail?.isGlyph == true)
        XCTAssertEqual(detail?.readingResult?.sourceText, "1")
    }

    @MainActor
    func testScannedNestedFractionPreservesBothBarsAndItsInnerDenominator() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 266, height: 224), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 266, height: 224))
            UIColor.black.setFill()
            context.fill(CGRect(x: 81, y: 67, width: 104, height: 3))
            context.fill(CGRect(x: 32, y: 143, width: 202, height: 3))
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 42, weight: .regular),
                                                            .foregroundColor: UIColor.black]
            for (text, y) in [("73", 8), ("91", 76), ("25", 153)] {
                let string = text as NSString
                string.draw(at: CGPoint(x: (266 - string.size(withAttributes: attributes).width) / 2, y: CGFloat(y)),
                            withAttributes: attributes)
            }
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "scanned-nested-fraction"
        attachment.lifetime = .keepAlways
        add(attachment)
        let candidate = try XCTUnwrap(ScannedFormulaReading.recognize(in: XCTUnwrap(image.cgImage)))
        let result = ScannedFormulaReading.readingResult(for: candidate)
        XCTAssertEqual(result.status, .parsedOCR)
        XCTAssertEqual(result.latex, #"\frac{\frac{73}{91}}{25}"#)
        guard case .fraction(let numerator, let denominator) = candidate else { return XCTFail("Expected a nested fraction") }
        let innerDenominator = try XCTUnwrap(numerator.nestedRows.last)
        XCTAssertEqual(innerDenominator.text, "91")
        let target = try XCTUnwrap(innerDenominator.glyphs.last).bounds
        let detail = try XCTUnwrap(ReaderCoordinator.scannedFractionDetail(at: CGPoint(x: target.midX, y: target.midY),
            crop: CGRect(x: 0, y: 0, width: 1, height: 1), rows: [numerator, denominator]))
        XCTAssertTrue(detail.isGlyph)
        XCTAssertEqual(detail.readingResult?.sourceText, "1")
    }

    func testScanRestoresSignedExponentOnlyWhenInkIsRaised() throws {
        let text = "2.35 × 10 −9 s ≈ 2.35 ns"
        let characters = text.filter { !$0.isWhitespace }
        func glyphs(raised: Bool) -> [ScannedFormulaReading.RecognizedRow.Glyph] {
            characters.enumerated().map { index, character in
                let script = raised && (7...8).contains(index)
                let y: CGFloat = script ? (character == "−" ? 31 : 23) : 8
                let height: CGFloat = script ? (character == "−" ? 3 : 15) : 24
                return .init(text: String(character), bounds: CGRect(x: index * 13, y: Int(y), width: 10, height: Int(height)))
            }
        }
        XCTAssertEqual(ScannedFormulaReading.restoreRaisedNumbers(in: text, glyphs: glyphs(raised: false)), text)
        let restored = ScannedFormulaReading.restoreRaisedNumbers(in: text, glyphs: glyphs(raised: true))
        XCTAssertEqual(restored, "2.35 × 10⁻⁹ s ≈ 2.35 ns")
        let parsed = try XCTUnwrap(MathReadingService.resolve(restored))
        XCTAssertTrue(try XCTUnwrap(parsed.latex).contains("^{-9}"))
        XCTAssertTrue(try XCTUnwrap(parsed.latex).contains(#"\approx"#))
    }

    @MainActor
    func testScannedApproximateSignRequiresTwoWaves() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 60, height: 46)
        let bounds = CGRect(origin: .zero, size: size)
        for (profile, expected) in [([11, 4, 8, 13, 16, 8], "≈"), ([4, 6, 8, 10, 12, 14], "=")] {
            let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.white.setFill()
                context.fill(bounds)
                let drawing = context.cgContext
                drawing.setStrokeColor(UIColor.black.cgColor)
                drawing.setLineWidth(3)
                for lineOffset in [0, 24] {
                    drawing.move(to: CGPoint(x: 0, y: profile[0] + lineOffset))
                    for (index, y) in profile.enumerated() {
                        drawing.addLine(to: CGPoint(x: index * 10 + 5, y: y + lineOffset))
                    }
                    drawing.addLine(to: CGPoint(x: 60, y: profile[5] + lineOffset))
                    drawing.strokePath()
                }
            }
            var glyphs = [ScannedFormulaReading.RecognizedRow.Glyph(text: "=", bounds: CGRect(x: 0, y: 0, width: 1, height: 1))]
            let corrected = ScannedFormulaReading.restoreApproximateRelations(in: "=", image: try XCTUnwrap(image.cgImage), glyphs: &glyphs)
            XCTAssertEqual(corrected, expected)
            XCTAssertEqual(glyphs.first?.text, expected)
        }
    }

    @MainActor
    func testPrintedExponentFallbackSeparatesFourFromAnActualAsterisk() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let glyphs: [(text: String, expected: Character?)] = [("4", "4"), ("*", nil)]
        let font = try XCTUnwrap(UIFont(name: "TimesNewRomanPSMT", size: 48))
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.black]
        for (text, expected) in glyphs {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 65), format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 60, height: 65))
                (text as NSString).draw(at: CGPoint(x: 8, y: 4), withAttributes: attributes)
            }
            let unit = try XCTUnwrap(image.cgImage)
            XCTAssertEqual(PrintedMathDigit.recognize(unit), expected)
        }
    }

    @MainActor
    func testScannedEquationPreservesNonBaselineDigitAndItsHitTarget() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 280, height: 85)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let main: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 40, weight: .regular),
                                                        .foregroundColor: UIColor.black]
            let raised: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 25, weight: .regular),
                                                          .foregroundColor: UIColor.black]
            let baseline = "100 = 10" as NSString
            baseline.draw(at: CGPoint(x: 22, y: 24), withAttributes: main)
            ("2" as NSString).draw(at: CGPoint(x: 22 + baseline.size(withAttributes: main).width - 5, y: 15), withAttributes: raised)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "scanned-equation-raised-digit"
        attachment.lifetime = .keepAlways
        add(attachment)
        let candidate = try XCTUnwrap(ScannedFormulaReading.recognize(in: XCTUnwrap(image.cgImage)))
        let result = ScannedFormulaReading.readingResult(for: candidate)
        XCTAssertEqual(result.status, .parsedOCR)
        XCTAssertTrue(try XCTUnwrap(result.latex).contains("^{2}"), result.sourceText)
        guard case .oneLine(let line) = candidate else { return XCTFail("Expected a single equation") }
        let glyph = try XCTUnwrap(line.glyphs.last)
        let detail = try XCTUnwrap(ReaderCoordinator.scannedFractionDetail(at: CGPoint(x: glyph.bounds.midX, y: glyph.bounds.midY),
            crop: CGRect(x: 0, y: 0, width: 1, height: 1), rows: [line], permitsWholeRow: false))
        XCTAssertTrue(detail.isGlyph)
        XCTAssertEqual(detail.readingResult?.sourceText, "²")
        XCTAssertEqual(detail.readingResult?.latex, "{}^{2}")

        let bitmap = try XCTUnwrap(image.cgImage)
        let misread = ScannedFormulaReading.alignedSingleLine("100 = 10*", image: bitmap,
                                                             observationBounds: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertTrue(try XCTUnwrap(ScannedFormulaReading.readingResult(for: misread).latex).contains("^{2}"))
    }

    @MainActor
    func testRasterizedOpenStaxQuadraticKeepsItsSquare() async throws {
        guard let url = Bundle(for: Self.self).url(forResource: "OpenStax-CalculusVolume1-OP", withExtension: "pdf") else {
            throw XCTSkip("The reader-tools workflow fetches the original PDF.")
        }
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 18)?.pageRef)
        let crop = CGRect(x: 157, y: 453, width: 81.5, height: 17)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 8
        let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: crop.size))
            context.cgContext.translateBy(x: -crop.minX, y: crop.maxY)
            context.cgContext.scaleBy(x: 1, y: -1)
            context.cgContext.drawPDFPage(page)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "OpenStax-quadratic-scanned-square"
        attachment.lifetime = .keepAlways
        add(attachment)
        let candidate = try XCTUnwrap(ScannedFormulaReading.recognize(in: XCTUnwrap(image.cgImage)))
        let result = ScannedFormulaReading.readingResult(for: candidate)
        XCTAssertEqual(result.status, .parsedOCR)
        XCTAssertEqual(result.latex?.filter { !$0.isWhitespace }, "f(x)=3x^{2}+2x-1", result.sourceText)
        try await attachScannedFormulaCard(result, source: image, name: "OpenStax-quadratic-math-card-original-and-rendering")
    }

    @MainActor
    func testRasterizedOpenStaxEquationPreservesFiveRadicalsAndItsExponent() async throws {
        guard let url = Bundle(for: Self.self).url(forResource: "OpenStax-CalculusVolume1-OP", withExtension: "pdf") else {
            throw XCTSkip("The reader-tools workflow fetches the original PDF.")
        }
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 18)?.pageRef)
        let crop = CGRect(x: 123.5, y: 301, width: 209.3, height: 16)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 8
        let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: crop.size))
            context.cgContext.translateBy(x: -crop.minX, y: crop.maxY)
            context.cgContext.scaleBy(x: 1, y: -1)
            context.cgContext.drawPDFPage(page)
        }
        let original = XCTAttachment(image: image)
        original.name = "OpenStax-five-radicals-source"
        original.lifetime = .keepAlways
        add(original)
        let bitmap = try XCTUnwrap(image.cgImage)
        let layout = try XCTUnwrap(ScannedRadicalLine.separate(in: bitmap))
        XCTAssertEqual(layout.marks.count, 5)
        let cleaned = XCTAttachment(image: UIImage(cgImage: layout.image))
        cleaned.name = "OpenStax-five-radicals-remaining-ink"
        cleaned.lifetime = .keepAlways
        add(cleaned)
        let candidate = try XCTUnwrap(ScannedFormulaReading.recognize(in: bitmap))
        let result = ScannedFormulaReading.readingResult(for: candidate)
        let expected = try XCTUnwrap(MathReadingService.resolve(
            #"f(\sqrt{2})=3(\sqrt{2})^{2}+2\sqrt{2}-1=6+2\sqrt{2}-1=5+2\sqrt{2}"#
        ))
        XCTAssertEqual(result.status, .parsedOCR, result.sourceText)
        XCTAssertEqual(result.ast, expected.ast, result.sourceText)
        XCTAssertEqual(result.latex, expected.latex, result.sourceText)
        guard case .oneLine(let line) = candidate else { return XCTFail("Expected a structured line") }
        for mark in layout.marks {
            let point = CGPoint(x: mark.hook.midX, y: mark.hook.midY)
            let detail = ReaderCoordinator.scannedFractionDetail(at: point, crop: CGRect(x: 0, y: 0, width: 1, height: 1),
                                                                rows: [line], permitsWholeRow: false)
            XCTAssertEqual(detail?.readingResult?.sourceText, "√")
        }
        let exponent = try XCTUnwrap(line.glyphs.first(where: { $0.text == "²" }))
        XCTAssertTrue(exponent.bounds.midY > layout.marks[1].hook.midY)
        try await attachScannedFormulaCard(result, source: image, name: "OpenStax-five-radicals-recognized-card")
        try await verifyRasterizedEquationThroughReader(image, cropSize: crop.size, expected: expected,
                                                        detail: layout.marks[0].hook)
    }

    @MainActor
    private func verifyRasterizedEquationThroughReader(_ image: UIImage, cropSize: CGSize,
                                                       expected: MathReadingResult, detail: CGRect) async throws {
        let size = CGSize(width: 340, height: 300)
        let origin = CGPoint(x: 55, y: 134)
        let data = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size)).pdfData { context in
            context.beginPage()
            image.draw(in: CGRect(origin: origin, size: cropSize))
        }
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))
        XCTAssertTrue(PDFTextLayout.scan(on: page).glyphs.isEmpty)
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 620, height: 600))
        view.displayMode = .singlePage
        view.document = document
        view.scaleFactor = 1.45
        view.layoutDocumentView()
        view.go(to: page)
        let imageBox = CGRect(x: origin.x, y: size.height - origin.y - cropSize.height,
                              width: cropSize.width, height: cropSize.height)
        let circle = imageBox.insetBy(dx: -3, dy: -2)
        let outline = [CGPoint(x: circle.minX + 2, y: circle.minY), CGPoint(x: circle.midX, y: circle.minY),
                       CGPoint(x: circle.maxX - 2, y: circle.minY), CGPoint(x: circle.maxX, y: circle.midY),
                       CGPoint(x: circle.maxX - 2, y: circle.maxY), CGPoint(x: circle.midX, y: circle.maxY),
                       CGPoint(x: circle.minX + 2, y: circle.maxY), CGPoint(x: circle.minX, y: circle.midY)]
        var info: SelectionInfo?
        let received = expectation(description: "A circle on the image-only PDF returns the complete scanned line")
        let coordinator = ReaderCoordinator(onPageChanged: { _ in }, onSelectionInfo: { current in
            guard let current else { return }
            if info == nil { received.fulfill() }
            info = current
        })
        coordinator.pdfView = view
        coordinator.setFormulaCircleActive(true)
        coordinator.completeFormulaCircle((outline + [outline[0]]).map { view.convert($0, from: page) })
        await fulfillment(of: [received], timeout: 15)
        let scanned = try XCTUnwrap(info?.mathReadingResult)
        let readerImage = try XCTUnwrap(info?.mathSourceImage)
        let readerCrop = XCTAttachment(image: readerImage)
        readerCrop.name = "OpenStax-five-radicals-reader-crop"
        readerCrop.lifetime = .keepAlways
        add(readerCrop)
        if scanned.status != .parsedOCR, let bitmap = readerImage.cgImage {
            let radicals = ScannedRadicalLine.separate(in: bitmap)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: radicals?.image ?? bitmap).perform([request])
            let observations = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            let optical = radicals.flatMap {
                ScannedFormulaReading.recognizePrintedLine(in: $0.image, transcript: observations.joined(separator: " "))?.text
            }
            print("OpenStax reader crop: \(bitmap.width)x\(bitmap.height), marks=\(radicals?.marks.count ?? 0), text=\(observations), printed=\(optical ?? "unconfirmed")")
        }
        XCTAssertEqual(scanned.status, .parsedOCR, scanned.sourceText)
        XCTAssertEqual(scanned.ast, expected.ast, scanned.sourceText)
        let hook = CGPoint(x: imageBox.minX + detail.midX * cropSize.width,
                           y: imageBox.minY + detail.midY * cropSize.height)
        coordinator.perform(NSSelectorFromString("handleTap:"), with: FormulaDetailTap(point: view.convert(hook, from: page)))
        XCTAssertEqual(info?.mathReadingResult?.sourceText, "√")
        XCTAssertTrue(coordinator.canSelectWholeFormula)
        coordinator.selectWholeFormula()
        XCTAssertEqual(info?.mathReadingResult?.latex, expected.latex)
        coordinator.dismissSelection()
    }

    @MainActor
    private func attachScannedFormulaCard(_ result: MathReadingResult, source: UIImage, name: String) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 510, height: 470)
        let controller = UIHostingController(rootView: MathMeaningCard(result: result, onClose: {}, sourceImage: source))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(150))
        let card = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let preview = XCTAttachment(image: card)
        preview.name = name
        preview.lifetime = .keepAlways
        add(preview)
    }

    @MainActor
    func testScannedFractionReadsUnitConversionFromPixels() throws {
        let size = CGSize(width: 290, height: 158)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        func makeImage(numerator: String = "120 s", cancelled: Bool = false) -> UIImage {
            UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor.black.setFill()
                context.fill(CGRect(x: 42, y: 76, width: 206, height: 3))
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 43, weight: .regular), .foregroundColor: UIColor.black
                ]
                for (text, y) in [(numerator, 12.0), ("60 min", 92.0)] {
                    let value = text as NSString
                    let width = value.size(withAttributes: attributes).width
                    value.draw(at: CGPoint(x: (size.width - width) * 0.5, y: y), withAttributes: attributes)
                }
                if cancelled {
                    UIColor(red: 1, green: 0, blue: 0.53, alpha: 1).setStroke()
                    context.cgContext.setLineWidth(2)
                    context.cgContext.move(to: CGPoint(x: 143, y: 132))
                    context.cgContext.addLine(to: CGPoint(x: 216, y: 109))
                    context.cgContext.strokePath()
                }

            }
        }
        let image = makeImage()
        let candidate = try XCTUnwrap(ScannedFormulaReading.recognize(in: XCTUnwrap(image.cgImage)))
        let result = ScannedFormulaReading.readingResult(for: candidate)
        XCTAssertEqual(result.status, .parsedOCR)
        XCTAssertEqual(result.sourceText, "(120 s)/(60 min)")
        XCTAssertTrue(try XCTUnwrap(result.latex).contains(#"\mathrm"#))

        let siemensImage = try XCTUnwrap(makeImage(numerator: "120 S").cgImage)
        let siemens = try XCTUnwrap(ScannedFormulaReading.recognize(in: siemensImage))
        XCTAssertEqual(ScannedFormulaReading.readingResult(for: siemens).sourceText, "(120 S)/(60 min)")

        let withCancellation = try XCTUnwrap(makeImage(cancelled: true).cgImage)
        let markedRows = try XCTUnwrap(ScannedFormulaReading.stackedFractionRows(in: withCancellation))
        XCTAssertTrue(ScannedFormulaReading.hasPrintedCancellation(in: withCancellation,
                            rowBounds: [markedRows.numerator.bounds, markedRows.denominator.bounds]))
        let uncertain = try XCTUnwrap(ScannedFormulaReading.recognize(in: withCancellation))
        XCTAssertEqual(ScannedFormulaReading.readingResult(for: uncertain).status, .needsReview)
        XCTAssertNil(ScannedFormulaReading.readingResult(for: uncertain).latex)
    }

    @MainActor
    func testOpenStaxPrintedFractionRetainsItsValuesWhenRasterized() async throws {
        guard let url = Bundle(for: Self.self).url(forResource: "OpenStax-CalculusVolume1-OP", withExtension: "pdf") else {
            throw XCTSkip("The reader-tools workflow fetches the original PDF.")
        }
        let document = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(document.page(at: 20)?.pageRef)
        let crop = CGRect(x: 363.95, y: 672, width: 6.1, height: 23.2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 10
        let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: crop.size))
            context.cgContext.translateBy(x: -crop.minX, y: crop.maxY)
            context.cgContext.scaleBy(x: 1, y: -1)
            context.cgContext.drawPDFPage(page)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "OpenStax-rasterized-two-thirds"
        attachment.lifetime = .keepAlways
        add(attachment)
        let source = try XCTUnwrap(image.cgImage)
        XCTAssertNotNil(ScannedFormulaReading.stackedFractionRows(in: source))

        let size = CGSize(width: 300, height: 300)
        let raster = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size)).pdfData { context in
            context.beginPage()
            image.draw(in: CGRect(x: 145, y: 137, width: crop.width, height: crop.height))
        }
        let rasterDocument = try XCTUnwrap(PDFDocument(data: raster))
        let rasterPage = try XCTUnwrap(rasterDocument.page(at: 0))
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 600, height: 650))
        view.displayMode = .singlePage
        view.document = rasterDocument
        view.maxScaleFactor = 4
        view.scaleFactor = 3
        view.layoutDocumentView()
        view.go(to: rasterPage)

        let bounds = CGRect(x: 144.5, y: size.height - 137 - crop.height - 0.5,
                            width: crop.width + 1, height: crop.height + 1)
        let contour = [CGPoint(x: 0.1, y: 0), CGPoint(x: 0.5, y: 0), CGPoint(x: 0.9, y: 0),
                       CGPoint(x: 1, y: 0.5), CGPoint(x: 0.9, y: 1), CGPoint(x: 0.5, y: 1),
                       CGPoint(x: 0.1, y: 1), CGPoint(x: 0, y: 0.5), CGPoint(x: 0.1, y: 0)]
        let points = contour.map {
            view.convert(CGPoint(x: bounds.minX + $0.x * bounds.width, y: bounds.minY + $0.y * bounds.height),
                         from: rasterPage)
        }
        var info: SelectionInfo?
        let received = expectation(description: "Formula circle returns a scan result")
        let coordinator = ReaderCoordinator(onPageChanged: { _ in }, onSelectionInfo: { current in
            guard let current else { return }
            XCTAssertTrue(Thread.isMainThread, "OCR updates the reader and its selection on the main thread")
            if info == nil { received.fulfill() }
            info = current
        })
        coordinator.pdfView = view
        coordinator.setFormulaCircleActive(true)
        coordinator.completeFormulaCircle(points)
        await fulfillment(of: [received], timeout: 10)
        XCTAssertEqual(info?.mathReadingResult?.status, .parsedOCR)
        XCTAssertEqual(info?.mathReadingResult?.latex, #"\frac{2}{3}"#)
        XCTAssertNotNil(info?.mathSourceImage)
        let denominator = CGPoint(x: 148.05, y: size.height - 137 - crop.height + 7.6)
        let tap = FormulaDetailTap(point: view.convert(denominator, from: rasterPage))
        coordinator.perform(NSSelectorFromString("handleTap:"), with: tap)
        XCTAssertEqual(info?.mathReadingResult?.sourceText, "3")
        XCTAssertEqual(info?.mathReadingResult?.status, .parsedOCR)
        XCTAssertTrue(coordinator.canSelectWholeFormula)
        coordinator.selectWholeFormula()
        XCTAssertEqual(info?.mathReadingResult?.latex, #"\frac{2}{3}"#)
        coordinator.dismissSelection()

    }

    @MainActor
    func testRasterFixtureHasAnImageAndNoVisibleNativeGlyphs() throws {
        let document = try XCTUnwrap(PDFDocument(data: HumanReadingAuditFixture.scanPDF()))
        let page = try XCTUnwrap(document.page(at: 0))
        let scan = PDFTextLayout.scan(on: page)
        XCTAssertTrue(scan.glyphs.isEmpty)
        XCTAssertTrue(scan.imageBounds.contains { $0.contains(CGPoint(x: 85, y: 278)) })
    }

    @MainActor
    func testTimeDependentSchrodingerPreservesThreeFractionsAndSourceGlyphs() throws {
        let data = HumanReadingAuditFixture.schrodingerPDF(raster: false)
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))
        let scan = PDFTextLayout.scan(on: page)
        let fractions = NativeFractionLayout.detect(in: scan)
        let indices = Set(scan.glyphs.indices.filter { !scan.glyphs[$0].text.allSatisfy(\.isWhitespace) })
        let contents = "PDFKit=\(page.string ?? "") scan=\(scan.glyphs.map(\.text).joined(separator: "|")) "
            + "fraction rows=\(fractions.map { $0.orderedGlyphs.map(\.glyph.text).joined() })"
            + " fraction LaTeX=\(fractions.map { NativeFractionReadingSelection.geometryResult(for: $0)?.latex ?? "?" })"
        if fractions.count != 3 {
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "com.adobe.pdf")
            attachment.name = "schrodinger-native-vector-fixture.pdf"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertEqual(fractions.count, 3, contents)
        let expected = try XCTUnwrap(MathReadingService.resolve(
            #"-\frac{\hbar^{2}}{2m}\frac{\partial^{2}\Psi(x,t)}{\partial x^{2}}+U(x,t)\Psi(x,t)=i\hbar\frac{\partial\Psi(x,t)}{\partial t}"#
        ))
        XCTAssertEqual(expected.status, .parsedText)
        let equation = try XCTUnwrap(NativeEquationCircleSelection.build(glyphs: scan.glyphs, enclosedIndices: indices,
                                                                         fractions: fractions), contents)
        XCTAssertEqual(equation.whole.readingResult?.latex, expected.latex)
        XCTAssertEqual(equation.whole.readingResult?.ast, expected.ast)
        XCTAssertTrue(indices.allSatisfy { equation.whole.region.contains(scan.glyphs[$0].rect) })

        for text in ["∂", "²"] {
            let glyph = try XCTUnwrap(fractions[1].denominator.glyphs.first { $0.glyph.text == text })
            let point = CGPoint(x: glyph.glyph.rect.midX, y: glyph.glyph.rect.midY)
            let detail = try XCTUnwrap(equation.detail(at: point))
            XCTAssertTrue(detail.isGlyph)
            XCTAssertEqual(detail.readingResult?.sourceText, text)
            XCTAssertEqual(detail.region, glyph.glyph.rect)
        }
        let rule = fractions[1].rule
        let bar = CGPoint(x: (rule.start.x + rule.end.x) / 2, y: (rule.start.y + rule.end.y) / 2)
        XCTAssertEqual(equation.detail(at: bar)?.readingResult?.sourceText, "(∂²Ψ(x,t))/(∂x²)")
        let missing = indices.subtracting([fractions[1].denominator.glyphs[0].sourceIndex])
        XCTAssertNil(NativeEquationCircleSelection.build(glyphs: scan.glyphs, enclosedIndices: missing,
                                                          fractions: fractions))
    }

    @MainActor
    func testDrawnRadicalBarRecoversTheOperandAndKeepsTheRightParenthesisOutside() throws {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
        let data = renderer.pdfData { context in
            context.beginPage()
            let font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
            let attributes: [NSAttributedString.Key: Any] = [.font: font]
            ("f(" as NSString).draw(at: CGPoint(x: 18, y: 97), withAttributes: attributes)
            ("2" as NSString).draw(at: CGPoint(x: 45, y: 97), withAttributes: attributes)
            (")=3" as NSString).draw(at: CGPoint(x: 54, y: 97), withAttributes: attributes)

            let vertices = [CGPoint(x: 36, y: 105), CGPoint(x: 38, y: 102), CGPoint(x: 41, y: 115),
                            CGPoint(x: 45, y: 97), CGPoint(x: 54, y: 97)]
            for (start, end) in zip(vertices, vertices.dropFirst()) {
                context.cgContext.setLineWidth(0.4)
                context.cgContext.move(to: start)
                context.cgContext.addLine(to: end)
                context.cgContext.strokePath()
            }
        }
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))
        let scan = PDFTextLayout.scan(on: page)
        let mark = try XCTUnwrap(scan.radicalMarks.first)
        XCTAssertEqual(scan.radicalMarks.count, 1)
        XCTAssertTrue(scan.horizontalRules.isEmpty)
        let glyphs = scan.glyphs.filter { !$0.text.allSatisfy(\.isWhitespace) }
        let equation = try XCTUnwrap(NativeEquationCircleSelection.buildVectorRadicals(glyphs: glyphs, marks: [mark]))
        let expected = try XCTUnwrap(MathReadingService.resolve(#"f(\sqrt{2})=3"#))
        XCTAssertEqual(equation.whole.readingResult?.latex, expected.latex)
        XCTAssertEqual(equation.whole.readingResult?.ast, expected.ast)
        XCTAssertEqual(equation.detail(at: CGPoint(x: 40, y: 92))?.readingResult?.sourceText, "√")
    }

    func testDetachedMathDotBindsToTheLetterAtTheSamePosition() throws {
        func glyph(_ text: String, x: CGFloat, width: CGFloat, baseline: CGFloat) -> PDFTextLayout.Glyph {
            .init(text: text, rect: CGRect(x: x, y: baseline - 2, width: width, height: 10),
                  baseline: CGPoint(x: x, y: baseline))
        }
        let glyphs = [
            glyph("˙", x: 13, width: 3, baseline: 23),
            glyph("E", x: 10, width: 7, baseline: 20),
            glyph("=", x: 21, width: 7, baseline: 20),
            glyph("0", x: 30, width: 5, baseline: 20),
        ]
        XCTAssertTrue(NativeEquationCircleSelection.hasPositionedNotation(glyphs))
        let result = try XCTUnwrap(NativeEquationCircleSelection.buildInlineEquation(glyphs)).whole.readingResult
        XCTAssertEqual(result?.latex?.filter { !$0.isWhitespace }, #"\dot{E}=0"#)
        let displaced = [glyph("˙", x: 42, width: 3, baseline: 23)] + glyphs.dropFirst()
        XCTAssertNil(NativeEquationCircleSelection.buildInlineEquation(displaced))
    }

    func testStandalonePositionedNotationAndAccentedSymbolCanBeSelected() throws {
        func glyph(_ text: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) -> PDFTextLayout.Glyph {
            .init(text: text, rect: CGRect(x: x, y: y - 2, width: w, height: h), baseline: CGPoint(x: x, y: y))
        }
        let dotted = [glyph("˙", x: 11, y: 23, w: 3, h: 10), glyph("E", x: 8, y: 20, w: 8, h: 10)]
        XCTAssertTrue(NativeEquationCircleSelection.hasPositionedNotation(dotted))
        let derivative = try XCTUnwrap(NativeEquationCircleSelection.buildInlineEquation(dotted))
        XCTAssertEqual(derivative.whole.readingResult?.latex, #"\dot{E}"#)
        XCTAssertEqual(derivative.detail(at: CGPoint(x: 12, y: 26))?.readingResult?.sourceText, "E\u{0307}")
        XCTAssertEqual(derivative.detail(at: CGPoint(x: 12, y: 26))?.readingResult?.latex, #"\dot{E}"#)

        let power = [glyph("x", x: 30, y: 20, w: 8, h: 10), glyph("2", x: 38, y: 24, w: 5, h: 7)]
        XCTAssertTrue(NativeEquationCircleSelection.hasPositionedNotation(power))
        XCTAssertEqual(NativeEquationCircleSelection.buildInlineEquation(power)?.whole.readingResult?.latex, "x^{2}")
        XCTAssertNil(NativeEquationCircleSelection.buildInlineEquation(
            [glyph("x", x: 30, y: 20, w: 8, h: 10), glyph("2", x: 38, y: 20, w: 5, h: 10)]
        ))
    }

    func testPositionedDigitsKeepSignedExponentAndSubscriptDistinct() throws {
        func glyph(_ text: String, _ x: CGFloat, _ y: CGFloat, _ height: CGFloat) -> PDFTextLayout.Glyph {
            let width: CGFloat = height < 15 ? 5 : 9
            return .init(text: text, rect: CGRect(x: x, y: y - 3, width: width, height: height),
                         baseline: CGPoint(x: x, y: y))
        }
        let glyphs = [
            glyph("x", 0, 20, 18), glyph("1", 9, 15, 12), glyph("=", 16, 20, 18),
            glyph("1", 27, 20, 18), glyph("0", 36, 20, 18),
            glyph("−", 45, 28, 12), glyph("9", 50, 28, 12),
        ]
        XCTAssertTrue(NativeEquationCircleSelection.hasPositionedNotation(glyphs))
        let formula = try XCTUnwrap(NativeEquationCircleSelection.buildInlineEquation(glyphs))
        let expected = try XCTUnwrap(MathReadingService.resolve(#"x_{1}=10^{-9}"#))
        XCTAssertEqual(formula.whole.readingResult?.latex, expected.latex)
        XCTAssertEqual(formula.whole.readingResult?.sourceText, "x₁=10⁻⁹")
        XCTAssertEqual(formula.detail(at: CGPoint(x: 52, y: 32))?.readingResult?.sourceText, "9")
        XCTAssertNil(NativeEquationCircleSelection.buildInlineEquation(Array(glyphs.dropLast())),
                     "A clipped exponent must not produce syntactically plausible LaTeX")
    }

    @MainActor
    func testNativePiecewiseRowsPreserveExponentAndRejectMissingCondition() throws {
        let document = try XCTUnwrap(PDFDocument(data: HumanReadingAuditFixture.piecewisePDF()))
        let page = try XCTUnwrap(document.page(at: 0))
        let glyphs = PDFTextLayout.scan(on: page).glyphs
        let indices = Set(glyphs.indices.filter { !glyphs[$0].text.allSatisfy(\.isWhitespace) })
        let geometry = glyphs.map { "\($0.text) baseline=\($0.baseline) box=\($0.rect)" }.joined(separator: "\n")
        let result = try XCTUnwrap(NativePiecewiseSelection.build(on: glyphs, enclosed: indices), geometry)
        let latex = try XCTUnwrap(result.whole.readingResult?.latex)
        XCTAssertTrue(latex.hasPrefix(#"f(x)=\begin{cases}"#))
        XCTAssertTrue(latex.contains(#"x^{2} & x<2\end{cases}"#))
        let last = try XCTUnwrap(glyphs.indices.last(where: { glyphs[$0].text == "2" && glyphs[$0].rect.midX > 300 }))
        XCTAssertNil(NativePiecewiseSelection.build(on: glyphs, enclosed: indices.subtracting([last])))
    }

    @MainActor
    func testVisibleVectorEquationOnImageBackedPageUsesNativeGlyphs() throws {
        let size = CGSize(width: 400, height: 500)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let reader = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size))
        let bytes = reader.pdfData { context in
            context.beginPage()
            image.draw(in: CGRect(origin: .zero, size: size))
            ("E=mc²" as NSString).draw(at: CGPoint(x: 130, y: 220), withAttributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 24, weight: .regular)
            ])
        }
        let pdf = try XCTUnwrap(PDFDocument(data: bytes))
        let page = try XCTUnwrap(pdf.page(at: 0))
        let scan = PDFTextLayout.scan(on: page)
        let glyphBounds = scan.glyphs.reduce(CGRect.null) { $0.union($1.rect) }
        XCTAssertTrue(scan.imageBounds.contains { $0.contains(glyphBounds) })
        XCTAssertEqual(scan.glyphs.map(\.text).joined(), "E=mc²")
        let bounds = glyphBounds.insetBy(dx: -12, dy: -10)
        let view = PDFView(frame: CGRect(origin: .zero, size: size))
        view.displayMode = .singlePage
        view.document = pdf
        view.layoutDocumentView()
        var info: SelectionInfo?
        let coordinator = ReaderCoordinator(onPageChanged: { _ in }, onSelectionInfo: { info = $0 })
        coordinator.pdfView = view
        coordinator.setFormulaCircleActive(true)
        coordinator.completeFormulaCircle(Self.ellipse(in: bounds).map { view.convert($0, from: page) })

        XCTAssertEqual(info?.mathReadingResult?.status, .parsedText)
        XCTAssertEqual(info?.mathReadingResult?.latex, "E=mc^{2}")
        XCTAssertNotNil(info?.mathSourceImage)
        coordinator.dismissSelection()
    }

    @MainActor
    func testOriginalOpenStaxCasesSurviveTheReaderCirclePath() throws {
        try verifyOriginalCircle(
            pageIndex: 18,
            bounds: CGRect(x: 252, y: 585, width: 109, height: 36),
            expected: #"f(x)=\begin{cases}3x+1&x\geq2\\x^{2}&x<2\end{cases}"#,
            attachmentName: "OpenStax-original-piecewise-crop"
        )
    }

    @MainActor
    func testOriginalOpenStaxCirclesAllRadicalsWhenTheExerciseLabelIsInside() throws {
        let expected = try XCTUnwrap(MathReadingService.resolve(
            #"f(\sqrt{2})=3(\sqrt{2})^{2}+2\sqrt{2}-1=6+2\sqrt{2}-1=5+2\sqrt{2}"#
        )?.latex)
        try verifyOriginalCircle(pageIndex: 18,
                                 bounds: CGRect(x: 103, y: 300, width: 231, height: 20),
                                 expected: expected, attachmentName: "OpenStax-original-five-radicals-with-label")
    }

    @MainActor
    func testOriginalOpenStaxFifthPowerDoesNotFlattenToAnOrdinaryDigit() throws {
        let expected = try XCTUnwrap(MathReadingService.resolve(#"f(x)=2x^{5}-4x+5"#)?.latex)
        try verifyOriginalCircle(pageIndex: 34,
                                 bounds: CGRect(x: 122, y: 704, width: 87, height: 22),
                                 expected: expected,
                                 attachmentName: "OpenStax-original-fifth-power-crop")
    }

    @MainActor
    func testOriginalParticleMechanicsRetainsTheDotAboveEnergy() throws {
        try verifyOriginalCircle(resource: "ParticleMechanics-arxiv-v1", pageCount: 15,
                                 pageIndex: 0, bounds: CGRect(x: 147.5, y: 682, width: 26, height: 15.5),
                                 expected: #"\dot{E}=0"#,
                                 attachmentName: "ParticleMechanics-original-energy-dot")
    }

    @MainActor
    private func verifyOriginalCircle(resource: String = "OpenStax-CalculusVolume1-OP", pageCount: Int = 873,
                                      pageIndex: Int, bounds: CGRect, expected: String,
                                      attachmentName: String) throws {
        guard let url = Bundle(for: Self.self).url(forResource: resource, withExtension: "pdf") else {
            throw XCTSkip("The reader-tools workflow fetches the original PDF.")
        }
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(pdf.pageCount, pageCount)
        let page = try XCTUnwrap(pdf.page(at: pageIndex))
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 645, height: 830))
        view.displayMode = .singlePage
        view.document = pdf
        view.scaleFactor = 1
        view.layoutDocumentView()
        view.go(to: page)

        let selected = [
            CGPoint(x: bounds.minX + 3, y: bounds.minY), CGPoint(x: bounds.midX, y: bounds.minY),
            CGPoint(x: bounds.maxX - 3, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.midY),
            CGPoint(x: bounds.maxX - 3, y: bounds.maxY), CGPoint(x: bounds.midX, y: bounds.maxY),
            CGPoint(x: bounds.minX + 3, y: bounds.maxY), CGPoint(x: bounds.minX, y: bounds.midY)
        ]
        let pagePoints = selected + [selected[0]]
        var info: SelectionInfo?
        var message: String?
        let coordinator = ReaderCoordinator(onPageChanged: { _ in }, onSelectionInfo: { info = $0 })
        coordinator.pdfView = view
        coordinator.onFormulaCircleOutcome = { message = $0 }
        coordinator.setFormulaCircleActive(true)
        coordinator.completeFormulaCircle(pagePoints.map { view.convert($0, from: page) })

        let scan = PDFTextLayout.scan(on: page)
        let geometry = scan.glyphs.filter { bounds.intersects($0.rect) }
            .map { "\($0.text) baseline=\($0.baseline) box=\($0.rect)" }.joined(separator: "\n")
        let latex = try XCTUnwrap(info?.mathReadingResult?.latex, "\(message ?? "")\n\(geometry)")
        XCTAssertEqual(info?.mathReadingResult?.status, .parsedText)
        XCTAssertEqual(latex.filter { !$0.isWhitespace }, expected.filter { !$0.isWhitespace })
        let image = try XCTUnwrap(info?.mathSourceImage)
        let attachment = XCTAttachment(image: image)
        attachment.name = attachmentName
        attachment.lifetime = .keepAlways
        add(attachment)
        coordinator.dismissSelection()
    }

    @MainActor
    func testReaderCircleRequiresCompleteFractionAndWorksWithContextDisabled() throws {
        let pdf = try XCTUnwrap(PDFDocument(data: HumanReadingAuditFixture.nativePDF()))
        let page = try XCTUnwrap(pdf.page(at: 0))
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 620, height: 840))
        view.displayMode = .singlePage
        view.document = pdf
        view.scaleFactor = 0.92
        view.layoutDocumentView()
        view.go(to: page)
        let scan = PDFTextLayout.scan(on: page)
        let fraction = try XCTUnwrap(NativeFractionLayout.detect(in: scan).first)
        var info: SelectionInfo?
        var message: String?
        let coordinator = ReaderCoordinator(onPageChanged: { _ in }, onSelectionInfo: { info = $0 })
        coordinator.pdfView = view
        coordinator.onFormulaCircleOutcome = { message = $0 }
        coordinator.setFormulaCircleActive(true)
        coordinator.completeFormulaCircle(Self.ellipse(in: view.convert(fraction.numerator.region, from: page)
            .insetBy(dx: -8, dy: -5)))
        XCTAssertNil(info)
        XCTAssertTrue(coordinator.formulaCircleActive)
        XCTAssertNotNil(message)

        coordinator.completeFormulaCircle(Self.ellipse(in: view.convert(fraction.region, from: page)
            .insetBy(dx: -15, dy: -15)))
        XCTAssertEqual(info?.mathReadingResult?.latex, "\\frac{73}{91}")
        XCTAssertNotNil(info?.mathSourceImage)
        XCTAssertFalse(coordinator.formulaCircleActive)
        XCTAssertNil(message)
        coordinator.dismissSelection()
    }

    private static func ellipse(in rect: CGRect, revolution: Double = 1) -> [CGPoint] {
        (0...36).map { i in
            let angle = 2 * Double.pi * Double(i) / 36 * revolution
            return CGPoint(x: rect.midX + rect.width / 2 * cos(angle),
                           y: rect.midY + rect.height / 2 * sin(angle))
        }
    }
}


private final class FormulaDetailTap: UITapGestureRecognizer {
    private let point: CGPoint

    init(point: CGPoint) {
        self.point = point
        super.init(target: nil, action: nil)
    }

    override func location(in view: UIView?) -> CGPoint { point }
}
