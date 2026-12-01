import CoreFoundation
import CoreGraphics

struct IOArrowBadgeStudioParameters {
    var depth: Float = 0.65
    var bevel: Float = 0.21
    var roughness: Float = 0.36
    var gloss: Float = 0.85
    var keyLight: Float = 550.0
    var normalStrength: Float = 0.85
    let metalness: Float = 0.10
}

struct IOArrowBadgeStudioTextures: Sendable {
    let gradient: CGImage?
    let environment: CGImage?
    let shadow: CGImage?
    let sparkles: CGImage?

    static let shared = Self.make()

    private static func make() -> Self {
        return Self(
            gradient: Self.image(width: 8, height: 256) { context, colorSpace, size in
                Self.drawColorRamp(in: context, colorSpace: colorSpace, height: size.height)
            },
            environment: Self.image(width: 512, height: 256) { context, colorSpace, size in
                let colors = [
                    CGColor(red: 0.15, green: 0.16, blue: 0.23, alpha: 1.0),
                    CGColor(red: 0.40, green: 0.44, blue: 0.54, alpha: 1.0)
                ]
                if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0.0, 1.0]) {
                    context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0.0, y: size.height), options: [])
                }
                Self.drawSpot(in: context, colorSpace: colorSpace, center: CGPoint(x: 126.0, y: 170.0), radius: 96.0,
                              color: CGColor(red: 1.0, green: 0.98, blue: 0.95, alpha: 0.96))
                Self.drawSpot(in: context, colorSpace: colorSpace, center: CGPoint(x: 370.0, y: 150.0), radius: 82.0,
                              color: CGColor(red: 0.70, green: 0.82, blue: 1.0, alpha: 0.64))
            },
            shadow: Self.image(width: 64, height: 64) { context, colorSpace, _ in
                Self.drawSpot(in: context, colorSpace: colorSpace, center: CGPoint(x: 32.0, y: 32.0), radius: 32.0,
                              color: CGColor(gray: 0.0, alpha: 0.28))
            },
            sparkles: Self.image(width: 512, height: 320) { context, _, size in
                let stars: [(x: CGFloat, y: CGFloat, radius: CGFloat, alpha: CGFloat)] = [
                    (0.08, 0.73, 7.0, 0.36), (0.13, 0.38, 6.0, 0.30), (0.17, 0.57, 4.0, 0.26),
                    (0.21, 0.86, 5.0, 0.52), (0.24, 0.24, 4.0, 0.32), (0.27, 0.48, 7.0, 0.42),
                    (0.34, 0.73, 5.0, 0.30), (0.35, 0.17, 5.0, 0.35), (0.42, 0.87, 4.0, 0.29),
                    (0.51, 0.24, 6.0, 0.40), (0.56, 0.82, 6.0, 0.46), (0.64, 0.17, 4.0, 0.32),
                    (0.70, 0.88, 8.0, 0.40), (0.73, 0.42, 6.0, 0.43), (0.77, 0.26, 4.0, 0.32),
                    (0.81, 0.63, 5.0, 0.41), (0.86, 0.80, 5.0, 0.34), (0.90, 0.42, 7.0, 0.34)
                ]
                for star in stars {
                    Self.drawSparkle(in: context, center: CGPoint(x: star.x * size.width, y: star.y * size.height),
                                     radius: star.radius, alpha: star.alpha)
                }
            }
        )
    }

    static func drawColorRamp(in context: CGContext, colorSpace: CGColorSpace, height: CGFloat) {
        let colors = [
            CGColor(red: 0.25, green: 0.75, blue: 0.96, alpha: 1.0),
            CGColor(red: 0.38, green: 0.63, blue: 0.98, alpha: 1.0),
            CGColor(red: 0.68, green: 0.65, blue: 0.96, alpha: 1.0)
        ]
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0.0, 0.48, 1.0]) {
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0.0, y: height), options: [])
        }
    }

    private static func image(width: Int, height: Int, draw: (CGContext, CGColorSpace, CGSize) -> Void) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        draw(context, colorSpace, CGSize(width: CGFloat(width), height: CGFloat(height)))
        return context.makeImage()
    }

    private static func drawSpot(in context: CGContext, colorSpace: CGColorSpace, center: CGPoint, radius: CGFloat, color: CGColor) {
        guard let edge = color.copy(alpha: 0.0),
              let middle = color.copy(alpha: color.alpha * 0.45),
              let gradient = CGGradient(colorsSpace: colorSpace, colors: [color, middle, edge] as CFArray, locations: [0.0, 0.48, 1.0]) else {
            return
        }
        context.drawRadialGradient(gradient, startCenter: center, startRadius: 0.0, endCenter: center, endRadius: radius, options: [])
    }

    private static func drawSparkle(in context: CGContext, center: CGPoint, radius: CGFloat, alpha: CGFloat) {
        let inner = radius * 0.18
        let points = [
            CGPoint(x: 0.0, y: radius), CGPoint(x: inner, y: inner),
            CGPoint(x: radius, y: 0.0), CGPoint(x: inner, y: -inner),
            CGPoint(x: 0.0, y: -radius), CGPoint(x: -inner, y: -inner),
            CGPoint(x: -radius, y: 0.0), CGPoint(x: -inner, y: inner)
        ]
        context.beginPath()
        context.addLines(between: points.map { CGPoint(x: center.x + $0.x, y: center.y + $0.y) })
        context.closePath()
        context.setFillColor(CGColor(red: 0.24, green: 0.58, blue: 1.0, alpha: alpha))
        context.fillPath()
    }
}
