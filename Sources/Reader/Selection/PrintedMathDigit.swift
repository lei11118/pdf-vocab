import CoreGraphics
import CoreText
import Foundation

/// A fallback for a digit isolated by the scanned equation layout. It uses the
/// installed fonts and accepts only a close match separated from all other digits.
enum PrintedMathDigit {
    private static let width = 26
    private static let height = 34
    private static let characters = Array("0123456789")

    private struct Template: Sendable {
        let digit: Int
        let ink: [UInt8]
    }

    private static let templates: [Template] = {
        let fontNames = ["TimesNewRomanPSMT", "Georgia", "ArialMT", "HelveticaNeue", "CourierNewPSMT", "Menlo-Regular"]
        let offsets = [(0, 0), (-1, 0), (1, 0), (0, -1), (0, 1)]
        return fontNames.flatMap { name in
            let font = CTFontCreateWithName(name as CFString, 100, nil)
            return characters.indices.flatMap { index -> [Template] in
                var scalar = UniChar(48 + index)
                var glyph = CGGlyph()
                guard CTFontGetGlyphsForCharacters(font, &scalar, &glyph, 1),
                      let path = CTFontCreatePathForGlyph(font, glyph, nil) else { return [] }
                let box = path.boundingBoxOfPath.integral
                guard !box.isEmpty, let context = canvas(width: Int(box.width), height: Int(box.height)) else { return [] }
                context.translateBy(x: -box.minX, y: -box.minY)
                context.setFillColor(gray: 0, alpha: 1)
                context.addPath(path)
                context.fillPath()
                guard let image = context.makeImage() else { return [] }
                return offsets.compactMap { x, y in
                    feature(image, dx: x, dy: y).map { Template(digit: index, ink: $0) }
                }
            }
        }
    }()

    static func recognize(_ isolated: CGImage) -> Character? {
        guard let cropped = tightInk(in: isolated), cropped.width >= 7, cropped.height >= 10,
              let observed = feature(cropped) else { return nil }
        var scores = [Double](repeating: 1, count: characters.count)
        for template in templates {
            var difference = 0, union = 0
            for index in observed.indices {
                let actual = Int(observed[index]), model = Int(template.ink[index])
                difference += abs(actual - model)
                union += max(actual, model)
            }
            if union > 0 { scores[template.digit] = min(scores[template.digit], Double(difference) / Double(union)) }
        }
        let ranked = scores.indices.sorted { scores[$0] < scores[$1] }
        let best = ranked[0], runnerUp = ranked[1]
        guard scores[best] <= 0.28, scores[runnerUp] - scores[best] >= 0.12 else { return nil }
        return characters[best]
    }

    private static func tightInk(in image: CGImage) -> CGImage? {
        let scale = min(1, 96 / Double(max(image.width, image.height)))
        let width = Int(Double(image.width) * scale), height = Int(Double(image.height) * scale)
        guard let context = canvas(width: width, height: height),
              let bitmap = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let stride = context.bytesPerRow
        return withExtendedLifetime(context) {
            var left = width, right = -1, top = height, bottom = -1
            for y in 0..<height {
                for x in 0..<width where bitmap[y * stride + x] < 150 {
                    left = min(left, x); right = max(right, x)
                    top = min(top, y); bottom = max(bottom, y)
                }
            }
            guard left <= right, top <= bottom else { return nil }
            return context.makeImage()?.cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1))
        }
    }

    private static func feature(_ image: CGImage, dx: Int = 0, dy: Int = 0) -> [UInt8]? {
        guard let context = canvas(width: width, height: height),
              let bitmap = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let scale = min(Double(width - 4) / Double(image.width), Double(height - 4) / Double(image.height))
        let fittedWidth = max(1, Int((Double(image.width) * scale).rounded()))
        let fittedHeight = max(1, Int((Double(image.height) * scale).rounded()))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (width - fittedWidth) / 2 + dx, y: (height - fittedHeight) / 2 + dy,
                                       width: fittedWidth, height: fittedHeight))
        let stride = context.bytesPerRow
        return withExtendedLifetime(context) {
            (0..<(width * height)).map { 255 - bitmap[($0 / width) * stride + $0 % width] }
        }
    }

    private static func canvas(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }
}
