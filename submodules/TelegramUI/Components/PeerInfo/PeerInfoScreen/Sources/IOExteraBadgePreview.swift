import CoreMotion
import SceneKit
import TelegramCore
import UIKit

final class IOExteraBadgePreview: SCNView {
    private static let numbers: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 32
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    private let badge = SCNNode()
    private let tiltNode = SCNNode()
    private let motion = CMMotionManager()
    private let frontArtwork = SCNMaterial()
    private var baseline: (pitch: Double, roll: Double)?
    private var tilt = SIMD2<Float>.zero
    private var yaw: Float = 0
    private var dragOrigin: Float = 0
    private var isVisible = false
    private lazy var drag = UIPanGestureRecognizer(target: self, action: #selector(self.dragged(_:)))
    private let frontLabel: String
    private let backLabel: String

    init(kind: IOExteraBadgeKind, color: UIColor, number: Int32?, frontLabel: String, backLabel: String) {
        self.frontLabel = frontLabel
        self.backLabel = backLabel
        super.init(frame: .zero, options: nil)

        self.backgroundColor = .clear
        self.antialiasingMode = .multisampling4X
        self.preferredFramesPerSecond = 60
        self.isAccessibilityElement = true
        self.accessibilityTraits = .button
        self.accessibilityLabel = frontLabel

        let scene = SCNScene()
        self.scene = scene
        scene.rootNode.addChildNode(self.tiltNode)
        self.tiltNode.addChildNode(self.badge)

        let outline: UIBezierPath
        switch kind {
        case .arrow:
            outline = UIBezierPath()
            outline.move(to: CGPoint(x: -1.06, y: 0.28))
            outline.addLine(to: CGPoint(x: 0.89, y: 0.96))
            outline.addQuadCurve(to: CGPoint(x: 1.12, y: 0.73), controlPoint: CGPoint(x: 1.22, y: 1.07))
            outline.addLine(to: CGPoint(x: 0.45, y: -1.01))
            outline.addQuadCurve(to: CGPoint(x: 0.12, y: -1.05), controlPoint: CGPoint(x: 0.34, y: -1.27))
            outline.addLine(to: CGPoint(x: -0.28, y: -0.34))
            outline.addLine(to: CGPoint(x: -1.08, y: -0.04))
            outline.addQuadCurve(to: CGPoint(x: -1.06, y: 0.28), controlPoint: CGPoint(x: -1.36, y: 0.10))
            outline.close()
        case .standard:
            outline = UIBezierPath(ovalIn: CGRect(x: -1.08, y: -1.08, width: 2.16, height: 2.16))
        }

        func material(_ color: UIColor) -> SCNMaterial {
            let material = SCNMaterial()
            material.diffuse.contents = color
            material.lightingModel = .blinn
            material.specular.contents = UIColor(white: 0.55, alpha: 1.0)
            material.shininess = 0.40
            return material
        }

        let geometry = SCNShape(path: outline, extrusionDepth: 0.22)
        geometry.chamferRadius = 0.04
        let front = material(color)
        let back = material(color.withAlphaComponent(1.0).blended(with: .black, fraction: 0.30))
        let edge = material(color.blended(with: .white, fraction: 0.22))
        geometry.materials = [front, back, edge, edge, edge]
        self.badge.addChildNode(SCNNode(geometry: geometry))

        if kind == .standard {
            let face = SCNPlane(width: 1.42, height: 1.42)
            self.frontArtwork.diffuse.contents = UIColor.clear
            self.frontArtwork.lightingModel = .constant
            self.frontArtwork.writesToDepthBuffer = false
            face.materials = [self.frontArtwork]
            let faceNode = SCNNode(geometry: face)
            faceNode.position.z = 0.116
            faceNode.renderingOrder = 1
            self.badge.addChildNode(faceNode)
        }

        if let number {
            let text = "#\(number)"
            // This rectangle stays inside the arrow's reverse face, including its bevel.
            let plane = SCNPlane(width: kind == .arrow ? 1.28 : 1.60, height: kind == .arrow ? 0.40 : 0.50)
            let label = SCNMaterial()
            label.diffuse.contents = Self.numberTexture(text)
            label.diffuse.minificationFilter = .linear
            label.diffuse.magnificationFilter = .linear
            label.diffuse.mipFilter = .linear
            label.diffuse.maxAnisotropy = 8
            label.lightingModel = .constant
            label.isDoubleSided = false
            label.cullMode = .back
            label.writesToDepthBuffer = false
            plane.materials = [label]
            let labelNode = SCNNode(geometry: plane)
            labelNode.position = kind == .arrow ? SCNVector3(0.15, 0.23, -0.116) : SCNVector3(0, 0, -0.116)
            // Face outward on the reverse. Turning the badge by pi then leaves the text upright,
            // with a total yaw of 2*pi, so the number is not mirrored.
            labelNode.eulerAngles.y = .pi
            labelNode.renderingOrder = 1
            self.badge.addChildNode(labelNode)
        }

        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 1.50
        camera.position = SCNVector3(0, 0, 7)
        scene.rootNode.addChildNode(camera)
        self.pointOfView = camera

        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light?.type = .ambient
        fill.light?.intensity = 540
        scene.rootNode.addChildNode(fill)
        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .omni
        key.light?.intensity = 680
        key.position = SCNVector3(-2, 3, 5)
        scene.rootNode.addChildNode(key)

        self.addGestureRecognizer(self.drag)
        let tap = UITapGestureRecognizer(target: self, action: #selector(self.flip))
        tap.require(toFail: self.drag)
        self.addGestureRecognizer(tap)
        NotificationCenter.default.addObserver(self, selector: #selector(self.updateMotion), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        self.updateMotion()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.motion.stopDeviceMotionUpdates()
    }

    func setFrontArtwork(_ image: CGImage) {
        self.frontArtwork.diffuse.contents = image
        self.setNeedsDisplay()
    }

    func setVisible(_ isVisible: Bool) {
        self.isVisible = isVisible
        self.updateMotion()
    }

    @objc private func updateMotion() {
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        self.drag.isEnabled = !reduceMotion
        self.motion.stopDeviceMotionUpdates()
        self.tilt = .zero
        self.tiltNode.eulerAngles = SCNVector3Zero
        self.baseline = nil
        self.rendersContinuously = self.isVisible && !reduceMotion
        self.isPlaying = self.rendersContinuously
        self.applyRotation(duration: 0)
        guard self.isVisible, !reduceMotion, self.motion.isDeviceMotionAvailable else {
            return
        }
        self.motion.deviceMotionUpdateInterval = 1.0 / 30.0
        self.motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
            guard let self, self.isVisible, !UIAccessibility.isReduceMotionEnabled, let attitude = sample?.attitude else {
                return
            }
            let baseline = self.baseline ?? (attitude.pitch, attitude.roll)
            self.baseline = baseline
            let pitch = max(-0.24, min(0.24, Float(attitude.pitch - baseline.pitch)))
            let roll = max(-0.24, min(0.24, Float(attitude.roll - baseline.roll)))
            self.tilt += (SIMD2(pitch, roll) - self.tilt) * 0.22
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.10
            self.tiltNode.eulerAngles = SCNVector3(self.tilt.x, self.tilt.y, 0)
            SCNTransaction.commit()
        }
    }

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            // A second drag can interrupt the snap to a face. Pick up the visible angle.
            let forward = self.badge.presentation.simdTransform.columns.2
            let visibleYaw = atan2(forward.x, forward.z)
            self.dragOrigin = visibleYaw + ((self.yaw - visibleYaw) / (2 * .pi)).rounded() * (2 * .pi)
            self.yaw = self.dragOrigin
            self.applyRotation(pitch: asin(max(-1, min(1, -forward.y))), duration: 0)
        case .changed:
            let translation = recognizer.translation(in: self)
            let scale = Float.pi / Float(max(1, self.bounds.width))
            self.yaw = self.dragOrigin + Float(translation.x) * scale
            self.applyRotation(pitch: max(-0.55, min(0.55, Float(translation.y) * scale)), duration: 0)
        case .ended, .cancelled, .failed:
            let velocity = recognizer.state == .ended ? recognizer.velocity(in: self).x : 0
            let coast = max(-0.8, min(0.8, Float(velocity) * 0.001))
            self.yaw = ((self.yaw + coast) / .pi).rounded() * .pi
            self.updateAccessibilityFace()
            self.applyRotation(duration: 0.30)
        default:
            break
        }
    }

    @objc private func flip() {
        self.yaw = (self.yaw / .pi).rounded() * .pi + .pi
        self.updateAccessibilityFace()
        self.applyRotation(duration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.30)
    }

    override func accessibilityActivate() -> Bool {
        self.flip()
        return true
    }

    private func updateAccessibilityFace() {
        self.accessibilityLabel = abs(cos(self.yaw / 2)) < 0.5 ? self.backLabel : self.frontLabel
    }

    private func applyRotation(pitch: Float = 0, duration: TimeInterval) {
        SCNTransaction.begin()
        SCNTransaction.animationDuration = duration
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeOut)
        self.badge.eulerAngles = SCNVector3(pitch, self.yaw, 0)
        SCNTransaction.commit()
        self.setNeedsDisplay()
    }

    private static func numberTexture(_ text: String) -> UIImage {
        if let image = self.numbers.object(forKey: text as NSString) {
            return image
        }
        let size = CGSize(width: 480, height: 150)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let plate = UIBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 8, dy: 8), cornerRadius: 28)
            UIColor(white: 0.035, alpha: 0.94).setFill()
            plate.fill()
            UIColor.white.withAlphaComponent(0.20).setStroke()
            plate.lineWidth = 1.5
            plate.stroke()

            let availableSize = CGSize(width: size.width - 48, height: size.height - 32)
            let fontSize = size.height * 0.66
            let measured = (text as NSString).size(withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
            ])
            let fit = min(1, min(availableSize.width / max(1, measured.width), availableSize.height / max(1, measured.height)))
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.9)
            shadow.shadowOffset = CGSize(width: 0, height: 2)
            shadow.shadowBlurRadius = 5
            let value = NSAttributedString(string: text, attributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: fontSize * fit, weight: .bold),
                .foregroundColor: UIColor.white,
                .shadow: shadow
            ])
            let bounds = value.size()
            renderer.cgContext.setAllowsAntialiasing(true)
            value.draw(at: CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2))
        }
        self.numbers.setObject(image, forKey: text as NSString, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
        return image
    }
}

private extension UIColor {
    func blended(with other: UIColor, fraction: CGFloat) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        var otherRed: CGFloat = 0, otherGreen: CGFloat = 0, otherBlue: CGFloat = 0, otherAlpha: CGFloat = 0
        guard self.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              other.getRed(&otherRed, green: &otherGreen, blue: &otherBlue, alpha: &otherAlpha) else {
            return self
        }
        let base = 1 - fraction
        return UIColor(red: red * base + otherRed * fraction, green: green * base + otherGreen * fraction, blue: blue * base + otherBlue * fraction, alpha: alpha * base + otherAlpha * fraction)
    }
}
