import AsyncDisplayKit
import AppBundle
import CoreGraphics
import Dispatch
import Display
import EmojiStatusComponent
import Foundation
import ModelIO
import QuartzCore
import SceneKit
import SceneKit.ModelIO
import TelegramPresentationData
import UIKit

@MainActor
public func makeIOArrowBadgeLabController(presentationData: PresentationData, badgeNumber: Int32?) -> ViewController {
    return IOArrowBadgeGeometryController(presentationData: presentationData, badgeNumber: badgeNumber, viewerTitle: nil)
}

@MainActor
public func makeIOArrowBadgeViewerController(presentationData: PresentationData, badgeNumber: Int32?, title: String) -> ViewController {
    let controller = IOArrowBadgeGeometryController(presentationData: presentationData, badgeNumber: badgeNumber, viewerTitle: title)
    controller.modalPresentationStyle = .pageSheet
    if let sheet = controller.sheetPresentationController {
        sheet.detents = [.medium(), .large()]
        sheet.selectedDetentIdentifier = .medium
        sheet.prefersGrabberVisible = true
    }
    return controller
}

@MainActor
final class IOArrowBadgeGeometryController: ViewController {
    private enum PreviewMode: Int {
        case studio
        case colors
        case uv
    }

    private enum StudioSetting: Hashable {
        case depth
        case bevel
        case roughness
        case gloss
        case keyLight
        case normalStrength
        case returnDelay
    }

    private static let engravingQueue = DispatchQueue(label: "io.arrowBadge.engraving", qos: .userInitiated)
    private static let engravingCache: NSCache<NSString, IOArrowBadgeEngraving> = {
        let cache = NSCache<NSString, IOArrowBadgeEngraving>()
        cache.countLimit = 4
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private let presentationData: PresentationData
    private let badgeNumber: Int32?
    private let viewerTitle: String?
    private let scrollView = UIScrollView()
    private let sceneView = SCNView(frame: .zero, options: nil)
    private let badgeNode = SCNNode()
    private let rearEngravingNode = SCNNode()
    private let tiltNode = SCNNode()
    private let wireframeSwitch = UISwitch()
    private let statisticsSwitch = UISwitch()
    private let orientationTestSwitch = UISwitch()
    private let legend = UIStackView()
    private let studioControls = UIStackView()
    private let studioMaterial = SCNMaterial()
    private let engravedMaterial = SCNMaterial()
    private let keyLight = SCNLight()
    private let shadowNode = SCNNode()
    private let sparklesNode = SCNNode()
    private var studioParameters = IOArrowBadgeStudioParameters()
    private var sliders: [StudioSetting: UISlider] = [:]
    private var readouts: [StudioSetting: UILabel] = [:]
    private var elementColors: [UIColor] = []
    private var engravingRequest: String?
    private var hasEngraving = false
    private var usesExteraLabMesh = false
    private var pendingEngravings: Set<String> = []
    private lazy var checkerboard = Self.makeCheckerboard()
    private lazy var motion = IOArrowBadgeMotion(sceneView: self.sceneView, badgeNode: self.badgeNode, tiltNode: self.tiltNode, sparklesNode: self.sparklesNode, poseSelected: { [weak self] index in
        if let self, self.viewerTitle == nil {
            self.angleControl.selectedSegmentIndex = index
        }
    })
    private lazy var modeControl = UISegmentedControl(items: [
        self.presentationData.strings.IO_ArrowBadgeLab_StudioMode,
        self.presentationData.strings.IO_ArrowBadgeLab_StudioColors,
        self.presentationData.strings.IO_ArrowBadgeLab_StudioUV
    ])
    private lazy var angleControl = UISegmentedControl(items: [
        self.presentationData.strings.IO_ArrowBadgeLab_GeometryFront,
        self.presentationData.strings.IO_ArrowBadgeLab_GeometryAngle,
        self.presentationData.strings.IO_ArrowBadgeLab_GeometryBack,
        self.presentationData.strings.IO_ArrowBadgeLab_EngravingRearAngle
    ])

    init(presentationData: PresentationData, badgeNumber: Int32?, viewerTitle: String?) {
        self.presentationData = presentationData
        self.badgeNumber = badgeNumber
        self.viewerTitle = viewerTitle
        super.init(navigationBarPresentationData: viewerTitle == nil ? NavigationBarPresentationData(presentationData: presentationData) : nil)
        self.title = viewerTitle ?? presentationData.strings.IO_ArrowBadgeLab_Geometry
        self.statusBar.statusBarStyle = viewerTitle == nil ? presentationData.theme.rootController.statusBarStyle.style : .Ignore
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = self.presentationData.theme.list.plainBackgroundColor
        self.displayNode.view.overrideUserInterfaceStyle = self.presentationData.theme.overallDarkAppearance ? .dark : .light
        if let viewerTitle = self.viewerTitle {
            self.loadViewer(title: viewerTitle)
            self.displayNodeDidLoad()
            return
        }

        let strings = self.presentationData.strings
        self.modeControl.selectedSegmentIndex = PreviewMode.studio.rawValue
        self.modeControl.accessibilityLabel = strings.IO_ArrowBadgeLab_StudioPreviewMode
        self.modeControl.addTarget(self, action: #selector(self.updateMaterials), for: .valueChanged)
        self.angleControl.selectedSegmentIndex = 0
        self.angleControl.accessibilityLabel = strings.IO_ArrowBadgeLab_GeometryPose
        self.angleControl.addTarget(self, action: #selector(self.updateAngle), for: .valueChanged)
        self.wireframeSwitch.addTarget(self, action: #selector(self.updateWireframe), for: .valueChanged)
        self.statisticsSwitch.addTarget(self, action: #selector(self.updateStatistics), for: .valueChanged)
        self.orientationTestSwitch.addTarget(self, action: #selector(self.requestEngraving), for: .valueChanged)
        self.configureScene()
        self.sceneView.isAccessibilityElement = true
        self.sceneView.accessibilityLabel = strings.IO_ArrowBadgeLab_MotionPreview
        self.scrollView.panGestureRecognizer.require(toFail: self.motion.panGesture)
        self.configureStudioControls()
        self.requestEngraving()

        self.legend.axis = .vertical
        self.legend.spacing = 4.0
        for (index, color) in self.elementColors.enumerated() {
            let swatch = UIView()
            swatch.backgroundColor = color
            swatch.layer.cornerRadius = 4.0
            swatch.translatesAutoresizingMaskIntoConstraints = false
            swatch.widthAnchor.constraint(equalToConstant: 16.0).isActive = true
            swatch.heightAnchor.constraint(equalToConstant: 16.0).isActive = true
            let label = self.makeLabel(strings.IO_ArrowBadgeLab_GeometryElement(String(index)).string, style: .footnote)
            let row = UIStackView(arrangedSubviews: [swatch, label])
            row.alignment = .center
            row.spacing = 8.0
            self.legend.addArrangedSubview(row)
        }

        let stack = UIStackView(arrangedSubviews: [
            self.sceneView,
            self.makeLabel(self.usesExteraLabMesh ? strings.IO_ArrowBadgeLab_ModelLoaded : strings.IO_ArrowBadgeLab_ModelUnavailable, style: .footnote),
            self.modeControl,
            self.angleControl,
            self.makeMotionButtons(),
            self.makeSwitchRow(strings.IO_ArrowBadgeLab_MotionStatistics, toggle: self.statisticsSwitch),
            self.makeSwitchRow(strings.IO_ArrowBadgeLab_GeometryWireframe, toggle: self.wireframeSwitch),
            self.makeSwitchRow(strings.IO_ArrowBadgeLab_EngravingOrientationTest, toggle: self.orientationTestSwitch),
            self.studioControls,
            self.legend
        ])
        stack.axis = .vertical
        stack.spacing = 12.0
        stack.translatesAutoresizingMaskIntoConstraints = false
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.scrollView.addSubview(stack)
        self.displayNode.view.addSubview(self.scrollView)

        let content = self.scrollView.contentLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 12.0),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12.0),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16.0),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16.0),
            stack.widthAnchor.constraint(equalTo: self.scrollView.frameLayoutGuide.widthAnchor, constant: -32.0),
            self.sceneView.heightAnchor.constraint(equalToConstant: 244.0)
        ])
        self.displayNodeDidLoad()
    }

    private func loadViewer(title: String) {
        let content = self.displayNode.view
        let strings = self.presentationData.strings
        self.configureScene()
        self.requestEngraving()

        let caption = self.makeLabel(title, style: .title2)
        caption.textAlignment = .center
        caption.isAccessibilityElement = false
        self.sceneView.isAccessibilityElement = true
        self.sceneView.accessibilityLabel = self.badgeNumber.map { strings.IO_ArrowBadge_ViewerAccessibility(String($0)).string } ?? title
        self.sceneView.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: strings.IO_ArrowBadgeLab_MotionFlip, actionHandler: { [weak self] _ in
                guard let self else { return false }
                self.motion.flip()
                return true
            }),
            UIAccessibilityCustomAction(name: strings.Common_Close, actionHandler: { [weak self] _ in
                return self?.accessibilityPerformEscape() ?? false
            })
        ]
        content.accessibilityViewIsModal = true

        let stack = UIStackView(arrangedSubviews: [self.sceneView, caption])
        stack.axis = .vertical
        stack.spacing = 12.0
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        let safe = content.safeAreaLayoutGuide
        let width = stack.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -32.0)
        width.priority = .defaultHigh
        let previewHeight = self.sceneView.heightAnchor.constraint(equalToConstant: 256.0)
        previewHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            width,
            previewHeight,
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 500.0),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 16.0),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -16.0),
            stack.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor, constant: 16.0),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -16.0)
        ])
    }

    override func accessibilityPerformEscape() -> Bool {
        guard self.viewerTitle != nil else { return super.accessibilityPerformEscape() }
        self.dismiss(animated: true)
        return true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if self.viewerTitle == nil {
            self.updateStatistics()
        }
        self.motion.setVisible(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        self.motion.setVisible(false)
        self.sceneView.showsStatistics = false
        super.viewWillDisappear(animated)
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        guard self.viewerTitle == nil else { return }
        let top = self.navigationLayout(layout: layout).navigationFrame.maxY
        let width = min(520.0, max(0.0, layout.size.width - layout.safeInsets.left - layout.safeInsets.right))
        let x = layout.safeInsets.left + (layout.size.width - layout.safeInsets.left - layout.safeInsets.right - width) * 0.5
        let height = max(0.0, layout.size.height - top - max(layout.intrinsicInsets.bottom, layout.safeInsets.bottom))
        transition.updateFrame(view: self.scrollView, frame: CGRect(x: x, y: top, width: width, height: height))
    }

    private func configureScene() {
        let outline = ArrowBadgeShape.path(in: CGRect(x: -1.0, y: -1.0, width: 2.0, height: 2.0))
        // UIKit paths are y-down. Preserve the icon's orientation in SceneKit's y-up scene.
        outline.apply(CGAffineTransform(scaleX: 1.0, y: -1.0))
        outline.flatness = 0.005
        let geometry = SCNShape(path: outline, extrusionDepth: CGFloat(self.studioParameters.depth))
        geometry.chamferMode = .both
        geometry.chamferRadius = CGFloat(self.studioParameters.bevel)

        if self.viewerTitle == nil {
            let elementCount = geometry.elementCount
            self.elementColors = (0 ..< elementCount).map { index in
                return UIColor(hue: CGFloat(index) / CGFloat(elementCount), saturation: 0.76, brightness: 0.92, alpha: 1.0)
            }
        }
        if let mesh = Self.loadExteraLabMesh(name: "IOExteraArrowLab"),
           let rearMesh = Self.loadExteraLabMesh(name: "IOExteraArrowLabRear") {
            self.badgeNode.geometry = SCNGeometry(mdlMesh: mesh)
            self.badgeNode.scale = SCNVector3(x: 1.0 / 32.0, y: 1.0 / 32.0, z: 1.0 / 32.0)
            self.rearEngravingNode.geometry = SCNGeometry(mdlMesh: rearMesh)
            self.rearEngravingNode.geometry?.materials = [self.engravedMaterial]
            // Offset in mesh coordinates to keep the overlay clear of the original surface.
            self.rearEngravingNode.position.z = -0.03
            self.rearEngravingNode.isHidden = true
            self.badgeNode.addChildNode(self.rearEngravingNode)
            self.usesExteraLabMesh = true
            self.elementColors = [.systemBlue]
        } else {
            self.badgeNode.geometry = geometry
        }

        let scene = SCNScene()
        scene.rootNode.addChildNode(self.tiltNode)
        self.tiltNode.addChildNode(self.badgeNode)
        let camera = SCNCamera()
        camera.fieldOfView = 30.0
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(x: 0.0, y: 0.0, z: 5.0)
        scene.rootNode.addChildNode(cameraNode)

        self.studioMaterial.lightingModel = .physicallyBased
        self.studioMaterial.diffuse.contents = UIColor(red: 0.38, green: 0.63, blue: 0.98, alpha: 1.0)
        self.studioMaterial.metalness.contents = NSNumber(value: self.studioParameters.metalness)
        self.studioMaterial.roughness.contents = NSNumber(value: self.studioParameters.roughness)
        self.engravedMaterial.lightingModel = .physicallyBased
        self.engravedMaterial.metalness.contents = NSNumber(value: self.studioParameters.metalness)
        self.engravedMaterial.roughness.contents = NSNumber(value: self.studioParameters.roughness)
        self.engravedMaterial.normal.intensity = CGFloat(self.studioParameters.normalStrength)
        // Back at yaw pi: rear-view right is model-space -X. Share the same vertical ramp as Studio.
        if self.usesExteraLabMesh {
            self.engravedMaterial.shaderModifiers = [.geometry: """
                #pragma body
                _geometry.texcoords[0].x = clamp(0.5 - 0.015625 * _geometry.position.x, 0.0, 1.0);
                _geometry.texcoords[0].y = clamp(0.5 - 0.015625 * _geometry.position.y, 0.0, 1.0);
                """]
        } else {
            self.engravedMaterial.shaderModifiers = [.geometry: """
                #pragma body
                _geometry.texcoords[0].x = clamp(0.5 - 0.5 * _geometry.position.x, 0.0, 1.0);
                _geometry.texcoords[0].y = clamp(0.5 - 0.5 * _geometry.position.y, 0.0, 1.0);
                """]
        }
        scene.lightingEnvironment.intensity = CGFloat(self.studioParameters.gloss)

        self.keyLight.type = .directional
        self.keyLight.intensity = CGFloat(self.studioParameters.keyLight)
        let keyNode = SCNNode()
        keyNode.light = self.keyLight
        keyNode.eulerAngles = SCNVector3(x: -0.55, y: 0.42, z: 0.0)
        scene.rootNode.addChildNode(keyNode)

        let fillLight = SCNLight()
        fillLight.type = .ambient
        fillLight.intensity = 110.0
        let fillNode = SCNNode()
        fillNode.light = fillLight
        scene.rootNode.addChildNode(fillNode)
        scene.rootNode.addChildNode(self.shadowNode)
        scene.rootNode.addChildNode(self.sparklesNode)

        self.sceneView.backgroundColor = self.viewerTitle == nil ? self.presentationData.theme.list.itemBlocksBackgroundColor : .clear
        self.sceneView.layer.cornerRadius = 16.0
        self.sceneView.clipsToBounds = true
        self.sceneView.antialiasingMode = .multisampling4X
        self.sceneView.preferredFramesPerSecond = 60
        self.sceneView.rendersContinuously = false
        self.sceneView.isPlaying = false
        self.sceneView.scene = scene
        self.sceneView.pointOfView = cameraNode
        self.updateMaterials()

        Task { @MainActor [weak self] in
            let textures: IOArrowBadgeStudioTextures = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: IOArrowBadgeStudioTextures.shared)
                }
            }
            self?.installStudioTextures(textures)
        }
    }

    private static func loadExteraLabMesh(name: String) -> MDLMesh? {
        guard let url = getAppBundle().url(forResource: name, withExtension: "obj") else {
            return nil
        }
        let asset = MDLAsset(url: url)
        guard asset.count > 0 else { return nil }
        return asset.object(at: 0) as? MDLMesh
    }

    private func installStudioTextures(_ textures: IOArrowBadgeStudioTextures) {
        if let gradient = textures.gradient {
            self.studioMaterial.diffuse.contents = UIImage(cgImage: gradient)
            self.studioMaterial.diffuse.minificationFilter = .linear
            self.studioMaterial.diffuse.magnificationFilter = .linear
            self.studioMaterial.diffuse.mipFilter = .linear
            // Shader positions are mesh-local, before the node's scale is applied.
            if self.usesExteraLabMesh {
                self.studioMaterial.shaderModifiers = [.geometry: """
                    #pragma body
                    _geometry.texcoords[0].y = clamp(0.5 - 0.015625 * _geometry.position.y, 0.0, 1.0);
                    """]
            } else {
                self.studioMaterial.shaderModifiers = [.geometry: """
                    #pragma body
                    _geometry.texcoords[0].y = clamp(0.5 - 0.5 * _geometry.position.y, 0.0, 1.0);
                    """]
            }
        }
        if let environment = textures.environment {
            self.sceneView.scene?.lightingEnvironment.contents = UIImage(cgImage: environment)
        }
        if let shadow = textures.shadow {
            self.shadowNode.geometry = Self.makeBackdrop(width: 1.65, height: 0.36, image: shadow)
            self.shadowNode.position = SCNVector3(x: 0.04, y: -0.99, z: -0.55)
            self.shadowNode.renderingOrder = -1
        }
        if let sparkles = textures.sparkles {
            self.sparklesNode.geometry = Self.makeBackdrop(width: 4.55, height: 2.85, image: sparkles)
            self.sparklesNode.position.z = -0.75
            self.sparklesNode.renderingOrder = -2
        }
        self.sceneView.setNeedsDisplay()
    }

    @objc private func requestEngraving() {
        let text: String? = self.viewerTitle == nil && self.orientationTestSwitch.isOn ? "R7" : self.badgeNumber.map { "#\($0)" }
        self.engravingRequest = text
        self.hasEngraving = false
        guard let text else {
            self.updateMaterials()
            return
        }

        let cacheKey = "\(IOArrowBadgeEngraving.side):\(text)"
        if let texture = Self.engravingCache.object(forKey: cacheKey as NSString) {
            self.installEngraving(texture)
            return
        }
        self.updateMaterials()
        guard self.pendingEngravings.insert(text).inserted else { return }
        let baseFont = UIFont.systemFont(ofSize: 104.0, weight: .bold)
        let descriptor = baseFont.fontDescriptor.withDesign(.rounded) ?? baseFont.fontDescriptor
        let font = UIFont(descriptor: descriptor, size: baseFont.pointSize)
        Task { @MainActor [weak self] in
            let texture: IOArrowBadgeEngraving? = await withCheckedContinuation { continuation in
                Self.engravingQueue.async {
                    continuation.resume(returning: IOArrowBadgeEngraving.make(text: text, font: font))
                }
            }
            guard let self else { return }
            self.pendingEngravings.remove(text)
            guard let texture else { return }
            let side = IOArrowBadgeEngraving.side
            Self.engravingCache.setObject(texture, forKey: cacheKey as NSString, cost: 8 * side * side)
            if self.engravingRequest == text {
                self.installEngraving(texture)
            }
        }
    }

    private func installEngraving(_ texture: IOArrowBadgeEngraving) {
        self.engravedMaterial.diffuse.contents = UIImage(cgImage: texture.diffuse)
        self.engravedMaterial.normal.contents = UIImage(cgImage: texture.normal)
        for property in [self.engravedMaterial.diffuse, self.engravedMaterial.normal] {
            property.minificationFilter = .linear
            property.magnificationFilter = .linear
            property.mipFilter = .linear
            property.maxAnisotropy = 6.0
        }
        self.hasEngraving = true
        self.updateMaterials()
    }

    private static func makeBackdrop(width: CGFloat, height: CGFloat, image: CGImage) -> SCNPlane {
        let material = SCNMaterial()
        material.diffuse.contents = UIImage(cgImage: image)
        material.lightingModel = .constant
        material.writesToDepthBuffer = false
        let plane = SCNPlane(width: width, height: height)
        plane.materials = [material]
        return plane
    }

    @objc private func updateAngle() {
        self.motion.selectPreset(self.angleControl.selectedSegmentIndex)
    }

    @objc private func flipBadge() {
        self.motion.flip()
    }

    @objc private func resetPose() {
        self.motion.selectPreset(0)
    }

    @objc private func updateStatistics() {
        self.sceneView.showsStatistics = self.statisticsSwitch.isOn
    }

    private func makeMotionButtons() -> UIView {
        let strings = self.presentationData.strings
        let flip = UIButton(type: .system)
        flip.setTitle(strings.IO_ArrowBadgeLab_MotionFlip, for: .normal)
        flip.addTarget(self, action: #selector(self.flipBadge), for: .touchUpInside)
        let reset = UIButton(type: .system)
        reset.setTitle(strings.IO_ArrowBadgeLab_MotionReset, for: .normal)
        reset.addTarget(self, action: #selector(self.resetPose), for: .touchUpInside)
        for button in [flip, reset] {
            button.tintColor = self.presentationData.theme.list.itemAccentColor
            button.titleLabel?.font = UIFont.preferredFont(forTextStyle: .body)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.titleLabel?.numberOfLines = 0
            button.titleLabel?.textAlignment = .center
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44.0).isActive = true
        }
        let row = UIStackView(arrangedSubviews: [flip, reset])
        row.distribution = .fillEqually
        row.spacing = 12.0
        return row
    }

    @objc private func updateWireframe() {
        self.sceneView.debugOptions = self.wireframeSwitch.isOn ? .showWireframe : []
        self.sceneView.setNeedsDisplay()
    }

    @objc private func updateMaterials() {
        if self.viewerTitle != nil {
            self.applyStudioMaterials()
            self.sceneView.setNeedsDisplay()
            return
        }
        let mode = PreviewMode(rawValue: self.modeControl.selectedSegmentIndex) ?? .studio
        switch mode {
        case .studio:
            self.applyStudioMaterials()
        case .colors, .uv:
            self.rearEngravingNode.isHidden = true
            self.badgeNode.geometry?.materials = self.elementColors.map { color in
                let material = SCNMaterial()
                material.lightingModel = .constant
                if mode == .uv {
                    material.diffuse.contents = self.checkerboard
                    material.diffuse.minificationFilter = .linear
                    material.diffuse.magnificationFilter = .linear
                    material.diffuse.mipFilter = .linear
                } else {
                    material.diffuse.contents = color
                }
                return material
            }
        }
        self.legend.isHidden = mode != .colors
        self.studioControls.isHidden = mode != .studio
        self.shadowNode.isHidden = mode != .studio
        self.sparklesNode.isHidden = mode != .studio
        self.sceneView.setNeedsDisplay()
    }

    private func applyStudioMaterials() {
        guard let geometry = self.badgeNode.geometry else { return }
        geometry.materials = [self.studioMaterial]
        if self.usesExteraLabMesh {
            self.rearEngravingNode.isHidden = !self.hasEngraving
            return
        }
        guard self.hasEngraving else { return }
        let center = IOArrowBadgeEngraving.center
        let from = SCNVector3(x: Float(center.x), y: Float(center.y), z: -2.0)
        let to = SCNVector3(x: from.x, y: from.y, z: 0.0)
        // Resolve the back cap from the actual mesh without depending on SCNShape's slot order.
        let hits = self.badgeNode.hitTestWithSegment(from: from, to: to, options: nil)
        guard let cap = hits.first(where: { $0.node === self.badgeNode && $0.localNormal.z < -0.99 }),
              (0 ..< geometry.elementCount).contains(cap.geometryIndex) else {
            return
        }
        var materials = Array(repeating: self.studioMaterial, count: geometry.elementCount)
        materials[cap.geometryIndex] = self.engravedMaterial
        geometry.materials = materials
    }

    private func configureStudioControls() {
        let strings = self.presentationData.strings
        let settings: [(StudioSetting, String, ClosedRange<Float>, Float)] = [
            (.depth, strings.IO_ArrowBadgeLab_StudioDepth, 0.50 ... 0.80, self.studioParameters.depth),
            (.bevel, strings.IO_ArrowBadgeLab_StudioBevel, 0.04 ... self.bevelMaximum(depth: self.studioParameters.depth), self.studioParameters.bevel),
            (.roughness, strings.IO_ArrowBadgeLab_StudioRoughness, 0.20 ... 0.70, self.studioParameters.roughness),
            (.gloss, strings.IO_ArrowBadgeLab_StudioGloss, 0.0 ... 1.0, self.studioParameters.gloss),
            (.keyLight, strings.IO_ArrowBadgeLab_StudioKeyLight, 0.0 ... 1100.0, self.studioParameters.keyLight),
            (.normalStrength, strings.IO_ArrowBadgeLab_EngravingStrength, 0.0 ... 1.0, self.studioParameters.normalStrength),
            (.returnDelay, strings.IO_ArrowBadgeLab_MotionReturnDelay, 1.0 ... 2.0, Float(self.motion.returnDelay))
        ]
        self.studioControls.axis = .vertical
        self.studioControls.spacing = 8.0
        for (setting, name, range, value) in settings {
            let slider = UISlider()
            slider.minimumValue = range.lowerBound
            slider.maximumValue = range.upperBound
            slider.value = value
            slider.isContinuous = setting != .depth && setting != .bevel
            if self.usesExteraLabMesh && (setting == .depth || setting == .bevel) {
                slider.isEnabled = false
            }
            slider.minimumTrackTintColor = self.presentationData.theme.list.itemAccentColor
            slider.accessibilityLabel = name
            slider.addTarget(self, action: #selector(self.updateStudioParameters), for: .valueChanged)
            self.sliders[setting] = slider
            let nameLabel = self.makeLabel(name, style: .subheadline)
            nameLabel.isAccessibilityElement = false
            let readout = self.makeLabel("", style: .subheadline)
            readout.isAccessibilityElement = false
            readout.setContentHuggingPriority(.required, for: .horizontal)
            self.readouts[setting] = readout
            let header = UIStackView(arrangedSubviews: [nameLabel, readout])
            header.alignment = .center
            header.spacing = 8.0
            let row = UIStackView(arrangedSubviews: [header, slider])
            row.axis = .vertical
            self.studioControls.addArrangedSubview(row)
            self.updateReadout(for: setting, value: value)
        }
    }

    @objc private func updateStudioParameters() {
        guard let depth = self.sliders[.depth], let bevel = self.sliders[.bevel],
              let roughness = self.sliders[.roughness], let gloss = self.sliders[.gloss],
              let keyLight = self.sliders[.keyLight] else {
            return
        }
        let clampedBevel = min(bevel.value, self.bevelMaximum(depth: depth.value))
        bevel.maximumValue = self.bevelMaximum(depth: depth.value)
        bevel.value = clampedBevel

        // Retessellate only on a depth or bevel change, after the slider is released.
        if let geometry = self.badgeNode.geometry as? SCNShape, self.studioParameters.depth != depth.value || self.studioParameters.bevel != clampedBevel {
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.0
            // Shrink the old bevel before shrinking the extrusion.
            if geometry.chamferRadius > CGFloat(clampedBevel) {
                geometry.chamferRadius = CGFloat(clampedBevel)
            }
            if self.studioParameters.depth != depth.value {
                geometry.extrusionDepth = CGFloat(depth.value)
            }
            if geometry.chamferRadius != CGFloat(clampedBevel) {
                geometry.chamferRadius = CGFloat(clampedBevel)
            }
            SCNTransaction.commit()
            self.updateMaterials()
        }
        self.studioParameters.depth = depth.value
        self.studioParameters.bevel = clampedBevel
        self.studioParameters.roughness = roughness.value
        self.studioParameters.gloss = gloss.value
        self.studioParameters.keyLight = keyLight.value
        if let normalStrength = self.sliders[.normalStrength]?.value {
            self.studioParameters.normalStrength = normalStrength
            self.engravedMaterial.normal.intensity = CGFloat(normalStrength)
        }
        if let returnDelay = self.sliders[.returnDelay]?.value {
            self.motion.returnDelay = Double(returnDelay)
        }
        self.studioMaterial.roughness.contents = NSNumber(value: roughness.value)
        self.engravedMaterial.roughness.contents = NSNumber(value: roughness.value)
        self.sceneView.scene?.lightingEnvironment.intensity = CGFloat(gloss.value)
        self.keyLight.intensity = CGFloat(keyLight.value)
        for (setting, slider) in self.sliders {
            self.updateReadout(for: setting, value: slider.value)
        }
        self.sceneView.setNeedsDisplay()
    }

    private func bevelMaximum(depth: Float) -> Float {
        return min(0.30, depth * 0.45)
    }

    private func updateReadout(for setting: StudioSetting, value: Float) {
        let text = String(format: setting == .keyLight ? "%.0f" : "%.2f", Double(value))
        self.readouts[setting]?.text = text
        self.sliders[setting]?.accessibilityValue = text
    }

    private func makeLabel(_ text: String, style: UIFont.TextStyle) -> UILabel {
        let label = UILabel()
        label.text = text
        label.textColor = self.presentationData.theme.list.itemPrimaryTextColor
        label.font = UIFont.preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        return label
    }

    private func makeSwitchRow(_ title: String, toggle: UISwitch) -> UIView {
        let label = self.makeLabel(title, style: .body)
        label.isAccessibilityElement = false
        toggle.accessibilityLabel = title
        toggle.onTintColor = self.presentationData.theme.list.itemAccentColor
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [label, toggle])
        row.alignment = .center
        row.spacing = 8.0
        return row
    }

    private static func makeCheckerboard() -> UIImage {
        let cell: CGFloat = 16.0
        let size = CGSize(width: cell * 8.0, height: cell * 8.0)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { output in
            let context = output.cgContext
            for row in 0 ..< 8 {
                for column in 0 ..< 8 {
                    let color = (row + column).isMultiple(of: 2) ? UIColor.white : UIColor(white: 0.20, alpha: 1.0)
                    context.setFillColor(color.cgColor)
                    context.fill(CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell))
                }
            }
            // An asymmetric marker makes mirrored and swapped UV axes visible.
            context.setFillColor(UIColor.red.cgColor)
            context.fill(CGRect(x: 0.0, y: 0.0, width: 3.0 * cell, height: 0.5 * cell))
            context.fill(CGRect(x: 0.0, y: 0.0, width: 0.5 * cell, height: 2.0 * cell))
            context.setFillColor(UIColor.blue.cgColor)
            context.fillEllipse(in: CGRect(x: 5.0 * cell, y: 5.5 * cell, width: cell, height: cell))
        }
    }
}
