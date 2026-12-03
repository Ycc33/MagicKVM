import AppKit
import Foundation
import MagicKVMCore

/// 跨机剪贴板同步桥接器（事件驱动：仅在跨屏切换边界或用户主动同步时检查 changeCount，严格防回环）
@MainActor
public final class ClipboardBridge {
    /// 限制剪贴板内嵌 PNG 图片最大 30 MB，避免单帧超大内存抖动
    public static let maxInlineImageBytes = 30 * 1024 * 1024

    private let pasteboard = NSPasteboard.general
    private var lastHandledChangeCount: Int
    private var deduplicator = ClipboardDeduplicator()

    public init() {
        // 初始化即记录当前 changeCount，防止启动时自动向外发送历史剪贴板内容
        self.lastHandledChangeCount = NSPasteboard.general.changeCount
    }

    /// 标记当前剪贴板为已处理（防止将刚写入的内容回传给对方）
    public func markCurrentAsHandled() {
        lastHandledChangeCount = pasteboard.changeCount
    }

    /// 若本机剪贴板相对上次同步发生过变更（或 `force == true` 强制手动同步），
    /// 则将其推送至对端；返回 `true` 表示确实发出了剪贴板内容
    @discardableResult
    public func syncChangesToPeerIfNeeded(
        force: Bool = false,
        sendText: (String) -> Void,
        sendImagePNG: (Data) -> Void,
        sendFiles: ([URL]) -> Void
    ) -> Bool {
        let currentCount = pasteboard.changeCount
        if !force {
            guard currentCount != lastHandledChangeCount else { return false }
        }
        lastHandledChangeCount = currentCount

        // 1. 优先识别复制的本地文件/文件夹
        if let fileURLs = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !fileURLs.isEmpty {
            sendFiles(fileURLs)
            return true
        }

        // 2. 其次识别截图/图片（PNG / TIFF / JPEG / NSImage 转 PNG）
        if let pngData = extractPNGData(from: pasteboard),
           pngData.count <= Self.maxInlineImageBytes {
            let shouldSend = deduplicator.markSent(imagePNG: pngData) || force
            if shouldSend {
                sendImagePNG(pngData)
                return true
            }
            return false
        }

        // 3. 最后识别纯文本
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            let shouldSend = deduplicator.markSent(text: text) || force
            if shouldSend {
                sendText(text)
                return true
            }
            return false
        }

        return false
    }

    /// 接收对端发来的文本写入本机剪贴板；若与最近摘要重复则跳过并返回 `false`
    @discardableResult
    public func applyRemoteText(_ text: String) -> Bool {
        guard deduplicator.shouldAcceptAndMark(text: text) else {
            lastHandledChangeCount = pasteboard.changeCount
            return false
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastHandledChangeCount = pasteboard.changeCount
        return true
    }

    /// 接收对端发来的 PNG 图片写入本机剪贴板（保留 Retina 逻辑 DPI 尺寸，防止粘贴发虚或放大）；
    /// 若与最近摘要重复则跳过并返回 `false`
    @discardableResult
    public func applyRemoteImagePNG(_ pngData: Data, logicalSize: NSSize? = nil) -> Bool {
        guard deduplicator.shouldAcceptAndMark(imagePNG: pngData) else {
            lastHandledChangeCount = pasteboard.changeCount
            return false
        }
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)
        if let rep = NSBitmapImageRep(data: pngData) {
            if let logicalSize, logicalSize.width > 0, logicalSize.height > 0 {
                rep.size = logicalSize
            } else if rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                // 若 PNG pHYs 元数据已包含有效非 72-DPI 逻辑尺寸（例如 Windows 150%/200% 高分屏截图），直接保留其原生逻辑尺寸
                let hasEmbeddedDPI = abs(rep.size.width - CGFloat(rep.pixelsWide)) > 0.5 && rep.size.width > 0
                if !hasEmbeddedDPI {
                    let scale = max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
                    rep.size = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
                }
            }
            if let tiff = rep.tiffRepresentation {
                pasteboard.setData(tiff, forType: .tiff)
            }
        }
        lastHandledChangeCount = pasteboard.changeCount
        return true
    }

    /// 将落盘后的文件 URL 列表写入本机剪贴板（切过去可直接 Cmd+V 粘贴）
    public func applyRemoteFileURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        lastHandledChangeCount = pasteboard.changeCount
    }

    private func extractPNGData(from pb: NSPasteboard) -> Data? {
        if let png = pb.data(forType: .png) {
            return png
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        if let jpeg = pb.data(forType: NSPasteboard.PasteboardType("public.jpeg")),
           let rep = NSBitmapImageRep(data: jpeg),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        if let image = NSImage(pasteboard: pb),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        return nil
    }
}
