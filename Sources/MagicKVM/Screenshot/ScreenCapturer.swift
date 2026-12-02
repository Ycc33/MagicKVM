import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import MagicKVMCore
import ScreenCaptureKit

public struct DetectedWindowRect: Sendable, Equatable {
    public let rect: CGRect
    public let ownerName: String
    public let title: String

    public init(rect: CGRect, ownerName: String, title: String) {
        self.rect = rect
        self.ownerName = ownerName
        self.title = title
    }
}

public struct CapturedScreen: Sendable {
    public let screenFrame: CGRect
    public let backingScaleFactor: CGFloat
    public let cgImage: CGImage
    public let detectedWindows: [DetectedWindowRect]

    public init(
        screenFrame: CGRect,
        backingScaleFactor: CGFloat,
        cgImage: CGImage,
        detectedWindows: [DetectedWindowRect] = []
    ) {
        self.screenFrame = screenFrame
        self.backingScaleFactor = backingScaleFactor
        self.cgImage = cgImage
        self.detectedWindows = detectedWindows
    }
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

/// 基于 ScreenCaptureKit 的 1:1 物理像素无损抓屏器（32-bit BGRA 无色度抽样 + 排除控制台窗口）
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

        // 通过显示模式读取真实物理像素比例，保证 HiDPI / 外接屏 1:1 像素对齐
        let scale: CGFloat
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0, mode.pixelWidth > 0 {
            let modeScale = CGFloat(mode.pixelWidth) / max(1.0, screenFrame.width)
            scale = max(1.0, modeScale)
        } else {
            scale = max(1.0, screen.backingScaleFactor)
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw ScreenCaptureError.noActiveDisplay
        }

        let excludedSCWindows = content.windows.filter { win in
            excludingWindowNumbers.contains(Int(win.windowID))
        }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
        let config = SCStreamConfiguration()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.captureResolution = .best
        config.scalesToFit = false
        config.showsCursor = false

        if let mode = CGDisplayCopyDisplayMode(displayID), mode.pixelWidth > 0, mode.pixelHeight > 0 {
            config.width = mode.pixelWidth
            config.height = mode.pixelHeight
        } else {
            config.width = Int((CGFloat(scDisplay.width) * scale).rounded())
            config.height = Int((CGFloat(scDisplay.height) * scale).rounded())
        }

        do {
            let detectedWindows = detectVisibleWindows(on: screen, excludingWindowNumbers: excludingWindowNumbers)
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let actualScale = screenFrame.width > 0
                ? max(1.0, CGFloat(image.width) / screenFrame.width)
                : scale
            return CapturedScreen(
                screenFrame: screenFrame,
                backingScaleFactor: actualScale,
                cgImage: image,
                detectedWindows: detectedWindows
            )
        } catch {
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }
    }

    /// 采集当前屏幕上按 Z-Order 由前至后排列的可见窗口矩形，并转换为截图覆盖层局部坐标
    private static func detectVisibleWindows(on screen: NSScreen, excludingWindowNumbers: Set<Int>) -> [DetectedWindowRect] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height
        let screenFrame = screen.frame

        var results: [DetectedWindowRect] = []
        for info in rawList {
            if let winNum = (info[kCGWindowNumber as String] as? NSNumber)?.intValue,
               excludingWindowNumbers.contains(winNum) {
                continue
            }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let qRect = CGRect(dictionaryRepresentation: boundsDict),
                  qRect.width >= 24,
                  qRect.height >= 24
            else {
                continue
            }

            let appKitGlobal = CGRect(
                x: qRect.origin.x,
                y: primaryHeight - qRect.maxY,
                width: qRect.width,
                height: qRect.height
            )
            let clipped = appKitGlobal.intersection(screenFrame)
            guard !clipped.isNull, clipped.width >= 24, clipped.height >= 24 else {
                continue
            }

            let localRect = CGRect(
                x: clipped.origin.x - screenFrame.origin.x,
                y: clipped.origin.y - screenFrame.origin.y,
                width: clipped.width,
                height: clipped.height
            )
            let title = (info[kCGWindowName as String] as? String) ?? ""
            guard ScreenshotGeometry.shouldIncludeApplicationWindow(
                layer: layer,
                alpha: alpha,
                ownerName: owner,
                title: title,
                localRect: localRect,
                screenSize: screenFrame.size
            ) else {
                continue
            }
            if results.last?.rect == localRect {
                continue
            }
            results.append(DetectedWindowRect(rect: localRect, ownerName: owner, title: title))
        }
        return results
    }
}
