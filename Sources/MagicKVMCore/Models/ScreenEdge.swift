import CoreGraphics
import Foundation

/// 描述对端屏幕相对于本机的方位
public enum ScreenEdge: String, Codable, CaseIterable, Sendable {
    case left
    case right
    case top
    case bottom

    /// 对端返回本机时应触发的相反边缘
    public var opposite: ScreenEdge {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }

    public var displayName: String {
        switch self {
        case .left: return "左侧"
        case .right: return "右侧"
        case .top: return "上方"
        case .bottom: return "下方"
        }
    }

    public var symbolName: String {
        switch self {
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        case .top: return "arrow.up"
        case .bottom: return "arrow.down"
        }
    }
}

/// 纯几何辅助方法，全部使用 Quartz 全局坐标系（主屏左上角为原点，X 向右增大，Y 向下增大）
public enum ScreenGeometry {
    /// 判断光标移动是否穿越指定边缘；若穿越则返回 [0.0, 1.0] 归一化交叉轴坐标
    public static func checkEdgeCrossing(
        point: CGPoint,
        delta: CGVector,
        bounds: CGRect,
        activeEdge: ScreenEdge,
        tolerance: CGFloat = 1.0
    ) -> Double? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        switch activeEdge {
        case .left:
            guard delta.dx < 0, point.x <= bounds.minX + tolerance else { return nil }
            return clamp01((point.y - bounds.minY) / bounds.height)
        case .right:
            guard delta.dx > 0, point.x >= bounds.maxX - tolerance else { return nil }
            return clamp01((point.y - bounds.minY) / bounds.height)
        case .top:
            guard delta.dy < 0, point.y <= bounds.minY + tolerance else { return nil }
            return clamp01((point.x - bounds.minX) / bounds.width)
        case .bottom:
            guard delta.dy > 0, point.y >= bounds.maxY - tolerance else { return nil }
            return clamp01((point.x - bounds.minX) / bounds.width)
        }
    }

    /// 根据进入边缘与归一化偏移量，计算落入目标屏幕的初始光标点（内缩 inset 避免立即二次穿越）
    public static func entryPoint(
        on edge: ScreenEdge,
        normalizedOffset: Double,
        bounds: CGRect,
        inset: CGFloat = 3.0
    ) -> CGPoint {
        let clamped = clamp01(normalizedOffset)
        let safeInsetX = min(inset, max(0, bounds.width * 0.25))
        let safeInsetY = min(inset, max(0, bounds.height * 0.25))

        switch edge {
        case .left:
            let y = bounds.minY + CGFloat(clamped) * bounds.height
            return CGPoint(
                x: bounds.minX + safeInsetX,
                y: min(max(y, bounds.minY + 1), bounds.maxY - 1)
            )
        case .right:
            let y = bounds.minY + CGFloat(clamped) * bounds.height
            return CGPoint(
                x: bounds.maxX - safeInsetX,
                y: min(max(y, bounds.minY + 1), bounds.maxY - 1)
            )
        case .top:
            let x = bounds.minX + CGFloat(clamped) * bounds.width
            return CGPoint(
                x: min(max(x, bounds.minX + 1), bounds.maxX - 1),
                y: bounds.minY + safeInsetY
            )
        case .bottom:
            let x = bounds.minX + CGFloat(clamped) * bounds.width
            return CGPoint(
                x: min(max(x, bounds.minX + 1), bounds.maxX - 1),
                y: bounds.maxY - safeInsetY
            )
        }
    }

    /// 判断光标是否处于某边缘 threshold 距离内（用于边缘拖拽投送热区感应）
    public static func isNearEdge(
        point: CGPoint,
        bounds: CGRect,
        edge: ScreenEdge,
        threshold: CGFloat
    ) -> Bool {
        guard bounds.width > 0, bounds.height > 0 else { return false }
        switch edge {
        case .left:
            return point.x <= bounds.minX + threshold
                && point.y >= bounds.minY - threshold
                && point.y <= bounds.maxY + threshold
        case .right:
            return point.x >= bounds.maxX - threshold
                && point.y >= bounds.minY - threshold
                && point.y <= bounds.maxY + threshold
        case .top:
            return point.y <= bounds.minY + threshold
                && point.x >= bounds.minX - threshold
                && point.x <= bounds.maxX + threshold
        case .bottom:
            return point.y >= bounds.maxY - threshold
                && point.x >= bounds.minX - threshold
                && point.x <= bounds.maxX + threshold
        }
    }

    /// 将点钳制在屏幕边界内
    public static func clampPoint(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return point }
        return CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX - 0.5),
            y: min(max(point.y, bounds.minY), bounds.maxY - 0.5)
        )
    }

    /// 计算从机退出控制时的安全光标收纳点：停靠到右边缘最末像素列（使标准箭头主体落出屏幕外），
    /// 并上下留出 64pt 安全边距避免误触 macOS 四角触发角（Hot Corners）。
    public static func safeSlaveHidePoint(from point: CGPoint, in unionBounds: CGRect) -> CGPoint {
        let hideX = max(unionBounds.minX, unionBounds.maxX - 1.0)
        guard unionBounds.height > 128.0 else {
            return CGPoint(x: hideX, y: unionBounds.midY)
        }
        let minY = unionBounds.minY + 64.0
        let maxY = unionBounds.maxY - 64.0
        let clampedY = min(max(point.y, minY), maxY)
        return CGPoint(x: hideX, y: clampedY)
    }

    private static func clamp01(_ value: Double) -> Double {
        min(max(value, 0.0), 1.0)
    }
}

/// 过滤由 CGWarpMouseCursorPosition 归位中心引起的合成假位移，保留真实鼠标位移
public enum WarpDeltaFilter {
    public static func shouldSuppress(
        dx: Double,
        dy: Double,
        eventLocation: CGPoint,
        parkPoint: CGPoint,
        warpOrigin: CGPoint
    ) -> Bool {
        let mag = hypot(dx, dy)
        let atPark = abs(eventLocation.x - parkPoint.x) <= 4.0 && abs(eventLocation.y - parkPoint.y) <= 4.0
        if atPark && mag > 80.0 {
            return true
        }
        guard mag >= 20.0 else { return false }
        let expectedDX = Double(parkPoint.x - warpOrigin.x)
        let expectedDY = Double(parkPoint.y - warpOrigin.y)
        guard hypot(expectedDX, expectedDY) >= 20.0 else { return false }
        let tolX = max(24.0, abs(expectedDX) * 0.35)
        let tolY = max(24.0, abs(expectedDY) * 0.35)
        return abs(dx - expectedDX) <= tolX && abs(dy - expectedDY) <= tolY
    }
}
