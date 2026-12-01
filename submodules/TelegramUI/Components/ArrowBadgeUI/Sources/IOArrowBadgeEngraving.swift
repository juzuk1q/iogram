import CoreFoundation
import CoreGraphics
import CoreText
import Foundation
import UIKit

final class IOArrowBadgeEngraving: Sendable {
    static let side = 1024
    static let center = CGPoint(x: 0.18, y: 0.28)
    private static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)

    let diffuse: CGImage
    let normal: CGImage

    private init(diffuse: CGImage, normal: CGImage) {
        self.diffuse = diffuse
        self.normal = normal
    }

    static func make(text: String, font: UIFont) -> IOArrowBadgeEngraving? {
        let side = Self.side
        guard let mask = Self.makeMask(text: text, font: font, side: side),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let linearSpace = CGColorSpace(name: CGColorSpace.linearSRGB) else {
            return nil
        }
        let softened = Self.blur(mask, side: side)
        var diffusePixels = [UInt8](repeating: 255, count: side * side * 4)
        let drewRamp = diffusePixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: colorSpace,
                                          bitmapInfo: Self.bitmapInfo.rawValue) else {
                return false
            }
            IOArrowBadgeStudioTextures.drawColorRamp(in: context, colorSpace: colorSpace, height: CGFloat(side))
            return true
        }
        guard drewRamp else { return nil }
        // RGBA bytes representing a neutral tangent-space normal (128, 128, 255).
        var normalPixels = [UInt32](repeating: UInt32(0xffff8080).littleEndian, count: side * side)
        for row in 2 ..< side - 2 {
            for column in 2 ..< side - 2 {
                let i = row * side + column
                let top = i - side
                let bottom = i + side
                let left = Int(softened[top - 1]) + 2 * Int(softened[i - 1]) + Int(softened[bottom - 1])
                let right = Int(softened[top + 1]) + 2 * Int(softened[i + 1]) + Int(softened[bottom + 1])
                let above = Int(softened[top - 1]) + 2 * Int(softened[top]) + Int(softened[top + 1])
                let below = Int(softened[bottom - 1]) + 2 * Int(softened[bottom]) + Int(softened[bottom + 1])
                if left != right || above != below {
                    // Glyph coverage is negative height. Convert downward raster rows to upward tangent Y.
                    let x = Float(right - left) * (2.1 / 1020.0)
                    let y = Float(above - below) * (2.1 / 1020.0)
                    let inverseLength = 1.0 / (x * x + y * y + 1.0).squareRoot()
                    let red = Self.normalByte(x * inverseLength)
                    let green = Self.normalByte(y * inverseLength)
                    let blue = Self.normalByte(inverseLength)
                    normalPixels[i] = (red | (green << 8) | (blue << 16) | 0xff000000).littleEndian
                }

                let coverage = Float(mask[i]) / 255.0
                let lowerEdge = Float(max(0, Int(softened[i]) - Int(softened[i + 2 * side]))) / 255.0
                if coverage > 0.0 || lowerEdge > 0.0 {
                    let highlight = 0.28 * lowerEdge
                    for channel in 0 ..< 3 {
                        let offset = i * 4 + channel
                        let shaded = Float(diffusePixels[offset]) * (1.0 - 0.32 * coverage)
                        diffusePixels[offset] = UInt8(clamping: Int((shaded + (255.0 - shaded) * highlight).rounded()))
                    }
                }
            }
        }
        let normalData = normalPixels.withUnsafeBytes { Data($0) }
        guard let diffuse = Self.image(data: Data(diffusePixels), side: side, colorSpace: colorSpace),
              let normal = Self.image(data: normalData, side: side, colorSpace: linearSpace) else {
            return nil
        }
        return IOArrowBadgeEngraving(diffuse: diffuse, normal: normal)
    }

    private static func makeMask(text: String, font: UIFont, side: Int) -> [UInt8]? {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(rawValue: kCTForegroundColorFromContextAttributeName as String): true
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard bounds.width > 0.0, bounds.height > 0.0 else { return nil }
        let dimension = CGFloat(side)
        let scale = min(1.0, min(dimension * 0.205 / bounds.width, dimension * 0.065 / bounds.height))
        var mask = [UInt8](repeating: 0, count: side * side)
        let drewMask = mask.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            context.translateBy(x: dimension * (0.5 - Self.center.x * 0.5), y: dimension * (0.5 + Self.center.y * 0.5))
            context.rotate(by: -CGFloat.pi * 17.0 / 180.0)
            context.scaleBy(x: scale, y: scale)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
            context.setFillColor(gray: 1.0, alpha: 1.0)
            CTLineDraw(line, context)
            return true
        }
        return drewMask ? mask : nil
    }

    private static func blur(_ mask: [UInt8], side: Int) -> [UInt8] {
        // Separable five-tap binomial approximation to a one-pixel Gaussian.
        var horizontal = [UInt8](repeating: 0, count: mask.count)
        var vertical = horizontal
        for row in 0 ..< side {
            for column in 2 ..< side - 2 {
                let i = row * side + column
                horizontal[i] = Self.blurSample(mask, at: i, step: 1)
            }
        }
        for i in 2 * side ..< mask.count - 2 * side {
            vertical[i] = Self.blurSample(horizontal, at: i, step: side)
        }
        return vertical
    }

    private static func blurSample(_ pixels: [UInt8], at i: Int, step: Int) -> UInt8 {
        let neighbors = Int(pixels[i - step]) + Int(pixels[i + step])
        let outside = Int(pixels[i - 2 * step]) + Int(pixels[i + 2 * step])
        return UInt8((6 * Int(pixels[i]) + 4 * neighbors + outside + 8) / 16)
    }

    private static func normalByte(_ value: Float) -> UInt32 {
        return UInt32(UInt8(clamping: Int(((value * 0.5 + 0.5) * 255.0).rounded())))
    }

    private static func image(data: Data, side: Int, colorSpace: CGColorSpace) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                       space: colorSpace, bitmapInfo: Self.bitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
