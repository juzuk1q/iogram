import TelegramCore

protocol ScreencastCaptureKitSource: ScreencastFrameSource {
    func presentPicker()
    func handOverShare(to other: ScreencastCaptureKitSource)
}

// The CI SDK has no iOS ScreenCaptureKit. Use the existing ReplayKit broadcast path.
enum ScreencastCaptureKit {
    static func isEnabled(appConfiguration _: AppConfiguration) -> Bool {
        Logger.shared.log("Screencast", "capture path: ReplayKit broadcast extension")
        return false
    }

    static func makeSource() -> ScreencastCaptureKitSource? {
        return nil
    }
}
