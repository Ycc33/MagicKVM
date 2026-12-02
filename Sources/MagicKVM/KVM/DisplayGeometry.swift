import AppKit
import CoreGraphics
import Foundation
import MagicKVMCore

/// 负责查询 macOS 活跃显示器边界（Quartz 全局坐标系）并提供 Quartz <-> AppKit 坐标转换
@MainActor
public final class DisplayGeometry {
    public private(set) var mainDisplayBounds: CGRect = .zero
    public private(set) var unionDisplayBounds: CGRect = .zero
    public private(set) var activeDisplayBounds: [CGRect] = []

    private var screenObserver: NSObjectProtocol?

    public init() {
        refresh()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    deinit {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func refresh() {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            let fallback = CGDisplayBounds(CGMainDisplayID())
            mainDisplayBounds = fallback
            unionDisplayBounds = fallback
            activeDisplayBounds = [fallback]
            return
        }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else {
            let fallback = CGDisplayBounds(CGMainDisplayID())
            mainDisplayBounds = fallback
            unionDisplayBounds = fallback
            activeDisplayBounds = [fallback]
            return
        }

        let boundsList = displays.prefix(Int(displayCount)).map { CGDisplayBounds($0) }
        mainDisplayBounds = CGDisplayBounds(CGMainDisplayID())
        activeDisplayBounds = boundsList
        unionDisplayBounds = boundsList.reduce(CGRect.null) { partial, next in
            partial.union(next)
        }
    }

    /// 查找包含指定 Quartz 坐标点的显示器边界，找不到则返回主显示器边界
    public func displayBounds(containing point: CGPoint) -> CGRect {
        if let match = activeDisplayBounds.first(where: { $0.contains(point) }) {
            return match
        }
        return mainDisplayBounds
    }

    /// 将点钳制在活跃显示器集合内（优先保留当前所在屏幕或最近屏幕）
    public func clampToActiveDisplays(_ point: CGPoint) -> CGPoint {
        if activeDisplayBounds.contains(where: { $0.contains(point) }) {
            return point
        }
        // 找到距离最近的显示器并钳制进去，避免多屏非矩形排列出现死角
        var bestBounds = mainDisplayBounds
        var bestDist = CGFloat.greatestFiniteMagnitude
        for rect in activeDisplayBounds {
            let clamped = ScreenGeometry.clampPoint(point, to: rect)
            let dx = clamped.x - point.x
            let dy = clamped.y - point.y
            let dist = dx * dx + dy * dy
            if dist < bestDist {
                bestDist = dist
                bestBounds = rect
            }
        }
        return ScreenGeometry.clampPoint(point, to: bestBounds)
    }

    /// 将 Quartz 全局坐标矩形（左上角原点，Y 向下）转换为 AppKit 屏幕坐标矩形（主屏左下角原点，Y 向上）
    public func quartzToAppKitRect(_ quartzRect: CGRect) -> NSRect {
        let mainHeight = mainDisplayBounds.height > 0 ? mainDisplayBounds.height : (NSScreen.main?.frame.height ?? 0)
        let appKitY = mainHeight - quartzRect.maxY
        return NSRect(
            x: quartzRect.origin.x,
            y: appKitY,
            width: quartzRect.width,
            height: quartzRect.height
        )
    }
}
