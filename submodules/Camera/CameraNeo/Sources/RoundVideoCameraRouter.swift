import Foundation
import AVFoundation
import UIKit
import DeviceModel
import Camera

/// Round videos share one session and writer across both camera positions.
public final class RoundVideoCameraRouter: CameraImpl {
    private let engine: NeoCameraImpl
    private let initialPosition: Camera.Position
    private let initialZoom: CGFloat

    public init(roundVideoMode: NeoCameraImpl.RoundVideoMode = .hdBilinear, initialPosition: Camera.Position = .front, initialZoom: CGFloat = 1.0, log: ((String) -> Void)? = nil) {
        self.engine = NeoCameraImpl(roundVideoMode: roundVideoMode, log: log)
        self.initialPosition = initialPosition
        self.initialZoom = initialZoom
    }

    public var isIpad: Bool {
        return DeviceModel.current.isIpad
    }

    public func isDualCameraSupported(forRoundVideo: Bool) -> Bool {
        return false
    }

    public static var rearCameraZoomLevels: [CGFloat] {
        let devices = roundVideoRearCameraDevices()
        guard let device = devices.first else {
            return []
        }
        return roundVideoRearLensLevels(device: device, availableDevices: devices)
    }

    public func makeCameraSimplePreviewView(frame: CGRect, main: Bool, roundVideo: Bool) -> CameraSimplePreviewView {
        return self.engine.makeCameraSimplePreviewView(frame: frame, main: main, roundVideo: roundVideo)
    }

    public func makeCamera(
        configuration: Camera.Configuration,
        previewView: CameraSimplePreviewView?,
        secondaryPreviewView: CameraSimplePreviewView?
    ) -> CameraProtocol {
        return self.engine.makeCamera(
            configuration: configuration,
            previewView: previewView,
            secondaryPreviewView: secondaryPreviewView,
            initialZoom: configuration.position == self.initialPosition ? self.initialZoom : 1.0
        )
    }
}
