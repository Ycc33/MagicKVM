import AppKit
import Foundation

@MainActor
public protocol ScreenshotManagerDelegate: AnyObject {
    func screenshotManager(_ manager: ScreenshotManager, didCopyImagePNG pngData: Data)
    func screenshotManager(_ manager: ScreenshotManager, didCopyColorHex hex: String)
    func screenshotManager(_ manager: ScreenshotManager, didSharePNGToPeer pngData: Data)
    func screenshotManager(_ manager: ScreenshotManager, didSaveArchivedRemoteScreenshot url: URL)
    func screenshotManager(_ manager: ScreenshotManager, didFailWithMessage message: String)
    func screenshotManagerDidUpdatePinCount(_ manager: ScreenshotManager, count: Int)
}

/// 统筹本地区域截图、Snipaste 多贴图窗及局域网远端截图接收展示
@MainActor
public final class ScreenshotManager {
    public weak var delegate: ScreenshotManagerDelegate?

    public var isConnectedToPeer: Bool = false {
        didSet {
            for win in pinnedWindows {
                win.setShareEnabled(isConnectedToPeer)
            }
        }
    }

    public private(set) var pinnedWindows: [PinnedScreenshotWindow] = []
    private var activeSnipWindow: SnipOverlayWindow?
    private var isCapturing: Bool = false

    public init() {}

    public func beginCapture(excludingWindowNumbers: Set<Int>) {
        guard !isCapturing, activeSnipWindow == nil else { return }
        isCapturing = true

        Task { @MainActor [self] in
            defer { self.isCapturing = false }
            do {
                let captured = try await ScreenCapturer.captureCurrentMouseScreen(
                    excludingWindowNumbers: excludingWindowNumbers
                )
                let overlay = SnipOverlayWindow(captured: captured, canShareToPeer: self.isConnectedToPeer) { [weak self] result in
                    self?.activeSnipWindow = nil
                    self?.handleSnipResult(result)
                }
                self.activeSnipWindow = overlay
                overlay.present()
            } catch {
                self.delegate?.screenshotManager(self, didFailWithMessage: error.localizedDescription)
            }
        }
    }

    public func closeAllPinnedScreenshots() {
        let all = pinnedWindows
        pinnedWindows.removeAll()
        for win in all {
            win.pinDelegate = nil
            win.orderOut(nil)
        }
        delegate?.screenshotManagerDidUpdatePinCount(self, count: 0)
    }

    /// 处理远端设备分享过来的截图：归档至 <dropDirectory>/Screenshots/，若允许则直接屏幕贴图
    public func handleIncomingSharedScreenshot(pngData: Data, autoPin: Bool, dropDirectory: URL) {
        if let savedURL = archivePNG(pngData, into: dropDirectory) {
            delegate?.screenshotManager(self, didSaveArchivedRemoteScreenshot: savedURL)
        }
        guard autoPin, let nsImage = NSImage(data: pngData) else { return }

        let screen = NSScreen.main ?? NSScreen.screens.first
        let screenFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var logicalSize = nsImage.size
        if let rep = nsImage.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            let scale = screen?.backingScaleFactor ?? 2.0
            logicalSize = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
        }

        // 限制初始弹出最大宽高不超过当前屏幕 75%，避免占满屏幕（可滚轮放大）
        let maxW = screenFrame.width * 0.75
        let maxH = screenFrame.height * 0.75
        if logicalSize.width > maxW || logicalSize.height > maxH {
            let ratio = min(maxW / max(1, logicalSize.width), maxH / max(1, logicalSize.height))
            logicalSize.width = (logicalSize.width * ratio).rounded()
            logicalSize.height = (logicalSize.height * ratio).rounded()
        }

        let cascade = CGFloat(pinnedWindows.count % 5) * 24.0
        let origin = NSPoint(
            x: max(screenFrame.minX + 24, screenFrame.maxX - logicalSize.width - 36 - cascade),
            y: max(screenFrame.minY + 24, screenFrame.maxY - logicalSize.height - 36 - cascade)
        )
        let targetRect = NSRect(origin: origin, size: logicalSize)
        showPinnedWindow(image: nsImage, pngData: pngData, screenRect: targetRect)
    }

    private func handleSnipResult(_ result: SnipActionResult) {
        switch result {
        case .copy(_, let pngData):
            delegate?.screenshotManager(self, didCopyImagePNG: pngData)
        case .pin(let image, let pngData, let screenRect):
            showPinnedWindow(image: image, pngData: pngData, screenRect: screenRect)
        case .shareToPeer(_, let pngData):
            delegate?.screenshotManager(self, didSharePNGToPeer: pngData)
        case .save(_, let pngData):
            savePNGWithPanel(pngData)
        case .copiedColorHex(let hex):
            delegate?.screenshotManager(self, didCopyColorHex: hex)
        case .cancelled:
            break
        }
    }

    private func showPinnedWindow(image: NSImage, pngData: Data, screenRect: NSRect) {
        let win = PinnedScreenshotWindow(
            image: image,
            pngData: pngData,
            screenRect: screenRect,
            canShareToPeer: isConnectedToPeer
        )
        win.pinDelegate = self
        pinnedWindows.append(win)
        win.orderFrontRegardless()
        delegate?.screenshotManagerDidUpdatePinCount(self, count: pinnedWindows.count)
    }

    private func savePNGWithPanel(_ pngData: Data) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = Self.defaultFileName()
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try pngData.write(to: url, options: .atomic)
            } catch {
                delegate?.screenshotManager(self, didFailWithMessage: "保存截图失败: \(error.localizedDescription)")
            }
        }
    }

    private func archivePNG(_ pngData: Data, into dropDirectory: URL) -> URL? {
        let dir = dropDirectory.appendingPathComponent("Screenshots", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(Self.defaultFileName())
            try pngData.write(to: url, options: .atomic)
            return url
        } catch {
            delegate?.screenshotManager(self, didFailWithMessage: "归档接收截图失败: \(error.localizedDescription)")
            return nil
        }
    }

    private static func defaultFileName() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return "MagicKVM-\(fmt.string(from: Date())).png"
    }
}

extension ScreenshotManager: PinnedScreenshotDelegate {
    public func pinnedScreenshotDidRequestCopy(_ window: PinnedScreenshotWindow, image: NSImage, pngData: Data) {
        delegate?.screenshotManager(self, didCopyImagePNG: pngData)
    }

    public func pinnedScreenshotDidRequestShare(_ window: PinnedScreenshotWindow, pngData: Data) {
        delegate?.screenshotManager(self, didSharePNGToPeer: pngData)
    }

    public func pinnedScreenshotDidRequestSave(_ window: PinnedScreenshotWindow, pngData: Data) {
        savePNGWithPanel(pngData)
    }

    public func pinnedScreenshotDidClose(_ window: PinnedScreenshotWindow) {
        pinnedWindows.removeAll { $0 === window }
        delegate?.screenshotManagerDidUpdatePinCount(self, count: pinnedWindows.count)
    }

    public func pinnedScreenshotDidRequestCloseAll(_ window: PinnedScreenshotWindow) {
        closeAllPinnedScreenshots()
    }
}
