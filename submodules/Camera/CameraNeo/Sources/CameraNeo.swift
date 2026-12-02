import Foundation
import UIKit
import AVFoundation
import CoreMedia
import CoreVideo
import SwiftSignalKit
import DeviceModel
import Camera
import os.log

private let cameraCaptureLog = OSLog(subsystem: "org.telegram.CameraNeo", category: "Capture")

private enum CaptureInitializationStatus {
    case pending
    case ready
    case failed(CameraRecordingError)
}

final class CameraNeo: NSObject, CameraProtocol {
    private let configuration: Camera.Configuration
    private let useMultiCam: Bool
    private let roundVideoMode: NeoCameraImpl.RoundVideoMode
    private let initialZoom: CGFloat
    private let log: ((String) -> Void)?
    private let previewView: CameraPreviewView?
    private let secondaryPreviewView: CameraPreviewView?

    private let sessionQueue = DispatchQueue(label: "Camera.Session", qos: .userInitiated)
    private let mediaQueue = DispatchQueue(label: "Camera.Media", qos: .userInitiated)
    private let sessionQueueKey = DispatchSpecificKey<Void>()
    private let mediaQueueKey = DispatchSpecificKey<Void>()

    private let session: AVCaptureSession
    private var wantsRunning = false
    private var isConfigured = false
    private var isInvalidated = false

    private var backDevice: AVCaptureDevice?
    private var frontDevice: AVCaptureDevice?
    private var singleVideoInput: AVCaptureDeviceInput?
    private var backVideoInput: AVCaptureDeviceInput?
    private var frontVideoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?

    private var primaryVideoOutput: AVCaptureVideoDataOutput?
    private var secondaryVideoOutput: AVCaptureVideoDataOutput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var stabilizationObservers: [NSKeyValueObservation] = []
    private let secondaryVideoOutputIdentity = Atomic<ObjectIdentifier?>(value: nil)
    private let audioOutputIdentity = Atomic<ObjectIdentifier?>(value: nil)

    private var singleFramesEnabled = true
    private var awaitsPositionFrame = false
    private var deliveredFrameCount: Int = 0
    private var deliveredFpsWindowStart: CFTimeInterval = 0.0
    private var singleMediaPosition: Camera.Position
    private var singleMediaInputIdentity: ObjectIdentifier?
    private var recordingOrientation: AVCaptureVideoOrientation = .portrait
    private let frontDigitalZoom = Atomic<Float>(value: 1.0)
    private let backDigitalZoom = Atomic<Float>(value: 1.0)
    private var backLensCaptures: [(level: CGFloat, device: AVCaptureDevice)] = []
    private var zoomObservation: NSKeyValueObservation?
    private var lastZoomLogTimestamp: CFTimeInterval = 0

    private var frameProcessor: RoundVideoFrameProcessor?
    private var recorder: VideoRecorder?
    private let recordingActive = Atomic<Bool>(value: false)
    private let recordingStopRequested = Atomic<Bool>(value: false)
    private let recordingDuration = Atomic<Double>(value: 0.0)
    private let singleCameraSwitchGeneration = Atomic<Int>(value: 0)
    private let recordingCompletionPipe = ValuePipe<VideoCaptureResult>()
    private let captureInitializationStatus = Atomic<CaptureInitializationStatus>(value: .pending)

    private var mainVideoOutput: CameraVideoOutput?
    private var additionalVideoOutput: CameraVideoOutput?

    private let positionValue: Atomic<Camera.Position>
    private let positionPromise: ValuePromise<Camera.Position>
    private let zoomStatePromise = ValuePromise<CameraZoomState>(ignoreRepeated: true)
    private var zoomLevels: [Float] = [1.0, 2.0]
    private var currentZoom: CGFloat = 1.0
    private var zoomByPosition: [Camera.Position: CGFloat] = [:]
    private var frontNormalZoomFactor: CGFloat = 1.0
    private var currentMaxZoom: CGFloat = 2.0
    private let flashModePromise = ValuePromise<Camera.FlashMode>(.off)
    private let hasTorchPromise = ValuePromise<Bool>(false)
    private let isFlashActivePromise = ValuePromise<Bool>(false)
    private let transitionImagePromise = ValuePromise<UIImage?>(nil)
    private let modeChangePromise = ValuePromise<Camera.ModeChange>(.none)

    let metrics: Camera.Metrics

    init(
        configuration: Camera.Configuration,
        previewView: CameraPreviewView?,
        secondaryPreviewView: CameraPreviewView?,
        useMultiCam: Bool,
        roundVideoMode: NeoCameraImpl.RoundVideoMode,
        initialZoom: CGFloat,
        log: ((String) -> Void)?
    ) {
        self.configuration = configuration
        self.previewView = previewView
        self.secondaryPreviewView = secondaryPreviewView
        self.useMultiCam = useMultiCam
        self.roundVideoMode = roundVideoMode
        self.initialZoom = initialZoom
        self.log = log
        self.singleMediaPosition = configuration.position
        self.positionValue = Atomic<Camera.Position>(value: configuration.position)
        self.positionPromise = ValuePromise<Camera.Position>(configuration.position)
        self.metrics = Camera.Metrics(model: DeviceModel.current)

        if useMultiCam, #available(iOS 13.0, *) {
            self.session = AVCaptureMultiCamSession()
        } else {
            self.session = AVCaptureSession()
        }

        super.init()

        if configuration.isRoundVideo {
            RoundVideoCenterStageSuppression.acquire()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(self.powerStateDidChange), name: .NSProcessInfoPowerStateDidChange, object: nil)

        self.log?("CameraNeo.init: config.position=\(configuration.position.rawValue) useMultiCam=\(useMultiCam)")
        self.session.usesApplicationAudioSession = true
        self.session.automaticallyConfiguresApplicationAudioSession = false

        self.sessionQueue.setSpecific(key: self.sessionQueueKey, value: ())
        self.mediaQueue.setSpecific(key: self.mediaQueueKey, value: ())
        self.previewView?.setSession(self.session, automaticallyConnect: !useMultiCam)
        if useMultiCam {
            self.secondaryPreviewView?.setSession(self.session, automaticallyConnect: false)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.sessionRuntimeError(_:)),
            name: .AVCaptureSessionRuntimeError,
            object: self.session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.sessionInterruptionEnded(_:)),
            name: .AVCaptureSessionInterruptionEnded,
            object: self.session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.sessionDidStartRunning(_:)),
            name: .AVCaptureSessionDidStartRunning,
            object: self.session
        )

        self.sessionQueue.async { [weak self] in
            self?.configureSession()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if self.configuration.isRoundVideo {
            RoundVideoCenterStageSuppression.release()
        }
        let cleanUpSession = {
            self.primaryVideoOutput?.setSampleBufferDelegate(nil, queue: nil)
            self.secondaryVideoOutput?.setSampleBufferDelegate(nil, queue: nil)
            self.audioOutput?.setSampleBufferDelegate(nil, queue: nil)
            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.tearDownSession()
        }
        if DispatchQueue.getSpecific(key: self.sessionQueueKey) != nil {
            cleanUpSession()
        } else {
            self.sessionQueue.sync(execute: cleanUpSession)
        }
        if DispatchQueue.getSpecific(key: self.mediaQueueKey) != nil {
            self.recorder?.cancel()
        } else {
            self.mediaQueue.sync {
                self.recorder?.cancel()
            }
        }
    }

    func startCapture() {
        self.sessionQueue.async { [weak self] in
            guard let self, !self.isInvalidated else {
                return
            }
            self.wantsRunning = true
            if !self.isConfigured {
                self.configureSession()
            }
            if self.isConfigured && !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stopCapture(invalidate: Bool) {
        self.sessionQueue.async { [weak self] in
            guard let self else {
                return
            }
            self.wantsRunning = false
            if self.session.isRunning {
                self.session.stopRunning()
            }
            if invalidate {
                self.isInvalidated = true
                self.tearDownSession()
                let session = self.session
                DispatchQueue.main.async { [weak self] in
                    self?.previewView?.invalidate(for: session)
                    self?.secondaryPreviewView?.invalidate(for: session)
                }
            }
        }

        if invalidate {
            self.mediaQueue.async { [weak self] in
                guard let self else {
                    return
                }
                self.recorder?.cancel()
                self.recorder = nil
                let _ = self.recordingActive.modify { _ in false }
                let _ = self.recordingStopRequested.modify { _ in false }
            }
        }
    }

    var position: Signal<Camera.Position, NoError> {
        return self.positionPromise.get()
    }

    func togglePosition() {
        self.enqueuePositionChange(to: nil)
    }

    func setPosition(_ position: Camera.Position) {
        self.enqueuePositionChange(to: position)
    }

    private func enqueuePositionChange(to requestedPosition: Camera.Position?) {
        self.sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.isInvalidated else {
                return
            }
            let previousPosition = self.positionValue.with { $0 }
            let position = requestedPosition ?? (previousPosition == .front ? .back : .front)
            guard previousPosition != position else {
                return
            }
            let generation = self.singleCameraSwitchGeneration.modify { $0 + 1 }
            self.modeChangePromise.set(.position)
            self.mediaQueue.sync {
                if !self.useMultiCam {
                    self.singleFramesEnabled = false
                    self.recorder?.beginSingleCameraSwitch(generation: generation, from: previousPosition, to: position)
                }
            }
            if previousPosition == .back, let device = self.backDevice {
                self.withLockedDevice(device) {
                    if $0.isTorchModeSupported(.off) { $0.torchMode = .off }
                }
            }
            if self.useMultiCam {
                let _ = self.positionValue.swap(position)
                self.mediaQueue.async { [weak self] in
                    self?.recorder?.beginPositionChange(to: position)
                }
                if let device = self.activeDevice {
                    self.updateZoomLimits(for: device)
                    self.applyZoomScale(1.0)
                }
                self.positionPromise.set(position)
                self.updateActiveDeviceState()
                self.modeChangePromise.set(.none)
            } else {
                self.switchSingleCamera(to: position, generation: generation)
                self.sessionQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self, self.singleCameraSwitchGeneration.with({ $0 }) == generation else { return }
                    self.modeChangePromise.set(.none)
                }
            }
        }
    }

    func setDualCameraEnabled(_ enabled: Bool) {
    }

    func setCaptureMode(_ mode: CameraCaptureMode) -> Signal<Void, NoError> {
        return .single(Void())
    }

    func setZoomScale(_ zoomScale: CGFloat) {
        self.sessionQueue.async { [weak self] in
            self?.applyZoomScale(zoomScale, canSwitchBackLens: false)
        }
    }

    private func applyZoomScale(_ zoomScale: CGFloat, rampRate: Float? = nil, canSwitchBackLens: Bool = true) {
        dispatchPrecondition(condition: .onQueue(self.sessionQueue))
        guard self.isConfigured, !self.isInvalidated, zoomScale.isFinite else {
            return
        }
        let position = self.positionValue.with { $0 }
        let scale = min(self.currentMaxZoom, max(CGFloat(self.zoomLevels.first ?? 1.0), zoomScale))
        if canSwitchBackLens, position == .back, !self.useMultiCam,
           let capture = self.backLensCaptures.last(where: { $0.level <= scale + 0.01 }),
           self.backDevice !== capture.device {
            self.switchBackLens(to: capture.device, zoomFactor: scale / capture.level)
        }
        guard let device = self.activeDevice else {
            return
        }
        let baseFactor = self.zoomBaseFactor(for: device)
        var requested = position == .back && self.backLensCaptures.isEmpty
            ? roundVideoRearZoomFactor(scale, device: device, toHardware: true)
            : scale * baseFactor
        if let stop = device.virtualDeviceSwitchOverVideoZoomFactors.first(where: {
            abs(CGFloat($0.doubleValue) - requested) < 0.0001
        }) {
            requested = CGFloat(stop.doubleValue)
        }
        let hardwareTarget = self.clampedZoom(requested, device: device)
        let zoomApplied = self.withLockedDevice(device) { device in
            device.cancelVideoZoomRamp()
            if let rampRate {
                device.ramp(toVideoZoomFactor: hardwareTarget, withRate: rampRate)
            } else {
                device.videoZoomFactor = hardwareTarget
            }
        }
        guard zoomApplied else { return }
        let digitalZoom = max(1.0, requested / hardwareTarget)
        self.applyDigitalZoom(digitalZoom, position: position)
        self.publishZoom(device: device)
        let now = CACurrentMediaTime()
        if rampRate != nil || now - self.lastZoomLogTimestamp >= 0.25 {
            self.lastZoomLogTimestamp = now
            self.log?("zoom: device=\(device.deviceType.rawValue) pos=\(device.position.rawValue) requested=\(scale) hardware=\(device.videoZoomFactor) target=\(hardwareTarget) digital=\(digitalZoom)")
        }
    }

    private func zoomBaseFactor(for device: AVCaptureDevice) -> CGFloat {
        if device.position == .front {
            return self.frontNormalZoomFactor
        }
        if let capture = self.backLensCaptures.first(where: { $0.device === device }) {
            return 1.0 / capture.level
        }
        return roundVideoNeutralZoomFactor(for: device)
    }

    private func publishZoom(device: AVCaptureDevice) {
        guard self.activeDevice === device else { return }
        let digitalZoom = device.position == .front ? self.frontDigitalZoom.with { $0 } : self.backDigitalZoom.with { $0 }
        let hardwareZoom = device.videoZoomFactor * CGFloat(digitalZoom)
        self.currentZoom = device.position == .back && self.backLensCaptures.isEmpty
            ? roundVideoRearZoomFactor(hardwareZoom, device: device, toHardware: false)
            : hardwareZoom / self.zoomBaseFactor(for: device)
        self.zoomByPosition[self.positionValue.with { $0 }] = self.currentZoom
        self.zoomStatePromise.set(CameraZoomState(levels: self.zoomLevels, maxZoom: self.currentMaxZoom, currentZoom: self.currentZoom))
    }

    func startRecording(captureMode: CameraCaptureMode) -> Signal<CameraRecordingData, CameraRecordingError> {
        return self.startRecording()
    }

    func beginExposureTargetBiasChange() {
    }

    func setExposureTargetBias(_ bias: CGFloat) {
    }

    func endExposureTargetBiasChange() {
    }

    func setCaptureOrientation(_ orientation: CameraVideoOrientation?) {
    }

    func takePhoto() -> Signal<PhotoCaptureResult, NoError> {
        return .complete()
    }

    func startRecording() -> Signal<CameraRecordingData, CameraRecordingError> {
        guard self.configuration.isRoundVideo else {
            return .complete()
        }
        if case let .failed(error) = self.captureInitializationStatus.with({ $0 }) {
            return .fail(error)
        }

        var wasActive = false
        let _ = self.recordingActive.modify { current in
            wasActive = current
            return true
        }
        guard !wasActive else {
            return .complete()
        }
        let _ = self.recordingStopRequested.modify { _ in false }

        let outputUrl = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        let orientation: AVCaptureVideoOrientation
        if cameraRecordsRoundVideoInPreviewOrientation {
            orientation = self.previewView?.captureOrientation ?? .portrait
        } else {
            orientation = .portrait
        }
        let _ = self.recordingDuration.modify { _ in 0.0 }
        self.transitionImagePromise.set(nil)

        return Signal { [weak self] subscriber in
            guard let self else {
                subscriber.putCompletion()
                return EmptyDisposable
            }

            let subscriberActive = Atomic<Bool>(value: true)
            let recordingPrepared = Atomic<Bool>(value: false)
            let beginRecording: (RoundVideoDecorationResources?) -> Void = { [weak self] decorationResources in
                guard let self else {
                    return
                }
                self.mediaQueue.async { [weak self] in
                    guard let self else {
                        return
                    }
                    guard subscriberActive.with({ $0 }), self.recordingActive.with({ $0 }) else {
                        let _ = self.recordingActive.modify { _ in false }
                        let _ = self.recordingStopRequested.modify { _ in false }
                        return
                    }
                    if case let .failed(error) = self.captureInitializationStatus.with({ $0 }) {
                        let _ = self.recordingActive.modify { _ in false }
                        let _ = self.recordingStopRequested.modify { _ in false }
                        if subscriberActive.swap(false) {
                            subscriber.putError(error)
                        }
                        return
                    }

                    let processor: RoundVideoFrameProcessor
                    if let current = self.frameProcessor {
                        processor = current
                    } else if let decorationResources, let current = RoundVideoFrameProcessor(mediaQueue: self.mediaQueue, decorationResources: decorationResources, mode: self.roundVideoMode) {
                        self.frameProcessor = current
                        processor = current
                    } else {
                        guard let current = RoundVideoFrameProcessor(mediaQueue: self.mediaQueue, decorationResources: nil, mode: self.roundVideoMode) else {
                            let _ = self.recordingActive.modify { _ in false }
                            let _ = self.recordingStopRequested.modify { _ in false }
                            if subscriberActive.swap(false) {
                                subscriber.putError(.videoRecorderInitializationError)
                            }
                            return
                        }
                        self.frameProcessor = current
                        processor = current
                    }

                    self.recordingOrientation = orientation
                    let recPos = self.useMultiCam ? self.positionValue.with { $0 } : self.singleMediaPosition
                    self.log?("startRecording: positionValue=\(recPos.rawValue) singleMediaPosition=\(self.singleMediaPosition.rawValue)")
                    let recorder = VideoRecorder(
                        mediaQueue: self.mediaQueue,
                        processor: processor,
                        url: outputUrl,
                        hasAudio: self.configuration.audio,
                        initialPosition: recPos,
                        mode: self.roundVideoMode,
                        usesMultiCam: self.useMultiCam,
                        log: self.log,
                        durationUpdated: { [weak self] duration in
                            guard let self else {
                                return
                            }
                            let _ = self.recordingDuration.modify { _ in duration }
                        },
                        transitionImageUpdated: { [weak self] image in
                            self?.transitionImagePromise.set(image)
                        },
                        runtimeFailure: { error in
                            let wasActive = subscriberActive.swap(false)
                            if wasActive {
                                subscriber.putError(error)
                            }
                        },
                        completion: { [weak self] result in
                            guard let self else {
                                return
                            }
                            self.recorder = nil
                            let _ = self.recordingActive.modify { _ in false }
                            let _ = self.recordingStopRequested.modify { _ in false }
                            switch result {
                            case let .success(url, thumbnail, duration, positionChangeTimestamps):
                                self.recordingCompletionPipe.putNext(.finished(
                                    main: VideoCaptureResult.Result(
                                        path: url.path,
                                        thumbnail: thumbnail ?? UIImage(),
                                        isMirrored: false,
                                        dimensions: CGSize(width: RoundVideoFrameProcessor.outputWidth, height: RoundVideoFrameProcessor.outputHeight)
                                    ),
                                    additional: nil,
                                    duration: duration,
                                    positionChangeTimestamps: positionChangeTimestamps.map { ($0.0 == .front, $0.1) },
                                    captureTimestamp: CACurrentMediaTime()
                                ))
                            case .failed:
                                self.recordingCompletionPipe.putNext(.failed)
                            }
                        }
                    )
                    self.recorder = recorder
                    let _ = recordingPrepared.modify { _ in true }
                    if self.recordingStopRequested.with({ $0 }) {
                        recorder.stop()
                    }
                }
            }

            RoundVideoDecorationProvider.shared.prepare(completion: beginRecording)

            let timer = SwiftSignalKit.Timer(timeout: 0.09, repeat: true, completion: { [weak self] in
                guard let self, subscriberActive.with({ $0 }), recordingPrepared.with({ $0 }) else {
                    return
                }
                subscriber.putNext(CameraRecordingData(
                    duration: self.recordingDuration.with { $0 },
                    filePath: outputUrl.path
                ))
            }, queue: Queue.mainQueue())
            timer.start()

            return ActionDisposable {
                let _ = subscriberActive.modify { _ in false }
                timer.invalidate()
            }
        }
    }

    func stopRecording() -> Signal<VideoCaptureResult, NoError> {
        guard self.recordingActive.with({ $0 }) else {
            return .complete()
        }
        let _ = self.recordingStopRequested.modify { _ in true }
        self.mediaQueue.async { [weak self] in
            self?.recorder?.stop()
        }
        return self.recordingCompletionPipe.signal()
        |> take(1)
    }

    func focus(at point: CGPoint, autoFocus: Bool) {
        self.sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else {
                return
            }
            self?.withLockedDevice(device) { device in
                let focusMode: AVCaptureDevice.FocusMode = autoFocus ? .continuousAutoFocus : .autoFocus
                let exposureMode: AVCaptureDevice.ExposureMode = autoFocus ? .continuousAutoExposure : .autoExpose
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(focusMode) {
                    device.focusPointOfInterest = point
                    device.focusMode = focusMode
                }
                if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(exposureMode) {
                    device.exposurePointOfInterest = point
                    device.exposureMode = exposureMode
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
            }
        }
    }

    func setFps(_ fps: Double) {
        guard fps.isFinite, fps > 0 else { return }
        self.sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.isInvalidated else {
                return
            }
            let targetFps = min(fps, roundVideoCaptureFrameRate)
            let previousZoom = self.currentZoom
            var formatChanged = false
            self.session.beginConfiguration()
            if self.useMultiCam {
                if let backDevice = self.backDevice, let backVideoInput = self.backVideoInput {
                    self.configureFrameRate(fps, device: backDevice, input: backVideoInput)
                }
                if let frontDevice = self.frontDevice, let frontVideoInput = self.frontVideoInput {
                    self.configureFrameRate(fps, device: frontDevice, input: frontVideoInput)
                }
            } else if let device = self.activeDevice, let input = self.singleVideoInput {
                let supportedFps = roundVideoFrameDuration(targetFps, format: device.activeFormat).map { 1.0 / $0.seconds } ?? 0.0
                if supportedFps < targetFps - 0.1,
                   let format = roundVideoCaptureFormat(for: device, requiresMultiCam: false, mode: self.roundVideoMode, targetFps: targetFps, log: self.log),
                   format != device.activeFormat {
                    formatChanged = self.applyCaptureFormat(format, device: device, zoomFactor: device.videoZoomFactor)
                }
                self.configureFrameRate(targetFps, device: device, input: input)
            }
            self.session.commitConfiguration()
            if formatChanged, let device = self.activeDevice, let input = self.singleVideoInput {
                self.configureVideoStabilization()
                self.configureFrameRate(targetFps, device: device, input: input, updateInputOverride: false)
                if device.position == .back { self.updateBackLensCaptures(device: device) }
                self.updateZoomLimits(for: device)
                self.applyZoomScale(previousZoom, canSwitchBackLens: false)
            }
            self.logCaptureState(reason: "power/frame rate changed formatChanged=\(formatChanged)")
        }
    }

    @objc private func powerStateDidChange() {
        self.setFps(roundVideoCaptureFrameRate)
    }

    func setFlashMode(_ flashMode: Camera.FlashMode) {
        self.flashModePromise.set(flashMode)
    }

    func setZoomLevel(_ zoomLevel: CGFloat) {
        self.setZoomScale(1.0 + zoomLevel)
    }

    func setZoomDelta(_ zoomDelta: CGFloat) {
        self.sessionQueue.async { [weak self] in
            guard let self else {
                return
            }
            self.applyZoomScale(self.currentZoom * zoomDelta, canSwitchBackLens: false)
        }
    }

    func rampZoom(_ zoomLevel: CGFloat, rate: CGFloat) {
        guard rate.isFinite, rate > 0 else { return }
        self.sessionQueue.async { [weak self] in
            self?.applyZoomScale(zoomLevel, rampRate: Float(rate))
        }
    }

    func setTorchActive(_ active: Bool) {
        self.sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice else {
                return
            }
            var effectiveActive = false
            self.withLockedDevice(device) { device in
                let mode: AVCaptureDevice.TorchMode = active ? .on : .off
                if device.isTorchModeSupported(mode) {
                    device.torchMode = mode
                    effectiveActive = active
                }
            }
            self.isFlashActivePromise.set(effectiveActive)
        }
    }

    var hasTorch: Signal<Bool, NoError> {
        return self.hasTorchPromise.get()
    }

    var isFlashActive: Signal<Bool, NoError> {
        return self.isFlashActivePromise.get()
    }

    var flashMode: Signal<Camera.FlashMode, NoError> {
        return self.flashModePromise.get()
    }

    var zoomState: Signal<CameraZoomState, NoError> {
        return self.zoomStatePromise.get()
    }

    func setMainVideoOutput(_ output: CameraVideoOutput?) {
        self.mediaQueue.async { [weak self] in
            self?.mainVideoOutput = output
        }
    }

    func setAdditionalVideoOutput(_ output: CameraVideoOutput?) {
        self.mediaQueue.async { [weak self] in
            self?.additionalVideoOutput = output
        }
    }

    func attachSimplePreviewView(_ view: CameraSimplePreviewView) {
    }

    var detectedCodes: Signal<[CameraCode], NoError> {
        return .never()
    }

    var audioLevel: Signal<Float, NoError> {
        return .never()
    }

    var transitionImage: Signal<UIImage?, NoError> {
        return self.transitionImagePromise.get()
    }

    var modeChange: Signal<Camera.ModeChange, NoError> {
        return self.modeChangePromise.get()
    }

    private var activeDevice: AVCaptureDevice? {
        if self.positionValue.with({ $0 }) == .front {
            return self.frontDevice
        } else {
            return self.backDevice
        }
    }

    private func configureSession() {
        dispatchPrecondition(condition: .onQueue(self.sessionQueue))
        guard !self.isConfigured, !self.isInvalidated else {
            return
        }

        self.session.beginConfiguration()
        self.session.sessionPreset = .inputPriority
        var videoConfigured: Bool
        if self.useMultiCam {
            videoConfigured = self.configureMultiCamVideo()
        } else {
            videoConfigured = self.configureSingleCameraVideo(position: self.positionValue.with { $0 }, addOutput: true)
        }
        let audioConfigured = !self.configuration.audio || self.configureAudio()
        if !audioConfigured {
            self.log?("audio input not configured: \(CameraAudioRoute.current.description)")
        }
        self.session.commitConfiguration()
        self.configureVideoStabilization()
        if videoConfigured && !self.useMultiCam, let input = self.singleVideoInput {
            videoConfigured = self.configureFrameRate(roundVideoCaptureFrameRate, device: input.device, input: input, updateInputOverride: false)
            let inputIdentity = ObjectIdentifier(input)
            self.mediaQueue.async { [weak self] in
                self?.singleMediaInputIdentity = inputIdentity
            }
        }
        if videoConfigured && self.useMultiCam {
            videoConfigured = self.configureSupportedMultiCamCosts()
        }
        self.isConfigured = videoConfigured && audioConfigured
        let initializationStatus: CaptureInitializationStatus
        if !videoConfigured {
            initializationStatus = .failed(.videoRecorderInitializationError)
        } else if !audioConfigured {
            initializationStatus = .failed(.audioInitializationError)
        } else {
            initializationStatus = .ready
        }
        let _ = self.captureInitializationStatus.modify { _ in initializationStatus }
        self.log?("configureSession: videoConfigured=\(videoConfigured) posValue=\(self.positionValue.with { $0 }.rawValue) activeDevicePos=\(self.activeDevice?.position.rawValue ?? -1) initStatus=\(String(describing: initializationStatus))")
        if !self.isConfigured {
            self.tearDownSession()
            if case let .failed(error) = initializationStatus {
                self.mediaQueue.async { [weak self] in
                    self?.recorder?.failInitialization(error)
                }
            }
        }
        if let activeDevice = self.activeDevice {
            self.updateZoomLimits(for: activeDevice)
            self.applyZoomScale(self.initialZoom)
        }
        self.updateActiveDeviceState()
        self.logCaptureState(reason: "configured")
        DispatchQueue.main.async { [weak self] in
            self?.previewView?.updateOrientation()
            self?.secondaryPreviewView?.updateOrientation()
        }
    }

    private func configureSingleCameraVideo(position: Camera.Position, addOutput: Bool) -> Bool {
        let types: [AVCaptureDevice.DeviceType] = position == .front ? [.builtInWideAngleCamera, .builtInTrueDepthCamera] : [.builtInWideAngleCamera]
        let devices = position == .back ? roundVideoRearCameraDevices()
            : AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: position).devices
        let targetFps = roundVideoCaptureFrameRate
        let captures = devices.enumerated().compactMap { index, device -> (index: Int, device: AVCaptureDevice, format: AVCaptureDevice.Format, fps: Double)? in
            guard let format = roundVideoCaptureFormat(for: device, requiresMultiCam: false, mode: self.roundVideoMode, targetFps: targetFps, log: self.log),
                  let duration = roundVideoFrameDuration(targetFps, format: format) else { return nil }
            return (index, device, format, 1.0 / duration.seconds)
        }.sorted { lhs, rhs in
            // Use the same lens priority as the picker. A faster dual-wide
            // format must not replace a triple camera with a telephoto lens.
            if position == .front {
                if lhs.fps != rhs.fps { return lhs.fps > rhs.fps }
                if lhs.format.videoFieldOfView != rhs.format.videoFieldOfView {
                    return lhs.format.videoFieldOfView > rhs.format.videoFieldOfView
                }
            }
            return lhs.index < rhs.index
        }
        for capture in captures {
            let device = capture.device
            let format = capture.format
            guard let input = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(input) else {
                self.log?("configureSingleCameraVideo: unavailable device=\(device.deviceType.rawValue) pos=\(position.rawValue)")
                continue
            }
            self.session.addInput(input)
            guard self.applyCaptureFormat(format, device: device),
                  self.configureFrameRate(targetFps, device: device, input: input) else {
                self.session.removeInput(input)
                continue
            }
            if addOutput {
                guard let output = self.makeVideoOutput(), self.session.canAddOutput(output) else {
                    self.session.removeInput(input)
                    return false
                }
                self.session.addOutput(output)
                self.primaryVideoOutput = output
            }
            self.singleVideoInput = input
            if position == .front {
                self.frontDevice = device
            } else {
                self.backDevice = device
                self.updateBackLensCaptures(device: device)
            }
            self.log?("configureSingleCameraVideo: requested=\(position.rawValue) input=\(input.device.uniqueID) activeDevice.position=\(device.position.rawValue) virtual=\(!device.constituentDevices.isEmpty)")
            return true
        }
        return false
    }

    private func updateBackLensCaptures(device: AVCaptureDevice) {
        self.backLensCaptures = []
        guard device.constituentDevices.isEmpty else { return }
        let devices = roundVideoRearCameraDevices()
        guard let wide = devices.first(where: { $0.deviceType == .builtInWideAngleCamera }),
              let wideFormat = roundVideoCaptureFormat(for: wide, requiresMultiCam: false, mode: self.roundVideoMode) else { return }
        self.backLensCaptures = devices.filter { $0.constituentDevices.isEmpty }.compactMap { lens in
            guard let format = roundVideoCaptureFormat(for: lens, requiresMultiCam: false, mode: self.roundVideoMode) else { return nil }
            return (level: roundVideoPhysicalLensLevel(for: format, wideFormat: wideFormat), device: lens)
        }.sorted { $0.level < $1.level }
    }

    private func configureMultiCamVideo() -> Bool {
        guard #available(iOS 13.0, *),
              let multiCamSession = self.session as? AVCaptureMultiCamSession,
              let backDevice = self.makeVideoDevice(position: .back),
              let frontDevice = self.makeVideoDevice(position: .front) else {
            return false
        }
        guard self.configureCaptureFormat(device: backDevice), self.configureCaptureFormat(device: frontDevice) else {
            return false
        }

        guard let backInput = try? AVCaptureDeviceInput(device: backDevice),
              let frontInput = try? AVCaptureDeviceInput(device: frontDevice),
              multiCamSession.canAddInput(backInput),
              multiCamSession.canAddInput(frontInput),
              let backOutput = self.makeVideoOutput(),
              let frontOutput = self.makeVideoOutput(),
              multiCamSession.canAddOutput(backOutput),
              multiCamSession.canAddOutput(frontOutput) else {
            return false
        }

        multiCamSession.addInputWithNoConnections(backInput)
        multiCamSession.addInputWithNoConnections(frontInput)
        self.configureFrameRate(roundVideoCaptureFrameRate, device: backDevice, input: backInput)
        self.configureFrameRate(roundVideoCaptureFrameRate, device: frontDevice, input: frontInput)
        multiCamSession.addOutputWithNoConnections(backOutput)
        multiCamSession.addOutputWithNoConnections(frontOutput)

        guard self.connectVideo(
            input: backInput,
            output: backOutput,
            previewView: self.previewView,
            mirrored: false
        ), self.connectVideo(
            input: frontInput,
            output: frontOutput,
            previewView: self.secondaryPreviewView,
            mirrored: true
        ) else {
            return false
        }

        self.backDevice = backDevice
        self.frontDevice = frontDevice
        self.backVideoInput = backInput
        self.frontVideoInput = frontInput
        self.primaryVideoOutput = backOutput
        self.secondaryVideoOutput = frontOutput
        let _ = self.secondaryVideoOutputIdentity.modify { _ in ObjectIdentifier(frontOutput) }
        return true
    }

    @available(iOS 13.0, *)
    private func connectVideo(
        input: AVCaptureDeviceInput,
        output: AVCaptureVideoDataOutput,
        previewView: CameraPreviewView?,
        mirrored: Bool
    ) -> Bool {
        let videoPorts = input.ports.filter { $0.mediaType == .video }
        guard !videoPorts.isEmpty else {
            return false
        }

        let outputConnection = AVCaptureConnection(inputPorts: videoPorts, output: output)
        outputConnection.automaticallyAdjustsVideoMirroring = false
        if outputConnection.isVideoMirroringSupported {
            outputConnection.isVideoMirrored = false
        }
        guard self.session.canAddConnection(outputConnection) else {
            return false
        }
        self.session.addConnection(outputConnection)

        if let previewView, let port = videoPorts.first {
            let previewConnection = AVCaptureConnection(inputPort: port, videoPreviewLayer: previewView.videoPreviewLayer)
            previewConnection.automaticallyAdjustsVideoMirroring = false
            if previewConnection.isVideoMirroringSupported {
                previewConnection.isVideoMirrored = mirrored
            }
            guard self.session.canAddConnection(previewConnection) else {
                return false
            }
            self.session.addConnection(previewConnection)
        }
        return true
    }

    private func configureAudio() -> Bool {
        guard let audioDevice = AVCaptureDevice.default(for: .audio) else {
            self.log?("audio input: no audio capture device")
            return false
        }
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: audioDevice)
        } catch {
            let nsError = error as NSError
            self.log?("audio input: not opened (\(nsError.domain) \(nsError.code))")
            return false
        }
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: self.mediaQueue)

        if self.useMultiCam, #available(iOS 13.0, *), let multiCamSession = self.session as? AVCaptureMultiCamSession {
            guard multiCamSession.canAddInput(input), multiCamSession.canAddOutput(output) else {
                self.log?("audio input: not added (canAddInput \(multiCamSession.canAddInput(input)), canAddOutput \(multiCamSession.canAddOutput(output)))")
                return false
            }
            multiCamSession.addInputWithNoConnections(input)
            multiCamSession.addOutputWithNoConnections(output)
            let audioPorts = input.ports.filter { $0.mediaType == .audio }
            guard !audioPorts.isEmpty else {
                self.log?("audio input: no audio ports")
                return false
            }
            let connection = AVCaptureConnection(inputPorts: audioPorts, output: output)
            guard multiCamSession.canAddConnection(connection) else {
                self.log?("audio input: not connected (\(audioPorts.count) audio ports)")
                return false
            }
            multiCamSession.addConnection(connection)
        } else {
            guard self.session.canAddInput(input), self.session.canAddOutput(output) else {
                self.log?("audio input: not added (canAddInput \(self.session.canAddInput(input)), canAddOutput \(self.session.canAddOutput(output)))")
                return false
            }
            self.session.addInput(input)
            self.session.addOutput(output)
        }

        self.audioInput = input
        self.audioOutput = output
        let _ = self.audioOutputIdentity.modify { _ in ObjectIdentifier(output) }
        return true
    }

    private func makeVideoOutput() -> AVCaptureVideoDataOutput? {
        let output = AVCaptureVideoDataOutput()
        let formats = output.availableVideoPixelFormatTypes
        let pixelFormat: OSType
        if formats.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        } else if formats.contains(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        } else {
            return nil
        }
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: self.mediaQueue)
        return output
    }

    private func makeVideoDevice(position: Camera.Position) -> AVCaptureDevice? {
        if position == .back && !self.useMultiCam {
            return roundVideoRearCameraDevices().first
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: position).devices.first
    }

    private func configureCaptureFormat(device: AVCaptureDevice) -> Bool {
        guard let selectedFormat = roundVideoCaptureFormat(for: device, requiresMultiCam: self.useMultiCam, mode: self.roundVideoMode, log: self.log) else {
            return false
        }
        return self.applyCaptureFormat(selectedFormat, device: device)
    }

    private func applyCaptureFormat(_ format: AVCaptureDevice.Format, device: AVCaptureDevice, zoomFactor: CGFloat? = nil) -> Bool {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = format
            if device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = roundVideoCaptureFrameRate <= 30.0
            }
            if roundVideoCaptureFrameRate > 30.0 || device.position == .front {
                if device.automaticallyAdjustsVideoHDREnabled {
                    device.automaticallyAdjustsVideoHDREnabled = false
                }
                if device.isVideoHDREnabled {
                    device.isVideoHDREnabled = false
                }
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.position == .back {
                device.videoZoomFactor = self.clampedZoom(zoomFactor ?? roundVideoNeutralZoomFactor(for: device), device: device)
            }
            return true
        } catch {
            return false
        }
    }

    private func configureSupportedMultiCamCosts() -> Bool {
        dispatchPrecondition(condition: .onQueue(self.sessionQueue))
        guard #available(iOS 13.0, *), let session = self.session as? AVCaptureMultiCamSession,
              let backDevice = self.backDevice, let frontDevice = self.frontDevice,
              let backInput = self.backVideoInput, let frontInput = self.frontVideoInput else {
            return false
        }

        let initialProfile: RoundVideoCaptureProfile = self.roundVideoMode == .vga ? .vga : .high
        for maximumProfile in RoundVideoCaptureProfile.allCases where maximumProfile.rawValue >= initialProfile.rawValue {
            if maximumProfile != initialProfile {
                guard let backFormat = roundVideoCaptureFormat(for: backDevice, requiresMultiCam: true, mode: self.roundVideoMode, maximumProfile: maximumProfile),
                      let frontFormat = roundVideoCaptureFormat(for: frontDevice, requiresMultiCam: true, mode: self.roundVideoMode, maximumProfile: maximumProfile) else {
                    continue
                }
                session.beginConfiguration()
                let backConfigured = self.applyCaptureFormat(backFormat, device: backDevice)
                let frontConfigured = self.applyCaptureFormat(frontFormat, device: frontDevice)
                self.configureFrameRate(roundVideoCaptureFrameRate, device: backDevice, input: backInput)
                self.configureFrameRate(roundVideoCaptureFrameRate, device: frontDevice, input: frontInput)
                session.commitConfiguration()
                guard backConfigured && frontConfigured else {
                    return false
                }
                self.configureVideoStabilization()
            }
            self.logCaptureState(reason: "MultiCam budget")
            if roundVideoCaptureCostsAreSupported(hardwareCost: session.hardwareCost, systemPressureCost: session.systemPressureCost) {
                return true
            }
        }
        return false
    }

    @discardableResult
    private func configureFrameRate(_ fps: Double, device: AVCaptureDevice, input: AVCaptureDeviceInput, updateInputOverride: Bool = true) -> Bool {
        guard let duration = roundVideoFrameDuration(fps, format: device.activeFormat) else {
            return false
        }
        let configured = self.withLockedDevice(device) { device in
            if #available(iOS 18.0, *), device.activeFormat.isAutoVideoFrameRateSupported, device.isAutoVideoFrameRateEnabled {
                device.isAutoVideoFrameRateEnabled = false
            }
            if CMTimeCompare(duration, device.activeVideoMaxFrameDuration) > 0 {
                device.activeVideoMaxFrameDuration = duration
                device.activeVideoMinFrameDuration = duration
            } else {
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
        }
        guard configured else { return false }
        if updateInputOverride && CMTimeCompare(input.videoMinFrameDurationOverride, duration) != 0 {
            input.videoMinFrameDurationOverride = duration
        }
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let ranges = device.activeFormat.videoSupportedFrameRateRanges.map { "\($0.minFrameRate)-\($0.maxFrameRate)" }.joined(separator: ",")
        let actualDuration = device.activeVideoMinFrameDuration.seconds
        let actualFps = actualDuration > 0 ? 1.0 / actualDuration : 0.0
        let fpsMsg = "configureFrameRate: pos=\(device.position.rawValue) dims=\(dims.width)x\(dims.height) targetFps=\(fps) selectedFps=\(1.0 / duration.seconds) effectiveFps=\(actualFps) ranges=[\(ranges)]"
        os_log("%{public}@", log: cameraCaptureLog, type: .info, fpsMsg)
        self.log?(fpsMsg)
        return true
    }

    private func configureVideoStabilization() {
        dispatchPrecondition(condition: .onQueue(self.sessionQueue))
        self.stabilizationObservers.removeAll()
        for (output, device) in [
            (self.primaryVideoOutput, self.useMultiCam ? self.backDevice : self.activeDevice),
            (self.secondaryVideoOutput, self.frontDevice)
        ] {
            guard let connection = output?.connection(with: .video), let device else {
                continue
            }
            let supportsStandard = device.position == .back && connection.isVideoStabilizationSupported && device.activeFormat.isVideoStabilizationModeSupported(.standard)
            connection.preferredVideoStabilizationMode = supportsStandard ? .standard : .off
            self.stabilizationObservers.append(connection.observe(\.activeVideoStabilizationMode, options: [.new]) { [weak self, weak connection] _, _ in
                self?.sessionQueue.async { [weak self, weak connection] in
                    guard let self, let connection,
                          connection === self.primaryVideoOutput?.connection(with: .video) || connection === self.secondaryVideoOutput?.connection(with: .video) else {
                        return
                    }
                    self.logCaptureState(reason: "stabilization changed")
                }
            })
        }
    }

    private func logCaptureState(reason: String) {
        dispatchPrecondition(condition: .onQueue(self.sessionQueue))
        let videoInputs = self.session.inputs.compactMap { input -> String? in
            guard let input = input as? AVCaptureDeviceInput, input.device.hasMediaType(.video) else { return nil }
            return "\(input.device.uniqueID):\(input.device.position.rawValue)"
        }
        self.log?("\(reason): sessionVideoInputs=\(videoInputs) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled)")
        for (output, device, preview) in [
            (self.primaryVideoOutput, self.useMultiCam ? self.backDevice : self.activeDevice, self.previewView),
            (self.secondaryVideoOutput, self.frontDevice, self.secondaryPreviewView)
        ] {
            guard let connection = output?.connection(with: .video), let device else {
                continue
            }
            let format = device.activeFormat
            let maxFormatFps = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0.0
            let minDuration = device.activeVideoMinFrameDuration.seconds
            let effectiveFps = minDuration > 0.0 ? (1.0 / minDuration) : 0.0
            let previewMode = preview?.videoPreviewLayer.connection?.activeVideoStabilizationMode.rawValue ?? -1
            let centerStage = AVCaptureDevice.isCenterStageEnabled
            let portrait = AVCaptureDevice.isPortraitEffectEnabled
            let previewSharesSession = preview?.videoPreviewLayer.session === self.session
            let capturePort = connection.inputPorts.first(where: { $0.mediaType == .video })
            let capturePortPosition = capturePort?.sourceDevicePosition.rawValue ?? -1
            let outputMatchesInput = self.useMultiCam || (capturePort != nil && capturePort?.input === self.singleVideoInput)
            let message = "\(reason): mode=\(self.roundVideoMode.rawValue), position=\(device.position.rawValue), deviceType=\(device.deviceType.rawValue), capturePortPosition=\(capturePortPosition), previewSharesSession=\(previewSharesSession), outputMatchesInput=\(outputMatchesInput), format=\(format), maxFormatFps=\(maxFormatFps), effectiveFps=\(effectiveFps), frameDuration=\(minDuration), standardSupported=\(format.isVideoStabilizationModeSupported(.standard)), requested=\(connection.preferredVideoStabilizationMode.rawValue), active=\(connection.activeVideoStabilizationMode.rawValue), previewActive=\(previewMode), zoom=\(device.videoZoomFactor), upscaleThreshold=\(format.videoZoomFactorUpscaleThreshold), hdr=\(device.isVideoHDREnabled), centerStage=\(centerStage), portrait=\(portrait)"
            os_log("%{public}@", log: cameraCaptureLog, type: .info, message)
            self.log?(message)
        }
        if #available(iOS 13.0, *), let session = self.session as? AVCaptureMultiCamSession {
            let message = "\(reason): hardwareCost=\(session.hardwareCost), systemPressureCost=\(session.systemPressureCost)"
            os_log("%{public}@", log: cameraCaptureLog, type: .info, message)
            self.log?(message)
        }
    }

    private func switchSingleCamera(to position: Camera.Position, generation: Int) {
        dispatchPrecondition(condition: .onQueue(self.sessionQueue))
        guard let previousInput = self.singleVideoInput else { return }
        let previousPosition = self.positionValue.with { $0 }
        self.zoomObservation = nil
        self.session.beginConfiguration()
        self.session.removeInput(previousInput)
        self.singleVideoInput = nil
        let configured = self.configureSingleCameraVideo(position: position, addOutput: false)
        if !configured {
            guard self.session.canAddInput(previousInput) else {
                self.session.commitConfiguration()
                self.failVideoConfiguration()
                return
            }
            self.session.addInput(previousInput)
            self.singleVideoInput = previousInput
            self.configureFrameRate(roundVideoCaptureFrameRate, device: previousInput.device, input: previousInput)
        }
        self.session.commitConfiguration()
        if configured {
            let _ = self.positionValue.swap(position)
        }
        self.configureVideoStabilization()
        let committedPosition = self.positionValue.with { $0 }
        if let device = self.activeDevice, let input = self.singleVideoInput {
            self.configureFrameRate(roundVideoCaptureFrameRate, device: device, input: input, updateInputOverride: false)
            self.updateZoomLimits(for: device)
            let zoom = configured && committedPosition == .front ? 1.0 : (self.zoomByPosition[committedPosition] ?? 1.0)
            self.applyZoomScale(zoom)
        }
        let committedInputIdentity = self.singleVideoInput.map { ObjectIdentifier($0) }
        self.mediaQueue.async { [weak self] in
            guard let self else { return }
            if !configured {
                self.recorder?.beginSingleCameraSwitch(generation: generation, from: position, to: previousPosition)
            }
            self.recorder?.beginPositionChange(to: committedPosition)
            self.recorder?.noteSingleCameraSwitchCommitted(generation: generation)
            self.singleMediaPosition = committedPosition
            self.singleMediaInputIdentity = committedInputIdentity
            self.singleFramesEnabled = true
            self.awaitsPositionFrame = configured
            if !configured { self.modeChangePromise.set(.none) }
            self.deliveredFrameCount = 0
            self.deliveredFpsWindowStart = 0
        }
        self.positionPromise.set(committedPosition)
        self.updateActiveDeviceState()
        self.logCaptureState(reason: "camera switched requested=\(position.rawValue) committed=\(committedPosition.rawValue) success=\(configured)")
        DispatchQueue.main.async { [weak self] in
            self?.previewView?.updateOrientation()
        }
    }

    private func failVideoConfiguration() {
        self.log?("camera switch failed: unable to attach either video input")
        let _ = self.captureInitializationStatus.swap(.failed(.videoRecorderInitializationError))
        self.wantsRunning = false
        if self.session.isRunning { self.session.stopRunning() }
        self.tearDownSession()
        self.modeChangePromise.set(.none)
        self.mediaQueue.async { [weak self] in
            self?.singleFramesEnabled = false
            self?.awaitsPositionFrame = false
            self?.recorder?.failInitialization(.videoRecorderInitializationError)
        }
    }

    private func updateActiveDeviceState() {
        guard let device = self.activeDevice else {
            self.hasTorchPromise.set(false)
            self.isFlashActivePromise.set(false)
            return
        }
        self.hasTorchPromise.set(device.hasTorch && device.isTorchAvailable)
        self.isFlashActivePromise.set(device.torchMode == .on)
    }

    private func switchBackLens(to device: AVCaptureDevice, zoomFactor: CGFloat) {
        dispatchPrecondition(condition: .onQueue(self.sessionQueue))
        guard let existing = self.singleVideoInput,
              let format = roundVideoCaptureFormat(for: device, requiresMultiCam: false, mode: self.roundVideoMode, log: self.log),
              let newInput = try? AVCaptureDeviceInput(device: device) else {
            return
        }
        self.session.beginConfiguration()
        self.session.removeInput(existing)
        if self.session.canAddInput(newInput) {
            self.session.addInput(newInput)
            if self.applyCaptureFormat(format, device: device, zoomFactor: zoomFactor) {
                self.configureFrameRate(roundVideoCaptureFrameRate, device: device, input: newInput)
                self.singleVideoInput = newInput
                self.backDevice = device
            } else {
                self.session.removeInput(newInput)
            }
        }
        if self.singleVideoInput === existing {
            guard self.session.canAddInput(existing) else {
                self.session.commitConfiguration()
                self.failVideoConfiguration()
                return
            }
            self.session.addInput(existing)
            self.configureFrameRate(roundVideoCaptureFrameRate, device: existing.device, input: existing)
        }
        self.session.commitConfiguration()
        let committedInputIdentity = self.singleVideoInput.map { ObjectIdentifier($0) }
        self.mediaQueue.async { [weak self] in
            self?.singleMediaInputIdentity = committedInputIdentity
        }
        self.configureVideoStabilization()
        if let activeDevice = self.activeDevice {
            self.updateZoomLimits(for: activeDevice)
        }
        self.updateActiveDeviceState()
        self.logCaptureState(reason: "rear lens selection: requested=\(device.deviceType.rawValue) active=\(self.backDevice?.deviceType.rawValue ?? "none")")
        DispatchQueue.main.async { [weak self] in
            self?.previewView?.updateOrientation()
        }
    }

    private func applyDigitalZoom(_ zoom: CGFloat, position: Camera.Position) {
        let clamped = Float(max(1.0, zoom))
        if position == .front {
            let _ = self.frontDigitalZoom.swap(clamped)
        } else {
            let _ = self.backDigitalZoom.swap(clamped)
        }
        let scale = CGFloat(clamped)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.useMultiCam, let secondary = self.secondaryPreviewView, position == .front {
                secondary.setDigitalZoom(scale, for: self.session)
            } else if position == self.positionValue.with({ $0 }) {
                self.previewView?.setDigitalZoom(scale, for: self.session)
            }
        }
    }

    private func clampedZoom(_ value: CGFloat, device: AVCaptureDevice) -> CGFloat {
        let minimum = max(1.0, device.minAvailableVideoZoomFactor)
        let maximum = max(minimum, device.maxAvailableVideoZoomFactor)
        return min(maximum, max(minimum, value))
    }

    private func updateZoomLimits(for device: AVCaptureDevice) {
        if device.position == .front {
            self.frontNormalZoomFactor = self.normalFrontZoomFactor(for: device)
        }
        let baseFactor = self.zoomBaseFactor(for: device)
        var hwMax = device.position == .back && self.backLensCaptures.isEmpty
            ? roundVideoRearZoomFactor(device.maxAvailableVideoZoomFactor, device: device, toHardware: false)
            : device.maxAvailableVideoZoomFactor / baseFactor
        if device.position == .back, !self.backLensCaptures.isEmpty {
            hwMax = self.backLensCaptures.map { $0.device.maxAvailableVideoZoomFactor * $0.level }.max() ?? hwMax
        }
        self.currentMaxZoom = min(15.0, hwMax)
        var levels: [CGFloat]
        if device.position == .front {
            self.currentMaxZoom = min(3.0, hwMax)
            let minimum = device.minAvailableVideoZoomFactor / baseFactor
            levels = [minimum, 1.0, 2.0].filter { $0 >= minimum - 0.0001 && $0 <= self.currentMaxZoom + 0.0001 }
        } else if !self.backLensCaptures.isEmpty {
            levels = self.backLensCaptures.map(\.level)
        } else {
            levels = roundVideoRearLensLevels(device: device, availableDevices: [])
        }
        if device.position == .back {
            levels = levels.filter {
                (!self.backLensCaptures.isEmpty || $0 >= roundVideoRearZoomFactor(device.minAvailableVideoZoomFactor, device: device, toHardware: false) - 0.0001)
                    && $0 <= self.currentMaxZoom + 0.0001
            }
        }
        if levels.isEmpty { levels = [1.0] }
        self.zoomLevels = Array(Set(levels.map { Float($0) })).sorted()
        self.zoomObservation = device.observe(\.videoZoomFactor, options: [.new]) { [weak self, weak device] _, _ in
            self?.sessionQueue.async { [weak self, weak device] in
                guard let self, let device else { return }
                self.publishZoom(device: device)
            }
        }
        self.log?("updateZoomLimits: device=\(device.deviceType.rawValue) levels=\(self.zoomLevels) maxZoom=\(self.currentMaxZoom) base=\(baseFactor)")
    }

    private func normalFrontZoomFactor(for device: AVCaptureDevice) -> CGFloat {
        let wideField = CGFloat(device.activeFormat.videoFieldOfView)
        let targetFps = roundVideoCaptureFrameRate
        let normalFormat = device.formats.filter { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return isRoundVideoNV12Format(format)
                && min(dimensions.width, dimensions.height) >= 480
                && format.videoFieldOfView > 0.0
                && format.videoFieldOfView <= device.activeFormat.videoFieldOfView
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= targetFps && $0.maxFrameRate >= targetFps - 0.5 }
        }.min { lhs, rhs in
            let left = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let right = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            let leftDistance = abs(min(left.width, left.height) - 1080)
            let rightDistance = abs(min(right.width, right.height) - 1080)
            if leftDistance != rightDistance { return leftDistance < rightDistance }
            return lhs.videoFieldOfView < rhs.videoFieldOfView
        }
        guard wideField > 0.0, wideField < 180.0, let normalFormat else { return 1.0 }
        let normalField = CGFloat(normalFormat.videoFieldOfView)
        let factor = tan(wideField * .pi / 360.0) / tan(normalField * .pi / 360.0)
        guard factor.isFinite else { return 1.0 }
        return self.clampedZoom(max(1.0, factor), device: device)
    }

    @discardableResult
    private func withLockedDevice(_ device: AVCaptureDevice, _ update: (AVCaptureDevice) -> Void) -> Bool {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            update(device)
            return true
        } catch {
            let errMsg = "lockForConfiguration failed: pos=\(device.position.rawValue) err=\(error.localizedDescription)"
            os_log("%{public}@", log: cameraCaptureLog, type: .error, errMsg)
            self.log?(errMsg)
            return false
        }
    }

    private func tearDownSession() {
        dispatchPrecondition(condition: .onQueue(self.sessionQueue))
        self.stabilizationObservers.removeAll()
        self.primaryVideoOutput?.setSampleBufferDelegate(nil, queue: nil)
        self.secondaryVideoOutput?.setSampleBufferDelegate(nil, queue: nil)
        self.audioOutput?.setSampleBufferDelegate(nil, queue: nil)

        self.session.beginConfiguration()
        for output in self.session.outputs {
            self.session.removeOutput(output)
        }
        for input in self.session.inputs {
            self.session.removeInput(input)
        }
        self.session.commitConfiguration()

        self.primaryVideoOutput = nil
        self.secondaryVideoOutput = nil
        self.audioOutput = nil
        let _ = self.secondaryVideoOutputIdentity.modify { _ in nil }
        let _ = self.audioOutputIdentity.modify { _ in nil }
        self.singleVideoInput = nil
        self.backVideoInput = nil
        self.frontVideoInput = nil
        self.audioInput = nil
        self.backDevice = nil
        self.frontDevice = nil
        self.backLensCaptures = []
        self.zoomObservation = nil
        self.isConfigured = false
    }

    @objc private func sessionDidStartRunning(_ notification: Notification) {
        self.sessionQueue.async { [weak self] in
            self?.logCaptureState(reason: "started")
        }
    }

    @objc private func sessionRuntimeError(_ notification: Notification) {
        guard let errorValue = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError,
              AVError(_nsError: errorValue).code == .mediaServicesWereReset else {
            return
        }
        self.sessionQueue.async { [weak self] in
            guard let self, !self.isInvalidated else {
                return
            }
            let shouldRestart = self.wantsRunning
            let _ = self.captureInitializationStatus.modify { _ in .pending }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.tearDownSession()
            if shouldRestart {
                self.configureSession()
                if self.isConfigured {
                    self.session.startRunning()
                }
            }
        }
    }

    @objc private func sessionInterruptionEnded(_ notification: Notification) {
        self.sessionQueue.async { [weak self] in
            guard let self, self.wantsRunning, self.isConfigured, !self.isInvalidated, !self.session.isRunning else {
                return
            }
            self.session.startRunning()
        }
    }
}

extension CameraNeo: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        dispatchPrecondition(condition: .onQueue(self.mediaQueue))
        let position: Camera.Position
        if self.useMultiCam {
            position = self.secondaryVideoOutputIdentity.with({ $0 }) == ObjectIdentifier(output) ? .front : .back
        } else {
            position = self.singleMediaPosition
        }
        self.recorder?.noteDroppedVideoSampleBuffer(sampleBuffer, position: position)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        dispatchPrecondition(condition: .onQueue(self.mediaQueue))

        let outputIdentity = ObjectIdentifier(output)
        if self.audioOutputIdentity.with({ $0 }) == outputIdentity {
            self.recorder?.appendAudioSampleBuffer(sampleBuffer)
            return
        }

        let position: Camera.Position
        if self.useMultiCam {
            if self.secondaryVideoOutputIdentity.with({ $0 }) == outputIdentity {
                position = .front
            } else {
                position = .back
            }
        } else {
            position = self.singleMediaPosition
        }

        if !self.useMultiCam {
            guard self.singleFramesEnabled, let inputIdentity = self.singleMediaInputIdentity,
                  let port = connection.inputPorts.first(where: { $0.mediaType == .video }),
                  ObjectIdentifier(port.input) == inputIdentity else {
                return
            }
            if self.awaitsPositionFrame {
                self.awaitsPositionFrame = false
                self.modeChangePromise.set(.none)
            }
            let now = CACurrentMediaTime()
            if self.deliveredFpsWindowStart == 0.0 {
                self.deliveredFpsWindowStart = now
            }
            self.deliveredFrameCount += 1
            let elapsed = now - self.deliveredFpsWindowStart
            if elapsed >= 1.5 {
                let deliveredFps = Double(self.deliveredFrameCount) / elapsed
                let fpsMsg = String(format: "CameraNeo captureOutput: pos=%d deliveredFps=%.2f frames=%d elapsed=%.2fs", position.rawValue, deliveredFps, self.deliveredFrameCount, elapsed)
                os_log("%{public}@", log: cameraCaptureLog, type: .info, fpsMsg)
                self.log?(fpsMsg)
                self.deliveredFrameCount = 0
                self.deliveredFpsWindowStart = now
            }
        }

        let digitalZoom = position == .front ? self.frontDigitalZoom.with { $0 } : self.backDigitalZoom.with { $0 }
        self.recorder?.appendVideoSampleBuffer(
            sampleBuffer,
            position: position,
            orientation: self.recordingOrientation,
            digitalZoom: digitalZoom
        )

        if self.useMultiCam {
            if position == .front {
                self.additionalVideoOutput?.push(sampleBuffer, mirror: true)
            } else {
                self.mainVideoOutput?.push(sampleBuffer, mirror: false)
            }
        } else {
            self.mainVideoOutput?.push(sampleBuffer, mirror: position == .front)
        }
    }

}
