import CoreFoundation
import CoreGraphics
import Dispatch
import Foundation
import QuartzCore
import SwiftSignalKit
import TelegramCore
import UIKit

public enum IOArrowBadgeGlyph {
    public enum Appearance: Hashable, Sendable {
        case arrow
        case officialRosette
        case monochromeRosette
    }

    private enum Part: Hashable {
        case arrow
        case sparkles
        case combined
    }

    private struct Key: Hashable {
        let side: CGFloat
        let scale: CGFloat
        let colorRGB: UInt32
        let dark: Bool
        let appearance: Appearance
        let part: Part
    }

    // Access to cached bitmaps is synchronized by Atomic.
    private final class Cache: @unchecked Sendable {
        let images = Atomic(value: [Key: UIImage]())
    }
    private static let cache = Cache()

    public static func preview(side: CGFloat, scale: CGFloat, colorRGB: UInt32, dark: Bool, appearance: Appearance = .arrow) -> UIImage {
        return self.image(side: side, scale: scale, colorRGB: colorRGB, dark: dark, appearance: appearance, part: .combined)
    }

    private static func image(side: CGFloat, scale: CGFloat, colorRGB: UInt32, dark: Bool, appearance: Appearance, part: Part) -> UIImage {
        let key = Key(side: side, scale: scale, colorRGB: colorRGB, dark: dark, appearance: appearance, part: part)
        if let image = self.cache.images.with({ $0[key] }) { return image }

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let red = CGFloat((colorRGB >> 16) & 0xFF) / 255.0
        let green = CGFloat((colorRGB >> 8) & 0xFF) / 255.0
        let blue = CGFloat(colorRGB & 0xFF) / 255.0
        let isLightRosette = appearance == .officialRosette && !dark
        let shade: CGFloat = dark ? 1.0 : (isLightRosette ? 0.65 : 0.82)
        let base = UIColor(red: red * shade, green: green * shade, blue: blue * shade, alpha: 1.0)
        let highlight = isLightRosette
            ? UIColor(red: red * 0.72, green: green * 0.73, blue: blue * 0.78, alpha: 1.0)
            : UIColor(red: red * 0.76 + 0.24, green: green * 0.76 + 0.24, blue: blue * 0.76 + 0.24, alpha: 1.0)
        let image = renderer.image { output in
            let context = output.cgContext
            if part != .sparkles {
                let arrowRect: CGRect
                if appearance == .arrow {
                    arrowRect = CGRect(x: side * 0.12, y: side * 0.10, width: side * 0.76, height: side * 0.78)
                } else {
                    let fill: UIColor
                    if appearance == .monochromeRosette {
                        fill = UIColor(white: 0.38, alpha: 1.0)
                    } else if dark {
                        fill = UIColor(red: red * 0.26, green: green * 0.29, blue: blue * 0.34, alpha: 1.0)
                    } else {
                        fill = UIColor(red: 0.68 + red * 0.32, green: 0.68 + green * 0.32, blue: 0.68 + blue * 0.32, alpha: 1.0)
                    }
                    context.addPath(Self.rosettePath(side: side))
                    context.setFillColor(fill.cgColor)
                    context.fillPath()
                    arrowRect = CGRect(x: side * 0.27, y: side * 0.26, width: side * 0.45, height: side * 0.48)
                }
                let arrow = ArrowBadgeShape.path(in: arrowRect)
                if appearance == .monochromeRosette {
                    context.addPath(arrow.cgPath)
                    context.setFillColor(UIColor.white.cgColor)
                    context.fillPath()
                } else {
                    context.saveGState()
                    context.addPath(arrow.cgPath)
                    context.clip()
                    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [highlight.cgColor, base.cgColor] as CFArray, locations: [0.0, 1.0]) {
                        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: side * 0.7, y: side), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    }
                    context.restoreGState()
                }
            }
            if part != .arrow && appearance != .monochromeRosette {
                let stars: [(x: CGFloat, y: CGFloat, radius: CGFloat, alpha: CGFloat)] = appearance == .arrow ? [
                    (0.13, 0.14, 0.092, 0.9), (0.31, 0.072, 0.050, 0.59),
                    (0.07, 0.61, 0.057, 0.73), (0.34, 0.84, 0.061, 0.69),
                    (0.88, 0.69, 0.075, 0.82)
                ] : [
                    (0.19, 0.13, 0.068, 0.70), (0.29, 0.20, 0.088, 0.94), (0.085, 0.42, 0.056, 0.62),
                    (0.90, 0.69, 0.070, 0.85), (0.77, 0.89, 0.058, 0.76)
                ]
                for star in stars {
                    let center = CGPoint(x: star.x * side, y: star.y * side)
                    let radius = star.radius * side
                    let path = CGMutablePath()
                    for point in 0 ..< 8 {
                        let angle = CGFloat(point) * .pi / 4.0 - .pi / 2.0
                        let distance = point.isMultiple(of: 2) ? radius : radius * 0.30
                        let position = CGPoint(x: center.x + cos(angle) * distance, y: center.y + sin(angle) * distance)
                        if point == 0 { path.move(to: position) } else { path.addLine(to: position) }
                    }
                    path.closeSubpath()
                    context.addPath(path)
                    context.setFillColor(base.withAlphaComponent(star.alpha).cgColor)
                    context.fillPath()
                }
            }
        }
        let _ = self.cache.images.modify { images in
            var images = images
            if images.count >= 72 { images.removeAll(keepingCapacity: true) }
            images[key] = image
            return images
        }
        return image
    }

    private static func rosettePath(side: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for sample in 0 ..< 96 {
            let angle = CGFloat(sample) * (2.0 * .pi / 96.0) - .pi / 2.0
            let radius = side * (0.405 + 0.039 * cos(8.0 * angle))
            let point = CGPoint(x: side * 0.5 + cos(angle) * radius, y: side * 0.5 + sin(angle) * radius)
            if sample == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }

    final class View: UIView {
        private let arrow = UIImageView()
        private let sparkles = UIImageView()
        private var configuration: (side: CGFloat, colorRGB: UInt32, dark: Bool, appearance: Appearance)?
        private var canAnimate = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            self.isUserInteractionEnabled = false
            self.addSubview(self.arrow)
            self.addSubview(self.sparkles)
            NotificationCenter.default.addObserver(self, selector: #selector(self.motionSettingsChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(self.motionSettingsChanged), name: .NSProcessInfoPowerStateDidChange, object: nil)
        }

        required init?(coder: NSCoder) { preconditionFailure() }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func update(side: CGFloat, colorRGB: UInt32, dark: Bool, appearance: Appearance, canAnimate: Bool) {
            self.configuration = (side, colorRGB, dark, appearance)
            self.canAnimate = canAnimate && appearance != .monochromeRosette
            self.updateImages()
            self.updateTwinkle()
        }

        private func updateImages() {
            guard let configuration = self.configuration else { return }
            let scale = self.traitCollection.displayScale > 0.0 ? self.traitCollection.displayScale : 2.0
            let size = CGSize(width: configuration.side, height: configuration.side)
            self.arrow.frame = CGRect(origin: .zero, size: size)
            self.sparkles.frame = self.arrow.frame
            self.arrow.image = IOArrowBadgeGlyph.image(side: configuration.side, scale: scale, colorRGB: configuration.colorRGB, dark: configuration.dark, appearance: configuration.appearance, part: .arrow)
            self.sparkles.image = IOArrowBadgeGlyph.image(side: configuration.side, scale: scale, colorRGB: configuration.colorRGB, dark: configuration.dark, appearance: configuration.appearance, part: .sparkles)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            self.updateImages()
            self.updateTwinkle()
        }

        @objc private nonisolated func motionSettingsChanged() {
            DispatchQueue.main.async { [weak self] in self?.updateTwinkle() }
        }

        private func updateTwinkle() {
            let layer = self.sparkles.layer
            if self.window != nil && self.canAnimate && !UIAccessibility.isReduceMotionEnabled && !ProcessInfo.processInfo.isLowPowerModeEnabled {
                guard layer.animation(forKey: "ioArrowTwinkle") == nil else { return }
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1.0
                fade.toValue = 0.72
                fade.duration = 1.8
                fade.autoreverses = true
                fade.repeatCount = .infinity
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(fade, forKey: "ioArrowTwinkle")
            } else {
                layer.removeAnimation(forKey: "ioArrowTwinkle")
            }
        }
    }
}

public extension EmojiStatusComponent.Content {
    static func ioExteraBadge(_ badge: IOExteraBadgeResolved, animationSize: CGSize, placeholderColor: UIColor, accent: UIColor, dark: Bool) -> Self {
        switch badge.asset {
        case .arrow?:
            let documentId = badge.documentId > 0 ? badge.documentId : IOExteraBadges.supporterBadgeDocumentId
            return .animation(content: .customEmoji(fileId: documentId), size: animationSize, placeholderColor: placeholderColor, themeColor: accent, loopMode: .forever)
        case .rosette?:
            return .arrowBadge(colorRGB: badge.colorRGB, dark: dark, appearance: .officialRosette)
        case let .telegramDocument(documentId)?:
            return .animation(content: .customEmoji(fileId: documentId), size: animationSize, placeholderColor: placeholderColor, themeColor: accent, loopMode: .forever)
        case nil:
            return .none
        }
    }
}
