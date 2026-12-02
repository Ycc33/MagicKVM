import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

public struct CapturedScreen: Sendable {
    public let screenFrame: CGRect
    public let backingScaleFactor: CGFloat
    public let cgImage: CGImage
}

public enum ScreenCaptureError: Error, LocalizedError {
    case permissionDenied
    case noActiveDisplay
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未授予「屏幕录制」权限，请在系统设置中授权后再截图"
        case .noActiveDisplay:
            return "未检测到可截取的显示器"
        case .captureFailed(let reason):
            return "抓屏失败: \(reason)"
        }
    }
}

/// 基于 ScreenCaptureKit 的高清抓屏器，直接排除主控制台窗口，无需隐藏延时
@MainActor
public enum ScreenCapturer {
    public static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public static func requestScreenCapturePermission() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func captureCurrentMouseScreen(excludingWindowNumbers: Set<Int>) async throws -> CapturedScreen {
        guard hasScreenCapturePermission() else {
            throw ScreenCaptureError.permissionDenied
        }

        let mousePt = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(mousePt) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let screen = targetScreen,
              let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else {
            throw ScreenCaptureError.noActiveDisplay
        }

        let displayID = CGDirectDisplayID(screenNumber.uint32Value)
        let screenFrame = screen.frame
        let scale = max(1.0, screen.backingScaleFactor)

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw ScreenCaptureError.noActiveDisplay
        }

        let excludedSCWindows = content.windows.filter { win in
            excludingWindowNumbers.contains(Int(win.windowID))
        }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
        let config = SCStreamConfiguration()
        config.width = Int((CGFloat(scDisplay.width) * scale).rounded())
        config.height = Int((CGFloat(scDisplay.height) * scale).rounded())
        config.showsCursor = false
        config.scalesToFit = false

        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return CapturedScreen(screenFrame: screenFrame, backingScaleFactor: scale, cgImage: image)
        } catch {
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }
    }
}
