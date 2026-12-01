import CoreGraphics
import CoreMotion
import Dispatch
import Display
import Foundation
import QuartzCore
import SceneKit
import simd
import UIKit

@MainActor
final class IOArrowBadgeMotion: NSObject {
    private enum Phase {
        case still
        case dragging(origin: SIMD2<Double>)
        case coasting(velocity: SIMD2<Double>, returnAt: CFTimeInterval)
        case turning(from: SIMD2<Double>, to: SIMD2<Double>, start: CFTimeInterval, duration: CFTimeInterval)
    }

    private let sceneView: SCNView
    private let badgeNode: SCNNode
    private let tiltNode: SCNNode
    private let sparklesNode: SCNNode
    private let poseSelected: (Int) -> Void
    private let motionManager = CMMotionManager()
    private let haptic = UIImpactFeedbackGenerator(style: .soft)
    private var displayLink: CADisplayLink?
    private var previousTime: CFTimeInterval?
    private var phase: Phase = .still
    private var pose = SIMD2<Double>.zero
    private var restPose = SIMD2<Double>.zero
    private var restIndex = 0
    private var referenceAttitude: simd_quatd?
    private var interfaceOrientation: UIInterfaceOrientation?
    private var tilt = SIMD2<Double>.zero
    private var lastRenderedTilt = SIMD2<Double>.zero
    private var lastRenderedPose = SIMD2<Double>.zero
    private var isVisible = false
    private var isApplicationActive = UIApplication.shared.applicationState == .active
    private var reduceMotion = UIAccessibility.isReduceMotionEnabled
    private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    var returnDelay: Double = 1.5
    private(set) lazy var panGesture = UIPanGestureRecognizer(target: self, action: #selector(self.pan(_:)))

    init(sceneView: SCNView, badgeNode: SCNNode, tiltNode: SCNNode, sparklesNode: SCNNode, poseSelected: @escaping (Int) -> Void) {
        self.sceneView = sceneView
        self.badgeNode = badgeNode
        self.tiltNode = tiltNode
        self.sparklesNode = sparklesNode
        self.poseSelected = poseSelected
        super.init()

        self.panGesture.maximumNumberOfTouches = 1
        sceneView.addGestureRecognizer(self.panGesture)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(self.flip))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.require(toFail: self.panGesture)
        sceneView.addGestureRecognizer(doubleTap)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(self.settingsChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(self.settingsChanged), name: .NSProcessInfoPowerStateDidChange, object: nil)
        center.addObserver(self, selector: #selector(self.applicationDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(self.applicationWillResignActive), name: UIApplication.willResignActiveNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func setVisible(_ visible: Bool) {
        self.isVisible = visible
        self.updateActivity()
    }

    func selectPreset(_ index: Int) {
        switch index {
        case 1:
            self.restPose = SIMD2(0.32, -0.85)
        case 2:
            self.restPose = SIMD2(0.0, .pi)
        case 3:
            self.restPose = SIMD2(-0.22, Double.pi - 0.35)
        default:
            self.restPose = .zero
        }
        self.restIndex = index
        self.poseSelected(index)
        self.phase = .still
        self.pose = self.restPose
        self.referenceAttitude = nil
        self.tilt = .zero
        self.renderPose(force: true)
        self.updateDisplayLink()
    }

    @objc func flip() {
        guard self.isVisible && self.isApplicationActive else { return }
        let currentSide: SIMD2<Double>
        if case .turning = self.phase {
            currentSide = self.restPose
        } else {
            currentSide = self.pose
        }
        let toBack = cos(currentSide.y) >= 0.0
        self.restIndex = toBack ? 2 : 0
        self.restPose = SIMD2(0.0, toBack ? .pi : 0.0)
        self.poseSelected(self.restIndex)
        self.haptic.impactOccurred()
        self.turnToRest(start: CACurrentMediaTime(), duration: 0.45)
        self.updateDisplayLink()
    }

    @objc private func pan(_ gesture: UIPanGestureRecognizer) {
        guard self.isVisible && self.isApplicationActive else { return }
        let sensitivity = Double.pi / Double(max(1.0, self.sceneView.bounds.width))
        switch gesture.state {
        case .began:
            self.phase = .dragging(origin: self.pose)
            self.poseSelected(UISegmentedControl.noSegment)
        case .changed:
            guard case let .dragging(origin) = self.phase else { return }
            let translation = gesture.translation(in: self.sceneView)
            self.pose = Self.clampPitch(origin + SIMD2(Double(translation.y), Double(translation.x)) * sensitivity)
            self.renderPose(force: true)
        case .ended, .cancelled, .failed:
            guard case .dragging = self.phase else { return }
            if self.reduceMotion {
                self.phase = .still
            } else {
                let speed = gesture.state == .ended ? gesture.velocity(in: self.sceneView) : .zero
                let velocity = SIMD2(
                    max(-3.0, min(3.0, Double(speed.y) * sensitivity)),
                    max(-8.0, min(8.0, Double(speed.x) * sensitivity))
                )
                self.phase = .coasting(velocity: velocity, returnAt: CACurrentMediaTime() + self.returnDelay)
            }
        default:
            return
        }
        self.updateDisplayLink()
    }

    private func turnToRest(start: CFTimeInterval, duration: CFTimeInterval) {
        if self.reduceMotion {
            self.pose = self.restPose
            self.phase = .still
            self.renderPose(force: true)
        } else {
            var nearest = self.restPose
            let turn = (nearest.y - self.pose.y).remainder(dividingBy: 2.0 * Double.pi)
            nearest.y = self.pose.y + turn
            self.phase = .turning(from: self.pose, to: nearest, start: start, duration: duration)
        }
    }

    @objc private nonisolated func settingsChanged() {
        DispatchQueue.main.async { [weak self] in self?.updateActivity() }
    }

    @objc private func applicationDidBecomeActive() {
        self.isApplicationActive = true
        self.updateActivity()
    }

    @objc private func applicationWillResignActive() {
        self.isApplicationActive = false
        self.updateActivity()
    }

    private func updateActivity() {
        self.reduceMotion = UIAccessibility.isReduceMotionEnabled
        self.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let active = self.isVisible && self.isApplicationActive
        if !active {
            self.phase = .still
        } else if self.reduceMotion {
            switch self.phase {
            case .coasting, .turning:
                self.phase = .still
            case .still, .dragging:
                break
            }
        }
        let wantsTilt = active && !self.reduceMotion && !self.lowPowerMode && self.motionManager.isDeviceMotionAvailable
        if wantsTilt {
            if !self.motionManager.isDeviceMotionActive {
                self.motionManager.deviceMotionUpdateInterval = 1.0 / 30.0
                self.motionManager.startDeviceMotionUpdates()
            }
        } else {
            if self.motionManager.isDeviceMotionActive {
                self.motionManager.stopDeviceMotionUpdates()
            }
            self.referenceAttitude = nil
            self.interfaceOrientation = nil
            self.tilt = .zero
        }
        if !active || self.reduceMotion || self.lowPowerMode {
            self.sparklesNode.opacity = 1.0
        }
        self.renderPose(force: true)
        self.updateDisplayLink()
    }

    private var hasActivePoseMotion: Bool {
        if case .still = self.phase { return false }
        return true
    }

    private func updateDisplayLink() {
        let needsFrames = self.isVisible && self.isApplicationActive && !self.reduceMotion
            && (self.hasActivePoseMotion || self.motionManager.isDeviceMotionActive || self.sparklesNode.opacity < 1.0)
        if needsFrames && self.displayLink == nil {
            let target = DisplayLinkTarget { [weak self] link in
                guard let self else {
                    link.invalidate()
                    return
                }
                self.tick(at: link.timestamp)
            }
            let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.event(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30.0, maximum: 60.0, preferred: 60.0)
            self.displayLink = link
            link.add(to: .main, forMode: .common)
        } else if !needsFrames {
            self.displayLink?.invalidate()
            self.displayLink = nil
            self.previousTime = nil
        }
    }

    private func tick(at time: CFTimeInterval) {
        let dt = min(0.05, max(0.0, time - (self.previousTime ?? time)))
        self.previousTime = time
        switch self.phase {
        case let .coasting(velocity, returnAt):
            if time >= returnAt {
                self.turnToRest(start: time, duration: 0.55)
            } else {
                let damping = exp(-6.0 * dt)
                self.pose = Self.clampPitch(self.pose + velocity * ((1.0 - damping) / 6.0))
                self.phase = .coasting(velocity: velocity * damping, returnAt: returnAt)
            }
        case let .turning(from, to, start, duration):
            let t = min(1.0, max(0.0, (time - start) / duration))
            let progress = t * t * (3.0 - 2.0 * t)
            self.pose = from + (to - from) * progress
            if t == 1.0 {
                self.pose = self.restPose
                self.phase = .still
                self.poseSelected(self.restIndex)
            }
        case .still, .dragging:
            break
        }
        self.updateTilt(dt: dt)
        self.renderPose()
        self.updateSparkles(time: time, dt: dt)
        self.updateDisplayLink()
    }

    private func updateTilt(dt: Double) {
        guard self.motionManager.isDeviceMotionActive,
              let quaternion = self.motionManager.deviceMotion?.attitude.quaternion else { return }
        let attitude = simd_quatd(ix: quaternion.x, iy: quaternion.y, iz: quaternion.z, r: quaternion.w)
        let windowScene = self.sceneView.window?.windowScene
        let orientation: UIInterfaceOrientation
        if #available(iOS 26.0, *) {
            orientation = windowScene?.effectiveGeometry.interfaceOrientation ?? .portrait
        } else {
            orientation = windowScene?.interfaceOrientation ?? .portrait
        }
        if self.referenceAttitude == nil || self.interfaceOrientation != orientation {
            self.referenceAttitude = attitude
            self.interfaceOrientation = orientation
        }
        guard let reference = self.referenceAttitude else { return }
        let forward = simd_act(reference.inverse * attitude, SIMD3<Double>(0.0, 0.0, 1.0))
        let axes: SIMD2<Double>
        switch orientation {
        case .landscapeLeft: axes = SIMD2(-forward.y, forward.x)
        case .landscapeRight: axes = SIMD2(forward.y, -forward.x)
        case .portraitUpsideDown: axes = SIMD2(-forward.x, -forward.y)
        default: axes = SIMD2(forward.x, forward.y)
        }
        let limit = Double.pi / 10.0
        let pitch = max(-limit, min(limit, -atan2(axes.y, forward.z)))
        let yaw = max(-limit, min(limit, atan2(axes.x, forward.z)))
        let target = SIMD2(abs(pitch) < 0.005 ? 0.0 : pitch, abs(yaw) < 0.005 ? 0.0 : yaw)
        self.tilt += (target - self.tilt) * (1.0 - exp(-dt / 0.10))
    }

    private func renderPose(force: Bool = false) {
        guard force || simd_length_squared(self.pose - self.lastRenderedPose) > 0.000001
                || simd_length_squared(self.tilt - self.lastRenderedTilt) > 0.000001 else { return }
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.0
        self.badgeNode.eulerAngles = SCNVector3(x: Float(self.pose.x), y: Float(self.pose.y), z: 0.0)
        self.tiltNode.eulerAngles = SCNVector3(x: Float(self.tilt.x), y: Float(self.tilt.y), z: 0.0)
        SCNTransaction.commit()
        self.lastRenderedPose = self.pose
        self.lastRenderedTilt = self.tilt
        self.sceneView.setNeedsDisplay()
    }

    private func updateSparkles(time: Double, dt: Double) {
        guard !self.sparklesNode.isHidden else {
            self.sparklesNode.opacity = 1.0
            return
        }
        let target = self.hasActivePoseMotion && !self.lowPowerMode ? 0.92 + 0.08 * cos(time * 2.0) : 1.0
        let current = Double(self.sparklesNode.opacity)
        if abs(target - current) > 0.004 {
            self.sparklesNode.opacity = CGFloat(current + (target - current) * (1.0 - exp(-dt * 9.0)))
            self.sceneView.setNeedsDisplay()
        } else if target == 1.0 && current != 1.0 {
            self.sparklesNode.opacity = 1.0
            self.sceneView.setNeedsDisplay()
        }
    }

    private static func clampPitch(_ pose: SIMD2<Double>) -> SIMD2<Double> {
        return SIMD2(max(-0.8, min(0.8, pose.x)), pose.y)
    }
}
