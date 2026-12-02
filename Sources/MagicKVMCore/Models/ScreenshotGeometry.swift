import CoreGraphics
import Foundation

/// 截图窗口识别过滤与 Shift 辅助角度/比例约束的纯几何算法，供 macOS UI 与单元测试共享。
public enum ScreenshotGeometry {
    private static let ignoredSystemOwners: Set<String> = [
        "Window Server",
        "Wallpaper",
        "WindowManager",
        "Dock",
        "程序坞",
        "Control Center",
        "控制中心",
        "Notification Center",
        "通知中心"
    ]

    /// 判断窗口是否属于应被截图自动捕获的真实应用窗口。
    ///
    /// - 严格限定 `layer == 0`（`kCGNormalWindowLevel`），天然过滤掉中文 macOS 上
    ///   `layer=20` 的全屏 `"程序坞"` 遮罩、菜单栏（layer 24）、状态浮层与桌面壁纸。
    public static func shouldIncludeApplicationWindow(
        layer: Int,
        alpha: Double,
        ownerName: String,
        title: String,
        localRect: CGRect,
        screenSize: CGSize
    ) -> Bool {
        guard layer == 0, alpha > 0.01 else {
            return false
        }
        guard localRect.width >= 24, localRect.height >= 24 else {
            return false
        }
        guard !ownerName.isEmpty, !ignoredSystemOwners.contains(ownerName) else {
            return false
        }
        if (ownerName == "Finder" || ownerName == "访达"),
           title.isEmpty,
           localRect.width >= screenSize.width - 2,
           localRect.height >= screenSize.height - 2 {
            return false
        }
        return true
    }

    /// 按住 Shift 绘制箭头/直线时，将终点吸附到最近的 8 个 45° 标准方向
    /// （0°、45°、90°、135°、180°、-135°、-90°、-45°）。
    public static func snapLineEnd(from start: CGPoint, to current: CGPoint) -> CGPoint {
        let dx = current.x - start.x
        let dy = current.y - start.y
        let dist = hypot(dx, dy)
        guard dist >= 1.0 else {
            return current
        }

        let sectorFloat = (atan2(dy, dx) / (CGFloat.pi / 4.0)).rounded()
        var sector = Int(sectorFloat) % 8
        if sector < 0 { sector += 8 }

        switch sector {
        case 0, 4:
            // 水平直线（0° 或 180°）
            return CGPoint(x: current.x, y: start.y)
        case 2, 6:
            // 垂直直线（90° 或 -90°）
            return CGPoint(x: start.x, y: current.y)
        default:
            // 45° 对角线（1: 45°, 3: 135°, 5: -135°, 7: -45°）
            let sx: CGFloat = (sector == 1 || sector == 7) ? 1.0 : -1.0
            let sy: CGFloat = (sector == 1 || sector == 3) ? 1.0 : -1.0
            let proj = max(0, (dx * sx + dy * sy) * 0.5)
            return CGPoint(x: start.x + sx * proj, y: start.y + sy * proj)
        }
    }

    /// 按住 Shift 绘制矩形或椭圆时，约束为等边正方形或正圆。
    public static func constrainSquareEnd(from start: CGPoint, to current: CGPoint) -> CGPoint {
        let dx = current.x - start.x
        let dy = current.y - start.y
        let side = max(abs(dx), abs(dy))
        let sx: CGFloat = dx >= 0 ? 1.0 : -1.0
        let sy: CGFloat = dy >= 0 ? 1.0 : -1.0
        return CGPoint(x: start.x + sx * side, y: start.y + sy * side)
    }

    public static let minTextFontSize: CGFloat = 12.0
    public static let maxTextFontSize: CGFloat = 96.0
    public static let textFontStep: CGFloat = 2.0

    /// 按滚轮步进调节标注文字字号（每步 ±2 pt，安全钳位在 12...96 pt）
    public static func adjustedTextFontSize(current: CGFloat, steps: Int) -> CGFloat {
        let next = (current + CGFloat(steps) * textFontStep).rounded()
        return min(max(next, minTextFontSize), maxTextFontSize)
    }

    /// 判断键盘事件是否命中截图快捷键（自动忽略 `.maskSecondaryFn` 等功能键附加位，
    /// 解决 macOS 笔记本/外接键盘按 F1 附带 `.function` 标志或从机远控注入时热键失灵的问题）。
    public static func isScreenshotHotkey(
        keyCode: UInt16,
        cgFlagsRaw: UInt64,
        f1Enabled: Bool,
        cmdShiftEnabled: Bool
    ) -> Bool {
        let flags = CGEventFlags(rawValue: cgFlagsRaw)
        let ctrl = flags.contains(.maskControl)
        let alt = flags.contains(.maskAlternate)
        let cmd = flags.contains(.maskCommand)
        let shift = flags.contains(.maskShift)

        if keyCode == 0 && ctrl && alt && !cmd {
            return true
        }
        if cmdShiftEnabled && keyCode == 0 && cmd && shift && !ctrl && !alt {
            return true
        }
        if f1Enabled && keyCode == 122 && !ctrl && !alt && !cmd && !shift {
            return true
        }
        return false
    }
}
