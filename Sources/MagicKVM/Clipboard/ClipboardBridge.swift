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

    public init() {
        // 初始化即记录当前 changeCount，防止启动时自动向外发送历史剪贴板内容
        self.lastHandledChangeCount = NSPasteboard.general.changeCount
    }

    /// 标记当前剪贴板为已处理（防止将刚写入的内容回传给对方）
    public func markCurrentAsHandled() {
        lastHandledChangeCount = pasteboard.changeCount
    }

    /// 若本机剪贴板相对上次同步发生过变更，则通过发送文本/图片或文件同步将其推送至对端
    public func syncChangesToPeerIfNeeded(
        sendText: (String) -> Void,
        sendImagePNG: (Data) -> Void,
        sendFiles: ([URL]) -> Void
    ) {
        let currentCount = pasteboard.changeCount
        guard currentCount != lastHandledChangeCount else { return }
        lastHandledChangeCount = currentCount

        // 1. 优先识别复制的本地文件/文件夹
        if let fileURLs = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !fileURLs.isEmpty {
            sendFiles(fileURLs)
            return
        }

        // 2. 其次识别截图/图片（PNG 或 TIFF 转 PNG）
        if let pngData = extractPNGData(from: pasteboard), pngData.count <= Self.maxInlineImageBytes {
            sendImagePNG(pngData)
            return
        }

        // 3. 最后识别纯文本
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            sendText(text)
        }
    }

    /// 接收对端发来的文本写入本机剪贴板
    public func applyRemoteText(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastHandledChangeCount = pasteboard.changeCount
    }

    /// 接收对端发来的 PNG 图片写入本机剪贴板（保留 Retina 逻辑 DPI 尺寸，防止粘贴发虚或放大）
    public func applyRemoteImagePNG(_ pngData: Data, logicalSize: NSSize? = nil) {
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)
        if let rep = NSBitmapImageRep(data: pngData) {
            if let logicalSize, logicalSize.width > 0, logicalSize.height > 0 {
                rep.size = logicalSize
            } else if rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                let scale = max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
                rep.size = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
            }
            if let tiff = rep.tiffRepresentation {
                pasteboard.setData(tiff, forType: .tiff)
            }
        }
        lastHandledChangeCount = pasteboard.changeCount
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
        return nil
    }
}
