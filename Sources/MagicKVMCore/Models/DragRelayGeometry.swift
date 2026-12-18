import CoreGraphics
import Foundation

/// 跨屏悬浮货架尺寸计算与列表剔除纯逻辑（macOS / Windows 语义一致，便于单元测试）
public enum DragRelayShelfLayout {
    public static let compactWidth: CGFloat = 288
    public static let compactHeight: CGFloat = 68

    public static let listWidth: CGFloat = 296
    public static let listHeaderHeight: CGFloat = 44
    public static let listRowHeight: CGFloat = 40
    public static let listBottomPadding: CGFloat = 8
    public static let maxVisibleRows: Int = 6

    public static func panelSize(isReady: Bool, itemCount: Int) -> CGSize {
        if !isReady || itemCount <= 1 {
            return CGSize(width: compactWidth, height: compactHeight)
        }
        let visibleRows = min(itemCount, maxVisibleRows)
        let height = listHeaderHeight + CGFloat(visibleRows) * listRowHeight + listBottomPadding
        return CGSize(width: listWidth, height: height)
    }

    /// 从当前列表中移除已拖走或手动关闭的 URL（按 standardizedFileURL / path 匹配，保持剩余项原顺序）
    public static func removing(_ draggedURLs: [URL], from currentURLs: [URL]) -> [URL] {
        guard !draggedURLs.isEmpty else { return currentURLs }
        let removedPaths = Set(draggedURLs.map { $0.standardizedFileURL.path })
        return currentURLs.filter { !removedPaths.contains($0.standardizedFileURL.path) }
    }

    public static func formatTitle(for names: [String]) -> String {
        guard let first = names.first else { return "接力文件" }
        if names.count == 1 {
            return first
        }
        return "已收到 \(names.count) 个文件"
    }
}
