import AppKit
import Foundation

@MainActor
public protocol ScreenshotManagerDelegate: AnyObject {
    func screenshotManager(_ manager: ScreenshotManager, didCopyImage image: NSImage, pngData: Data)
    func screenshotManager(_ manager: ScreenshotManager, didCopyColorHex hex: String)
    func screenshotManager(_ manager: ScreenshotManager, didSharePNGToPeer pngData: Data)
    func screenshotManager(_ manager: ScreenshotManager, didSaveScreenshotToURL url: URL)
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

    public var defaultSaveDirectoryURL: URL = ScreenshotManager.defaultScreenshotDirectory()
    public var autoSaveDirectlyToDirectory: Bool = false

    public private(set) var pinnedWindows: [PinnedScreenshotWindow] = []
    public var onOverlayActiveChanged: ((Bool) -> Void)?
    private var activeSnipWindow: SnipOverlayWindow?
    private var isCapturing: Bool = false

    public init() {}

    public static func defaultScreenshotDirectory() -> URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("MagicKVM", isDirectory: true)
    }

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
                    self?.onOverlayActiveChanged?(false)
                    self?.handleSnipResult(result)
                }
                self.activeSnipWindow = overlay
                self.onOverlayActiveChanged?(true)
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

    /// 处理远端设备分享过来的截图：可选归档保存至指定目录、若允许则直接屏幕贴图
    public func handleIncomingSharedScreenshot(
        pngData: Data,
        autoPin: Bool,
        shouldArchive: Bool,
        archiveDirectory: URL
    ) {
        if shouldArchive, let savedURL = archivePNG(pngData, into: archiveDirectory) {
            delegate?.screenshotManager(self, didSaveArchivedRemoteScreenshot: savedURL)
        }
        guard autoPin, let nsImage = NSImage(data: pngData) else { return }

        let screen = NSScreen.main ?? NSScreen.screens.first
        let screenFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var logicalSize = nsImage.size
        if let rep = nsImage.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            let scale = screen?.backingScaleFactor ?? 2.0
            logicalSize = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
            nsImage.size = logicalSize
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
        case .copy(let image, let pngData):
            delegate?.screenshotManager(self, didCopyImage: image, pngData: pngData)
        case .pin(let image, let pngData, let screenRect):
            showPinnedWindow(image: image, pngData: pngData, screenRect: screenRect)
        case .shareToPeer(_, let pngData):
            delegate?.screenshotManager(self, didSharePNGToPeer: pngData)
        case .save(_, let pngData):
            savePNG(pngData)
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

    private func savePNG(_ pngData: Data) {
        if autoSaveDirectlyToDirectory {
            do {
                try FileManager.default.createDirectory(at: defaultSaveDirectoryURL, withIntermediateDirectories: true)
                let url = uniquePNGURL(in: defaultSaveDirectoryURL)
                try pngData.write(to: url, options: .atomic)
                delegate?.screenshotManager(self, didSaveScreenshotToURL: url)
            } catch {
                delegate?.screenshotManager(self, didFailWithMessage: "自动保存截图失败: \(error.localizedDescription)")
            }
            return
        }
        savePNGWithPanel(pngData)
    }

    private func savePNGWithPanel(_ pngData: Data) {
        try? FileManager.default.createDirectory(at: defaultSaveDirectoryURL, withIntermediateDirectories: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.directoryURL = defaultSaveDirectoryURL
        panel.nameFieldStringValue = Self.defaultFileName()
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try pngData.write(to: url, options: .atomic)
                delegate?.screenshotManager(self, didSaveScreenshotToURL: url)
            } catch {
                delegate?.screenshotManager(self, didFailWithMessage: "保存截图失败: \(error.localizedDescription)")
            }
        }
    }

    private func archivePNG(_ pngData: Data, into archiveDir: URL) -> URL? {
        do {
            try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
            let url = uniquePNGURL(in: archiveDir)
            try pngData.write(to: url, options: .atomic)
            return url
        } catch {
            delegate?.screenshotManager(self, didFailWithMessage: "归档接收截图失败: \(error.localizedDescription)")
            return nil
        }
    }

    private func uniquePNGURL(in directory: URL) -> URL {
        let fm = FileManager.default
        let base = "MagicKVM-\(Self.timestampString())"
        var candidate = directory.appendingPathComponent("\(base).png")
        var idx = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)-\(idx).png")
            idx += 1
        }
        return candidate
    }

    private static func timestampString() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt.string(from: Date())
    }

    private static func defaultFileName() -> String {
        "MagicKVM-\(timestampString()).png"
    }
}

extension ScreenshotManager: PinnedScreenshotDelegate {
    public func pinnedScreenshotDidRequestCopy(_ window: PinnedScreenshotWindow, image: NSImage, pngData: Data) {
        delegate?.screenshotManager(self, didCopyImage: image, pngData: pngData)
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
