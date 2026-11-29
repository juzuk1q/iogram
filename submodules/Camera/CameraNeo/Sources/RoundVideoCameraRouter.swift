import Foundation
import UIKit
import DeviceModel
import Camera

/// Round videos share one session and writer across both camera positions.
public final class RoundVideoCameraRouter: CameraImpl {
    private let engine: NeoCameraImpl

    public init(roundVideoMode: NeoCameraImpl.RoundVideoMode = .hdBilinear, log: ((String) -> Void)? = nil) {
        self.engine = NeoCameraImpl(roundVideoMode: roundVideoMode, log: log)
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
            secondaryPreviewView: secondaryPreviewView
        )
    }
}
