import CoreGraphics
import Foundation

/// Removes only connected radical strokes from a raster line so text OCR sees
/// the baseline and its scripts without the overbars. The original positions
/// remain available for binding operands and selecting individual symbols.
struct ScannedRadicalLine {
    struct Mark {
        let hook: CGRect
        let operandBand: CGRect
    }

    let image: CGImage
    let marks: [Mark]

    static func separate(in source: CGImage) -> Self? {
        let scale = min(1, 1600 / CGFloat(source.width), 192 / CGFloat(source.height))
        let width = Int(CGFloat(source.width) * scale), height = Int(CGFloat(source.height) * scale)
        guard width >= 20, height >= 15,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(frame)
        context.draw(source, in: frame)
        let stride = context.bytesPerRow
        return withExtendedLifetime(context) {
            let area = width * height
            var ink = (0..<area).map { bytes[($0 / width) * stride + $0 % width] < 185 }
            var marks: [Mark] = []
            for seed in 0..<area where ink[seed] {
                if Task.isCancelled { return nil }
                var points = [seed]
                ink[seed] = false
                var left = width, right = 0, bottom = 0
                let top = seed / width
                var cursor = 0
                while cursor < points.count {
                    let pixel = points[cursor]
                    cursor += 1
                    let x = pixel % width, y = pixel / width
                    left = min(left, x)
                    right = max(right, x)
                    bottom = max(bottom, y)
                    for row in max(0, y - 1)...min(height - 1, y + 1) {
                        for column in max(0, x - 1)...min(width - 1, x + 1) {
                            let next = row * width + column
                            if ink[next] {
                                ink[next] = false
                                points.append(next)
                            }
                        }
                    }
                }
                let componentWidth = right - left + 1, componentHeight = bottom - top + 1
                guard componentHeight >= 14, componentWidth >= 12,
                      componentWidth >= componentHeight / 2,
                      Double(points.count) < Double(componentWidth * componentHeight) * 0.42 else { continue }
                guard let shoulder = radicalShoulder(points: points, imageWidth: width, left: left,
                                                     right: right, top: top, bottom: bottom) else { continue }
                let hookBottom = min(height, bottom + 1)
                let bandTop = min(hookBottom, top + 1)
                func normalized(_ rect: CGRect) -> CGRect {
                    CGRect(x: rect.minX / CGFloat(width), y: 1 - rect.maxY / CGFloat(height),
                           width: rect.width / CGFloat(width), height: rect.height / CGFloat(height))
                }
                marks.append(Mark(
                    hook: normalized(CGRect(x: left, y: top, width: shoulder - left, height: hookBottom - top)),
                    operandBand: normalized(CGRect(x: shoulder, y: bandTop, width: right + 1 - shoulder,
                                                   height: hookBottom - bandTop))
                ))
                guard marks.count <= 12 else { return nil }
                for pixel in points {
                    let x = pixel % width, y = pixel / width
                    bytes[y * stride + x] = 255
                    // Remove the light fringe of this component. Leave dark
                    // pixels belonging to nearby operands untouched.
                    for row in max(0, y - 1)...min(height - 1, y + 1) {
                        for column in max(0, x - 1)...min(width - 1, x + 1) {
                            let offset = row * stride + column
                            if bytes[offset] >= 185 { bytes[offset] = 255 }
                        }
                    }
                }
            }
            guard !marks.isEmpty, let image = context.makeImage() else { return nil }
            return Self(image: image, marks: marks.sorted { $0.hook.minX < $1.hook.minX })
        }
    }

    private static func radicalShoulder(points: [Int], imageWidth width: Int, left: Int,
                                         right: Int, top: Int, bottom: Int) -> Int? {
        let height = bottom - top + 1
        let pixels = Set(points)
        var longest = 0
        var shoulder = 0
        for y in top..<(top + max(2, height / 7)) {
            var x = right
            // The furthest-right pixel may be antialiasing at the shoulder's edge.
            while x >= max(left, right - 2), !pixels.contains(y * width + x) { x -= 1 }
            let end = x
            while x >= left, pixels.contains(y * width + x) { x -= 1 }
            if end - x > longest {
                longest = end - x
                shoulder = x + 1
            }
        }
        guard longest >= max(5, height / 4),
              (3...max(3, height)).contains(shoulder - left) else { return nil }
        let deep = points.filter { $0 / width >= bottom - max(1, height / 8) }
        guard deep.allSatisfy({ $0 % width < shoulder + 2 }),
              let toe = deep.map({ $0 % width }).min(), toe >= left + 2 else { return nil }
        let lead = points.contains { $0 % width < toe - 1 && $0 / width <= bottom - height / 3 }
        return lead ? shoulder : nil
    }
}
