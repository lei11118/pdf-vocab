import CoreGraphics
import Foundation

struct ScannedFractionDeskew {
    let image: CGImage
    let inverseGeometry: CGAffineTransform

    /// Only try a correction when a near-horizontal rule spans most of the
    /// ink width. This keeps ordinary baseline equations on the fast path.
    static func correct(_ source: CGImage) -> Self? {
        let scale = min(1, 320 / CGFloat(max(source.width, source.height)))
        let width = Int(CGFloat(source.width) * scale), height = Int(CGFloat(source.height) * scale)
        guard width >= 24, height >= 28, width <= height * 5,
              let sample = grayCanvas(width: width, height: height),
              let pixels = sample.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        sample.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let stride = sample.bytesPerRow
        let angle: CGFloat? = withExtendedLifetime(sample) {
            var left = width, top = height, right = -1, bottom = -1
            for y in 0..<height {
                for x in 0..<width where pixels[y * stride + x] < 150 {
                    left = min(left, x); right = max(right, x)
                    top = min(top, y); bottom = max(bottom, y)
                }
            }
            let inkWidth = right - left + 1, inkHeight = bottom - top + 1
            guard inkWidth >= 24, inkHeight >= 28, CGFloat(inkWidth) <= CGFloat(inkHeight) * 2.8 else { return nil }
            let minimum = Int(CGFloat(inkWidth) * 0.83)
            let center = CGFloat(left + right) * 0.5
            func score(_ halfDegrees: Int) -> Int {
                let slope = tan(CGFloat(halfDegrees) * .pi / 360)
                let offsets = (left...right).map { Int(((CGFloat($0) - center) * slope).rounded()) }
                var best = 0
                for row in (top + inkHeight / 4)...(bottom - inkHeight / 4) {
                    var consecutive = 0
                    for (index, offset) in offsets.enumerated() {
                        let y = row + offset
                        consecutive = (top...bottom).contains(y) && pixels[y * stride + left + index] < 150 ? consecutive + 1 : 0
                        best = max(best, consecutive)
                    }
                }
                return best
            }
            guard score(0) < minimum else { return nil }
            let scores = (-8...8).filter { $0 != 0 }.map { (angle: $0, count: score($0)) }
            guard let best = scores.map(\.count).max(), best >= minimum else { return nil }
            let angles = scores.filter { $0.count >= best - max(1, inkWidth / 40) }.map(\.angle)
            guard let first = angles.first, let last = angles.last, first * last > 0, last - first <= 4 else { return nil }
            return CGFloat(first + last) * .pi / 720
        }
        guard let angle, !Task.isCancelled else { return nil }
        let w = CGFloat(source.width), h = CGFloat(source.height)
        let cosine = cos(angle), sine = sin(angle)
        let paddedWidth = ceil(w * abs(cosine) + h * abs(sine))
        let paddedHeight = ceil(h * abs(cosine) + w * abs(sine))
        // Preserve the color source used to detect printed cancellation marks.
        guard let output = CGContext(data: nil, width: Int(paddedWidth), height: Int(paddedHeight),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        output.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        output.fill(CGRect(x: 0, y: 0, width: paddedWidth, height: paddedHeight))
        output.translateBy(x: paddedWidth / 2, y: paddedHeight / 2)
        output.rotate(by: angle)
        output.draw(source, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        guard let image = output.makeImage() else { return nil }
        // Both spaces use y-up normalized coordinates. Undo the bitmap
        // rotation and padding before exposing any OCR hit target to PDFKit.
        let a = cosine * paddedWidth / w, b = -sine * paddedWidth / h
        let c = sine * paddedHeight / w, d = cosine * paddedHeight / h
        let inverse = CGAffineTransform(a: a, b: b, c: c, d: d,
                                        tx: 0.5 - (a + c) * 0.5, ty: 0.5 - (b + d) * 0.5)
        return Self(image: image, inverseGeometry: inverse)
    }

    private static func grayCanvas(width: Int, height: Int) -> CGContext? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }
}
