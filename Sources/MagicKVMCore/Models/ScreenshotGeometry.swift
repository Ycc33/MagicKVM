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

public struct RGBAColor: Sendable, Equatable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public func composite(over background: RGBAColor) -> RGBAColor {
        let a = min(max(alpha, 0.0), 1.0)
        let inv = 1.0 - a
        return RGBAColor(
            red: red * a + background.red * inv,
            green: green * a + background.green * inv,
            blue: blue * a + background.blue * inv,
            alpha: a + background.alpha * inv
        )
    }

    public var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.03928 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    public func contrastRatio(against background: RGBAColor) -> Double {
        let fg = alpha < 0.999 ? composite(over: background) : self
        let l1 = max(fg.relativeLuminance, background.relativeLuminance)
        let l2 = min(fg.relativeLuminance, background.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

/// 截图浮动工具栏浅色 / 深色自适应配色表，确保双模式下图标、禁用态与选中态均具备高对比清晰度
public struct SnipToolbarPalette: Sendable, Equatable {
    public let isDark: Bool
    public let barBackground: RGBAColor
    public let barBorder: RGBAColor
    public let shadowColor: RGBAColor
    public let separator: RGBAColor
    public let iconNormal: RGBAColor
    public let iconHover: RGBAColor
    public let iconActive: RGBAColor
    public let iconDisabled: RGBAColor
    public let iconPrimaryAction: RGBAColor
    public let buttonHoverBg: RGBAColor
    public let buttonActiveBg: RGBAColor
    public let buttonPrimaryBg: RGBAColor
    public let buttonPrimaryHoverBg: RGBAColor
    public let badgeBg: RGBAColor
    public let badgeText: RGBAColor
    public let colorSwatchBorder: RGBAColor
    public let colorSwatchSelectedBorder: RGBAColor

    public static func palette(isDark: Bool) -> SnipToolbarPalette {
        if isDark {
            return SnipToolbarPalette(
                isDark: true,
                barBackground: RGBAColor(red: 0.15, green: 0.16, blue: 0.185, alpha: 0.96),
                barBorder: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.24),
                shadowColor: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.55),
                separator: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22),
                iconNormal: RGBAColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0),
                iconHover: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
                iconActive: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
                iconDisabled: RGBAColor(red: 0.62, green: 0.65, blue: 0.70, alpha: 0.78),
                iconPrimaryAction: RGBAColor(red: 0.36, green: 0.74, blue: 1.0, alpha: 1.0),
                buttonHoverBg: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16),
                buttonActiveBg: RGBAColor(red: 0.06, green: 0.42, blue: 0.88, alpha: 0.95),
                buttonPrimaryBg: RGBAColor(red: 0.125, green: 0.502, blue: 0.969, alpha: 0.22),
                buttonPrimaryHoverBg: RGBAColor(red: 0.125, green: 0.502, blue: 0.969, alpha: 0.36),
                badgeBg: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14),
                badgeText: RGBAColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0),
                colorSwatchBorder: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.32),
                colorSwatchSelectedBorder: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            )
        }
        return SnipToolbarPalette(
            isDark: false,
            barBackground: RGBAColor(red: 0.975, green: 0.98, blue: 0.99, alpha: 0.97),
            barBorder: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.15),
            shadowColor: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.20),
            separator: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.14),
            iconNormal: RGBAColor(red: 0.12, green: 0.135, blue: 0.17, alpha: 1.0),
            iconHover: RGBAColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1.0),
            iconActive: RGBAColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
            iconDisabled: RGBAColor(red: 0.42, green: 0.45, blue: 0.51, alpha: 0.78),
            iconPrimaryAction: RGBAColor(red: 0.03, green: 0.34, blue: 0.80, alpha: 1.0),
            buttonHoverBg: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.08),
            buttonActiveBg: RGBAColor(red: 0.04, green: 0.39, blue: 0.88, alpha: 0.96),
            buttonPrimaryBg: RGBAColor(red: 0.04, green: 0.39, blue: 0.88, alpha: 0.13),
            buttonPrimaryHoverBg: RGBAColor(red: 0.04, green: 0.39, blue: 0.88, alpha: 0.22),
            badgeBg: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.07),
            badgeText: RGBAColor(red: 0.12, green: 0.135, blue: 0.17, alpha: 1.0),
            colorSwatchBorder: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.28),
            colorSwatchSelectedBorder: RGBAColor(red: 0.08, green: 0.46, blue: 0.95, alpha: 1.0)
        )
    }
}
