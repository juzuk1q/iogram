import Foundation
import UIKit
import AVFoundation
import CoreMedia
import CoreVideo
import DeviceModel
import Camera
import os

var roundVideoCaptureFrameRate: Double {
    return !ProcessInfo.processInfo.isLowPowerModeEnabled && (UserDefaults.standard.object(forKey: "io.roundVideo60Fps") as? Bool ?? true) ? 60.0 : 30.0
}


// Prefer a virtual rear camera so selecting an optical level preserves the input.
func roundVideoRearCameraDevices() -> [AVCaptureDevice] {
    let types: [AVCaptureDevice.DeviceType] = [
        .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera,
        .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera
    ]
    let devices = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
    return devices.sorted { lhs, rhs in
        return (types.firstIndex(of: lhs.deviceType) ?? types.count) < (types.firstIndex(of: rhs.deviceType) ?? types.count)
    }
}

func roundVideoNeutralZoomFactor(for device: AVCaptureDevice) -> CGFloat {
    if let wideIndex = device.constituentDevices.firstIndex(where: { $0.deviceType == .builtInWideAngleCamera }),
       wideIndex > 0, device.virtualDeviceSwitchOverVideoZoomFactors.indices.contains(wideIndex - 1) {
        return CGFloat(device.virtualDeviceSwitchOverVideoZoomFactors[wideIndex - 1].doubleValue)
    }
    return 1.0
}

// Map the two actual virtual-device switch points to 1x and 3x without a jump.
func roundVideoRearZoomFactor(_ value: CGFloat, device: AVCaptureDevice, toHardware: Bool) -> CGFloat {
    let stops = device.virtualDeviceSwitchOverVideoZoomFactors
    guard device.deviceType == .builtInTripleCamera, stops.count >= 2 else {
        let base = roundVideoNeutralZoomFactor(for: device)
        return toHardware ? value * base : value / base
    }
    let wide = CGFloat(stops[0].doubleValue)
    let tele = CGFloat(stops[1].doubleValue)
    guard wide > 0.0, tele > wide else { return value }
    if toHardware {
        if value <= 1.0 { return value * wide }
        if value < 3.0 { return wide + (value - 1.0) * (tele - wide) / 2.0 }
        return value * tele / 3.0
    } else {
        if value <= wide { return value / wide }
        if value < tele { return 1.0 + (value - wide) * 2.0 / (tele - wide) }
        return value * 3.0 / tele
    }
}

func roundVideoPhysicalLensLevel(for format: AVCaptureDevice.Format, wideFormat: AVCaptureDevice.Format) -> CGFloat {
    let wideField = CGFloat(wideFormat.videoFieldOfView) * .pi / 360.0
    let lensField = CGFloat(format.videoFieldOfView) * .pi / 360.0
    guard lensField > 0, wideField > 0 else {
        return 1.0
    }
    return max(0.1, (tan(wideField) / tan(lensField) * 10.0).rounded() / 10.0)
}

func roundVideoRearLensLevels(device: AVCaptureDevice, availableDevices: [AVCaptureDevice]) -> [CGFloat] {
    if !device.constituentDevices.isEmpty {
        return ([1.0] + device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) })
            .map { roundVideoRearZoomFactor($0, device: device, toHardware: false) }
            .sorted()
    }
    guard let wide = availableDevices.first(where: { $0.deviceType == .builtInWideAngleCamera }) else {
        return [1.0]
    }
    return availableDevices.filter { $0.constituentDevices.isEmpty }.map {
        roundVideoPhysicalLensLevel(for: $0.activeFormat, wideFormat: wide.activeFormat)
    }.sorted()
}

// Clamp in duration space to keep rates such as 59.94 at their exact supported boundary.
func roundVideoFrameDuration(_ fps: Double, format: AVCaptureDevice.Format) -> CMTime? {
    guard fps.isFinite, fps > 0.0 else {
        return nil
    }
    let target = CMTime(seconds: 1.0 / fps, preferredTimescale: 60_000)
    return format.videoSupportedFrameRateRanges.compactMap { range -> CMTime? in
        guard CMTimeCompare(target, range.maxFrameDuration) <= 0 else {
            return nil
        }
        return CMTimeCompare(target, range.minFrameDuration) < 0 ? range.minFrameDuration : target
    }.min { CMTimeCompare($0, $1) < 0 }
}

func isRoundVideoNV12Format(_ format: AVCaptureDevice.Format) -> Bool {
    let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
    return subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
}

enum RoundVideoCaptureProfile: Int, CaseIterable {
    // Budget tiers: rear uses 16:9, front uses 4:3 to retain its field of view.
    case high
    case medium
    case vga

    init?(width: Int32, height: Int32, position: AVCaptureDevice.Position) {
        switch (position, width, height) {
        case (.back, 1920, 1080),
             (.front, 1920, 1440), (.front, 1920, 1080), (.front, 1440, 1080),
             (.front, 2316, 1736), (.front, 2576, 1932), (.front, 3840, 2160):
            self = .high
        case (.back, 1280, 720),
             (.front, 1280, 960), (.front, 1280, 720), (.front, 960, 720):
            self = .medium
        case (_, 640, 480):
            self = .vga
        default:
            return nil
        }
    }
}

private struct RoundVideoCaptureFormatCandidate {
    let profile: RoundVideoCaptureProfile?
    let width: Int32
    let height: Int32
    let fieldOfView: Float
    let isNV12: Bool
    let frameRateRanges: [ClosedRange<Double>]
    let supportsMultiCam: Bool
    let supportsStandardStabilization: Bool
    let supportsSecondaryZoomLevels: Bool

    func supportsFrameRate(_ fps: Double) -> Bool {
        return self.frameRateRanges.contains(where: { $0.lowerBound <= fps && $0.upperBound >= fps - 0.5 })
    }
}

private func selectRoundVideoCaptureFormat(
    _ candidates: [RoundVideoCaptureFormatCandidate],
    requiresMultiCam: Bool,
    preferStabilization: Bool,
    preferMediumProfile: Bool,
    maximumProfile: RoundVideoCaptureProfile = .high,
    position: AVCaptureDevice.Position = .back,
    targetFps: Double
) -> Int? {
    if position == .front {
        let targetShortSide: Int32 = maximumProfile == .vga ? 480 : 1080
        let eligible = candidates.indices.filter {
            candidates[$0].isNV12 && min(candidates[$0].width, candidates[$0].height) >= 480
                && (!requiresMultiCam || candidates[$0].supportsMultiCam)
                && candidates[$0].frameRateRanges.contains { $0.lowerBound <= targetFps }
        }
        return eligible.min { lhsIndex, rhsIndex in
            let lhs = candidates[lhsIndex]
            let rhs = candidates[rhsIndex]
            let lhsFps = lhs.frameRateRanges.filter { $0.lowerBound <= targetFps }.map { min(targetFps, $0.upperBound) }.max() ?? 0
            let rhsFps = rhs.frameRateRanges.filter { $0.lowerBound <= targetFps }.map { min(targetFps, $0.upperBound) }.max() ?? 0
            if lhsFps != rhsFps {
                return lhsFps > rhsFps
            }
            if lhs.fieldOfView != rhs.fieldOfView {
                return lhs.fieldOfView > rhs.fieldOfView
            }
            let lhsDistance = abs(min(lhs.width, lhs.height) - targetShortSide)
            let rhsDistance = abs(min(rhs.width, rhs.height) - targetShortSide)
            if lhsDistance != rhsDistance {
                return lhsDistance < rhsDistance
            }
            return Int64(lhs.width) * Int64(lhs.height) < Int64(rhs.width) * Int64(rhs.height)
        }
    }
    var eligible = candidates.indices.filter { index in
        let candidate = candidates[index]
        guard let profile = candidate.profile, profile.rawValue >= maximumProfile.rawValue else {
            return false
        }
        return candidate.isNV12
            && (!requiresMultiCam || candidate.supportsMultiCam)
            && candidate.supportsFrameRate(targetFps)
    }
    if eligible.isEmpty && targetFps > 30.0 && maximumProfile != .vga {
        eligible = candidates.indices.filter { index in
            let candidate = candidates[index]
            return candidate.isNV12
                && (!requiresMultiCam || candidate.supportsMultiCam)
                && min(candidate.width, candidate.height) >= 720
                && candidate.supportsFrameRate(targetFps)
        }
    }
    if eligible.isEmpty && targetFps > 30.0 {
        let bestFallbackFps = candidates.compactMap { candidate -> Double? in
            guard candidate.isNV12, (!requiresMultiCam || candidate.supportsMultiCam),
                  candidate.profile.map({ $0.rawValue >= maximumProfile.rawValue }) ?? (min(candidate.width, candidate.height) >= 720),
                  candidate.supportsFrameRate(30.0) else {
                return nil
            }
            return candidate.frameRateRanges.map(\.upperBound).max()
        }.max() ?? 30.0
        eligible = candidates.indices.filter { index in
            let candidate = candidates[index]
            let hasProfile = candidate.profile.map { $0.rawValue >= maximumProfile.rawValue } ?? false
            return hasProfile
                && candidate.isNV12
                && (!requiresMultiCam || candidate.supportsMultiCam)
                && candidate.supportsFrameRate(bestFallbackFps)
        }
        if eligible.isEmpty {
            eligible = candidates.indices.filter { index in
                let candidate = candidates[index]
                guard let profile = candidate.profile, profile.rawValue >= maximumProfile.rawValue else {
                    return false
                }
                return candidate.isNV12
                    && (!requiresMultiCam || candidate.supportsMultiCam)
                    && candidate.supportsFrameRate(30.0)
            }
        }
    }
    return eligible.min { lhsIndex, rhsIndex in
        let lhs = candidates[lhsIndex]
        let rhs = candidates[rhsIndex]
        if preferStabilization, lhs.supportsStandardStabilization != rhs.supportsStandardStabilization {
            return lhs.supportsStandardStabilization
        }
        if lhs.supportsSecondaryZoomLevels != rhs.supportsSecondaryZoomLevels {
            return lhs.supportsSecondaryZoomLevels
        }
        if let lhsProfile = lhs.profile, let rhsProfile = rhs.profile, lhsProfile != rhsProfile {
            if preferMediumProfile {
                if lhsProfile == .medium {
                    return true
                }
                if rhsProfile == .medium {
                    return false
                }
            }
            return lhsProfile.rawValue < rhsProfile.rawValue
        }
        let lhsMinDim = min(lhs.width, lhs.height)
        let rhsMinDim = min(rhs.width, rhs.height)
        if lhsMinDim != rhsMinDim {
            return abs(lhsMinDim - 1080) < abs(rhsMinDim - 1080)
        }
        let lhsMaximumFps = lhs.frameRateRanges.map(\.upperBound).max() ?? 0.0
        let rhsMaximumFps = rhs.frameRateRanges.map(\.upperBound).max() ?? 0.0
        if lhsMaximumFps != rhsMaximumFps {
            return lhsMaximumFps > rhsMaximumFps
        }
        return lhsIndex < rhsIndex
    }
}

func roundVideoCaptureCostsAreSupported(hardwareCost: Float, systemPressureCost: Float) -> Bool {
    return hardwareCost.isFinite && systemPressureCost.isFinite
        && hardwareCost <= 1.0 && systemPressureCost <= 1.0
}

func roundVideoCaptureFormat(
    for device: AVCaptureDevice,
    requiresMultiCam: Bool,
    mode: NeoCameraImpl.RoundVideoMode,
    maximumProfile: RoundVideoCaptureProfile = .high,
    targetFps: Double = roundVideoCaptureFrameRate,
    log: ((String) -> Void)? = nil
) -> AVCaptureDevice.Format? {
    let formats = device.formats
    let candidates = formats.map { format -> RoundVideoCaptureFormatCandidate in
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let supportsMultiCam: Bool
        if #available(iOS 13.0, *) {
            supportsMultiCam = format.isMultiCamSupported
        } else {
            supportsMultiCam = false
        }
        let supportsSecondaryZoomLevels: Bool
        if #available(iOS 16.0, *) {
            supportsSecondaryZoomLevels = !format.secondaryNativeResolutionZoomFactors.isEmpty
        } else {
            supportsSecondaryZoomLevels = false
        }
        return RoundVideoCaptureFormatCandidate(
            profile: RoundVideoCaptureProfile(width: dimensions.width, height: dimensions.height, position: device.position),
            width: dimensions.width,
            height: dimensions.height,
            fieldOfView: format.videoFieldOfView,
            isNV12: isRoundVideoNV12Format(format),
            frameRateRanges: format.videoSupportedFrameRateRanges.map { $0.minFrameRate ... $0.maxFrameRate },
            supportsMultiCam: supportsMultiCam,
            supportsStandardStabilization: format.isVideoStabilizationModeSupported(.standard),
            supportsSecondaryZoomLevels: supportsSecondaryZoomLevels
        )
    }
    if device.position == .front {
        for (idx, format) in device.formats.enumerated() {
            let fmtDims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let fmtRanges = format.videoSupportedFrameRateRanges.map { "\($0.minFrameRate)-\($0.maxFrameRate)" }.joined(separator: ",")
            let message = "FrontFormat[\(idx)]: device=\(device.deviceType.rawValue) \(fmtDims.width)x\(fmtDims.height) sub=\(subtype) ranges=[\(fmtRanges)] multiCam=\(format.isMultiCamSupported) hdr=\(format.isVideoHDRSupported) centerStage=\(format.isCenterStageSupported)"
            os_log("%{public}@", type: .info, message)
            log?(message)
        }
    }

    guard let index = selectRoundVideoCaptureFormat(
        candidates,
        requiresMultiCam: requiresMultiCam,
        preferStabilization: mode != .vga && device.position == .back,
        preferMediumProfile: device.position == .front,
        maximumProfile: mode == .vga ? .vga : maximumProfile,
        position: device.position,
        targetFps: targetFps
    ) else {
        return nil
    }
    let selected = formats[index]
    let dims = CMVideoFormatDescriptionGetDimensions(selected.formatDescription)
    let ranges = selected.videoSupportedFrameRateRanges.map { "\($0.minFrameRate)-\($0.maxFrameRate)" }.joined(separator: ",")
    os_log("roundVideoCaptureFormat: pos=%{public}d dims=%{public}dx%{public}d targetFps=%.1f ranges=[%{public}@]", type: .info, device.position.rawValue, dims.width, dims.height, targetFps, ranges)
    let duration = roundVideoFrameDuration(targetFps, format: selected)
    let selectedFps = duration.map { 1.0 / $0.seconds } ?? 0
    let message = "selectRoundVideoCaptureFormat: device=\(device.deviceType.rawValue) pos=\(device.position.rawValue) dims=\(dims.width)x\(dims.height) requestedFps=\(targetFps) selectedFps=\(selectedFps) fallbackFps=\(selectedFps < targetFps) ranges=[\(ranges)] lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled)"
    os_log("%{public}@", type: .info, message)
    log?(message)
    return selected
}

private func supportsDualCameraCapture(forRoundVideo: Bool, mode: NeoCameraImpl.RoundVideoMode) -> Bool {
    guard #available(iOS 13.0, *), AVCaptureMultiCamSession.isMultiCamSupported, !DeviceModel.current.isIpad else {
        return false
    }
    if forRoundVideo && (DeviceModel.current == .iPhoneXR || roundVideoCaptureFrameRate > 30.0) {
        return false
    }
    let positions: [AVCaptureDevice.Position] = [.back, .front]
    return positions.allSatisfy { position in
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            return false
        }
        return roundVideoCaptureFormat(for: device, requiresMultiCam: true, mode: mode) != nil
    }
}

public final class NeoCameraImpl: CameraImpl {
    public enum RoundVideoMode: String {
        case vga
        case hdBilinear
        case hdLanczos
    }

    public static let shared = NeoCameraImpl()

    private let roundVideoMode: RoundVideoMode
    private let log: ((String) -> Void)?

    public init(roundVideoMode: RoundVideoMode = .hdBilinear, log: ((String) -> Void)? = nil) {
        self.roundVideoMode = roundVideoMode
        self.log = log
        RoundVideoDecorationProvider.shared.warmUp()
    }

    public var isIpad: Bool {
        return DeviceModel.current.isIpad
    }

    public func isDualCameraSupported(forRoundVideo: Bool) -> Bool {
        return supportsDualCameraCapture(forRoundVideo: forRoundVideo, mode: self.roundVideoMode)
    }

    public func makeCamera(
        configuration: Camera.Configuration,
        previewView: CameraSimplePreviewView?,
        secondaryPreviewView: CameraSimplePreviewView?
    ) -> CameraProtocol {
        return self.makeCamera(configuration: configuration, previewView: previewView, secondaryPreviewView: secondaryPreviewView, initialZoom: 1.0)
    }

    func makeCamera(
        configuration: Camera.Configuration,
        previewView: CameraSimplePreviewView?,
        secondaryPreviewView: CameraSimplePreviewView?,
        initialZoom: CGFloat
    ) -> CameraProtocol {
        let cameraPreviewView: CameraPreviewView?
        if let previewView {
            guard let previewView = previewView as? CameraPreviewView else {
                preconditionFailure()
            }
            cameraPreviewView = previewView
        } else {
            cameraPreviewView = nil
        }

        let cameraSecondaryPreviewView: CameraPreviewView?
        if let secondaryPreviewView {
            guard let secondaryPreviewView = secondaryPreviewView as? CameraPreviewView else {
                preconditionFailure()
            }
            cameraSecondaryPreviewView = secondaryPreviewView
        } else {
            cameraSecondaryPreviewView = nil
        }

        return CameraNeo(
            configuration: configuration,
            previewView: cameraPreviewView,
            secondaryPreviewView: cameraSecondaryPreviewView,
            useMultiCam: configuration.isDualEnabled && self.isDualCameraSupported(forRoundVideo: configuration.isRoundVideo),
            roundVideoMode: self.roundVideoMode,
            initialZoom: initialZoom,
            log: self.log
        )
    }

    public func makeCameraSimplePreviewView(frame: CGRect, main: Bool, roundVideo: Bool) -> CameraSimplePreviewView {
        return CameraPreviewView(frame: frame, main: main, roundVideo: roundVideo)
    }
}
