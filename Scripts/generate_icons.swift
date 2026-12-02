import AppKit
import CoreGraphics
import Foundation

let rootDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let resourcesDir = rootDir.appendingPathComponent("Resources", isDirectory: true)
let assetsDir = rootDir.appendingPathComponent("assets", isDirectory: true)
let winResourcesDir = rootDir.appendingPathComponent("windows/resources", isDirectory: true)

try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: winResourcesDir, withIntermediateDirectories: true)

let optionalSourceImage: NSImage? = CommandLine.arguments.count >= 2
    ? NSImage(contentsOfFile: CommandLine.arguments[1])
    : nil

func drawRadialGlow(
    in ctx: CGContext,
    center: CGPoint,
    radius: CGFloat,
    innerColor: NSColor,
    outerColor: NSColor
) {
    let cs = CGColorSpaceCreateDeviceRGB()
    let colors = [innerColor.cgColor, outerColor.cgColor] as CFArray
    guard let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0]) else { return }
    ctx.drawRadialGradient(
        grad,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: radius,
        options: [.drawsAfterEndLocation]
    )
}

func drawGlassScreenCard(
    in ctx: CGContext,
    rect: CGRect,
    cornerRadius: CGFloat,
    topTint: NSColor,
    bottomTint: NSColor,
    borderTop: NSColor,
    borderBottom: NSColor,
    showWindowDots: Bool,
    accentBarColor: NSColor,
    s: CGFloat
) {
    let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    let cs = CGColorSpaceCreateDeviceRGB()

    // 卡片磨砂玻璃半透明填充
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    if let fillGrad = CGGradient(
        colorsSpace: cs,
        colors: [topTint.cgColor, bottomTint.cgColor] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(
            fillGrad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // 顶部玻璃反光亮带
    let shineRect = CGRect(x: rect.minX, y: rect.maxY - rect.height * 0.24, width: rect.width, height: rect.height * 0.24)
    if let shineGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            NSColor.white.withAlphaComponent(0.22).cgColor,
            NSColor.white.withAlphaComponent(0.02).cgColor
        ] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(
            shineGrad,
            start: CGPoint(x: shineRect.midX, y: shineRect.maxY),
            end: CGPoint(x: shineRect.midX, y: shineRect.minY),
            options: []
        )
    }

    if showWindowDots {
        let dotR = max(1.0, rect.width * 0.022)
        let dotY = rect.maxY - rect.height * 0.11
        let startX = rect.minX + rect.width * 0.085
        let dotColors: [NSColor] = [
            NSColor(srgbRed: 1.0, green: 0.42, blue: 0.42, alpha: 0.85),
            NSColor(srgbRed: 1.0, green: 0.78, blue: 0.30, alpha: 0.85),
            NSColor(srgbRed: 0.32, green: 0.86, blue: 0.56, alpha: 0.85)
        ]
        for (idx, c) in dotColors.enumerated() {
            let cx = startX + CGFloat(idx) * (dotR * 3.1)
            ctx.setFillColor(c.cgColor)
            ctx.fillEllipse(in: CGRect(x: cx - dotR, y: dotY - dotR, width: dotR * 2, height: dotR * 2))
        }
    }

    // 极简抽象 UI 几何色条（表达屏幕内容又不杂乱）
    let pillH = rect.height * 0.07
    let pillY = rect.minY + rect.height * 0.50
    let pillRect = CGRect(x: rect.minX + rect.width * 0.12, y: pillY, width: rect.width * 0.54, height: pillH)
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)
    ctx.setFillColor(accentBarColor.cgColor)
    ctx.addPath(pillPath)
    ctx.fillPath()

    let pill2Rect = CGRect(x: rect.minX + rect.width * 0.12, y: pillY - pillH * 2.1, width: rect.width * 0.36, height: pillH * 0.82)
    let pill2Path = CGPath(roundedRect: pill2Rect, cornerWidth: pillH * 0.4, cornerHeight: pillH * 0.4, transform: nil)
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.16).cgColor)
    ctx.addPath(pill2Path)
    ctx.fillPath()

    ctx.restoreGState()

    // 渐变高光描边
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setLineWidth(max(1.0, s * 0.0042))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    if let strokeGrad = CGGradient(
        colorsSpace: cs,
        colors: [borderTop.cgColor, borderBottom.cgColor] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(
            strokeGrad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }
    ctx.restoreGState()
}

func makeVectorMasterRep(px: Int) -> NSBitmapImageRep {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    nsCtx.imageInterpolation = .high
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext

    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    let inset = s * (92.0 / 1024.0)
    let innerRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = innerRect.width * (190.0 / 840.0)
    let squirclePath = CGPath(roundedRect: innerRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // 外围极微弱投影
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.012),
        blur: s * 0.028,
        color: NSColor.black.withAlphaComponent(0.32).cgColor
    )
    ctx.setFillColor(NSColor(srgbRed: 0.04, green: 0.06, blue: 0.11, alpha: 1.0).cgColor)
    ctx.addPath(squirclePath)
    ctx.fillPath()
    ctx.restoreGState()

    // 超椭圆裁切主体区
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()

    if let customImg = optionalSourceImage {
        customImg.draw(in: innerRect, from: NSRect(origin: .zero, size: customImg.size), operation: .sourceOver, fraction: 1.0)
    } else {
        let cs = CGColorSpaceCreateDeviceRGB()

        // 1. 深邃黑曜石 → 午夜深蓝底色渐变
        if let bgGrad = CGGradient(
            colorsSpace: cs,
            colors: [
                NSColor(srgbRed: 0.035, green: 0.055, blue: 0.105, alpha: 1.0).cgColor,
                NSColor(srgbRed: 0.065, green: 0.105, blue: 0.215, alpha: 1.0).cgColor,
                NSColor(srgbRed: 0.095, green: 0.125, blue: 0.285, alpha: 1.0).cgColor
            ] as CFArray,
            locations: [0.0, 0.55, 1.0]
        ) {
            ctx.drawLinearGradient(
                bgGrad,
                start: CGPoint(x: innerRect.minX, y: innerRect.minY),
                end: CGPoint(x: innerRect.maxX, y: innerRect.maxY),
                options: []
            )
        }

        // 2. 环境光晕（左青蓝 + 右电光靛紫）
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: innerRect.minX + innerRect.width * 0.26, y: innerRect.minY + innerRect.height * 0.62),
            radius: innerRect.width * 0.52,
            innerColor: NSColor(srgbRed: 0.02, green: 0.72, blue: 0.85, alpha: 0.36),
            outerColor: NSColor(srgbRed: 0.02, green: 0.72, blue: 0.85, alpha: 0.0)
        )
        drawRadialGlow(
            in: ctx,
            center: CGPoint(x: innerRect.minX + innerRect.width * 0.76, y: innerRect.minY + innerRect.height * 0.34),
            radius: innerRect.width * 0.54,
            innerColor: NSColor(srgbRed: 0.40, green: 0.42, blue: 0.96, alpha: 0.40),
            outerColor: NSColor(srgbRed: 0.40, green: 0.42, blue: 0.96, alpha: 0.0)
        )

        // 3. 左后方屏幕卡片（冰青磨砂玻璃）
        let iw = innerRect.width
        let ih = innerRect.height
        let leftCard = CGRect(
            x: innerRect.minX + iw * 0.135,
            y: innerRect.minY + ih * 0.315,
            width: iw * 0.47,
            height: ih * 0.42
        )
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * 0.015),
            blur: s * 0.032,
            color: NSColor.black.withAlphaComponent(0.45).cgColor
        )
        ctx.setFillColor(NSColor(srgbRed: 0.05, green: 0.12, blue: 0.22, alpha: 0.55).cgColor)
        let leftShadowPath = CGPath(roundedRect: leftCard, cornerWidth: iw * 0.06, cornerHeight: iw * 0.06, transform: nil)
        ctx.addPath(leftShadowPath)
        ctx.fillPath()
        ctx.restoreGState()

        drawGlassScreenCard(
            in: ctx,
            rect: leftCard,
            cornerRadius: iw * 0.06,
            topTint: NSColor(srgbRed: 0.55, green: 0.88, blue: 0.98, alpha: 0.30),
            bottomTint: NSColor(srgbRed: 0.10, green: 0.36, blue: 0.58, alpha: 0.24),
            borderTop: NSColor(srgbRed: 0.80, green: 0.96, blue: 1.0, alpha: 0.80),
            borderBottom: NSColor(srgbRed: 0.22, green: 0.75, blue: 0.95, alpha: 0.28),
            showWindowDots: true,
            accentBarColor: NSColor(srgbRed: 0.35, green: 0.90, blue: 0.98, alpha: 0.55),
            s: s
        )

        // 4. 右前方屏幕卡片（靛紫蓝磨砂玻璃，带纵深阴影）
        let rightCard = CGRect(
            x: innerRect.minX + iw * 0.395,
            y: innerRect.minY + ih * 0.235,
            width: iw * 0.47,
            height: ih * 0.42
        )
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: -s * 0.012, height: -s * 0.020),
            blur: s * 0.040,
            color: NSColor.black.withAlphaComponent(0.62).cgColor
        )
        ctx.setFillColor(NSColor(srgbRed: 0.09, green: 0.11, blue: 0.28, alpha: 0.78).cgColor)
        let rightShadowPath = CGPath(roundedRect: rightCard, cornerWidth: iw * 0.06, cornerHeight: iw * 0.06, transform: nil)
        ctx.addPath(rightShadowPath)
        ctx.fillPath()
        ctx.restoreGState()

        drawGlassScreenCard(
            in: ctx,
            rect: rightCard,
            cornerRadius: iw * 0.06,
            topTint: NSColor(srgbRed: 0.45, green: 0.52, blue: 0.98, alpha: 0.36),
            bottomTint: NSColor(srgbRed: 0.14, green: 0.20, blue: 0.52, alpha: 0.34),
            borderTop: NSColor(srgbRed: 0.84, green: 0.88, blue: 1.0, alpha: 0.85),
            borderBottom: NSColor(srgbRed: 0.42, green: 0.46, blue: 0.96, alpha: 0.30),
            showWindowDots: true,
            accentBarColor: NSColor(srgbRed: 0.52, green: 0.68, blue: 1.0, alpha: 0.62),
            s: s
        )

        // 5. 跨屏飞跃光弧轨迹
        ctx.saveGState()
        let arcStart = CGPoint(x: leftCard.minX + leftCard.width * 0.36, y: leftCard.midY - ih * 0.02)
        let arcEnd = CGPoint(x: rightCard.minX + rightCard.width * 0.36, y: rightCard.midY + ih * 0.04)
        let arcCtrl = CGPoint(x: (arcStart.x + arcEnd.x) * 0.5, y: max(arcStart.y, arcEnd.y) + ih * 0.11)

        let arcPath = CGMutablePath()
        arcPath.move(to: arcStart)
        arcPath.addQuadCurve(to: arcEnd, control: arcCtrl)
        ctx.addPath(arcPath)
        ctx.setLineCap(.round)
        ctx.setLineWidth(max(2.0, iw * 0.020))
        ctx.setShadow(
            offset: .zero,
            blur: iw * 0.030,
            color: NSColor(srgbRed: 0.22, green: 0.92, blue: 1.0, alpha: 0.95).cgColor
        )
        ctx.setStrokeColor(NSColor(srgbRed: 0.40, green: 0.94, blue: 1.0, alpha: 0.88).cgColor)
        ctx.strokePath()
        ctx.restoreGState()

        // 6. 大号高定立体白色光标箭头（跨越两屏边界光弧终点，视觉核心）
        let tip = CGPoint(x: innerRect.minX + iw * 0.495, y: innerRect.minY + ih * 0.565)
        let scale = (iw / 840.0) * 0.80
        // 经典 macOS 矢量箭头（Y 向上坐标系：tip 向上，向下展开）
        let arrowPoints: [CGPoint] = [
            tip,
            CGPoint(x: tip.x, y: tip.y - 292 * scale),
            CGPoint(x: tip.x + 68 * scale, y: tip.y - 224 * scale),
            CGPoint(x: tip.x + 112 * scale, y: tip.y - 318 * scale),
            CGPoint(x: tip.x + 158 * scale, y: tip.y - 296 * scale),
            CGPoint(x: tip.x + 114 * scale, y: tip.y - 202 * scale),
            CGPoint(x: tip.x + 206 * scale, y: tip.y - 200 * scale)
        ]

        let cursorPath = CGMutablePath()
        cursorPath.addLines(between: arrowPoints)
        cursorPath.closeSubpath()

        // 立体投影
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -18 * scale),
            blur: 28 * scale,
            color: NSColor.black.withAlphaComponent(0.60).cgColor
        )
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.addPath(cursorPath)
        ctx.fillPath()
        ctx.restoreGState()

        // 纯白到微冰银高光渐变填充
        ctx.saveGState()
        ctx.addPath(cursorPath)
        ctx.clip()
        if let curGrad = CGGradient(
            colorsSpace: cs,
            colors: [
                NSColor.white.cgColor,
                NSColor(srgbRed: 0.88, green: 0.94, blue: 1.0, alpha: 1.0).cgColor
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                curGrad,
                start: tip,
                end: CGPoint(x: tip.x + 180 * scale, y: tip.y - 310 * scale),
                options: []
            )
        }
        ctx.restoreGState()

        // 清晰边缘描边
        ctx.saveGState()
        ctx.addPath(cursorPath)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(max(1.0, 5.0 * scale))
        ctx.setStrokeColor(NSColor(srgbRed: 0.14, green: 0.22, blue: 0.42, alpha: 0.55).cgColor)
        ctx.strokePath()
        ctx.restoreGState()
    }

    ctx.restoreGState()

    // 最外层超椭圆细腻玻璃高光内边框
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.setLineWidth(max(1.0, s * (3.0 / 1024.0)))
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
    ctx.strokePath()
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func pngData(px: Int) -> Data {
    let rep = makeVectorMasterRep(px: px)
    return rep.representation(using: .png, properties: [:])!
}

// 1. 主图 Resources/AppIcon.png (1024x1024) 与 assets/icon.png (512x512)
let masterPNG = pngData(px: 1024)
try masterPNG.write(to: resourcesDir.appendingPathComponent("AppIcon.png"))
try pngData(px: 512).write(to: assetsDir.appendingPathComponent("icon.png"))

// 2. macOS .icns
let iconsetParent = FileManager.default.temporaryDirectory.appendingPathComponent("MagicKVMIcon-\(UUID().uuidString)", isDirectory: true)
let iconsetDir = iconsetParent.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

let macSizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]
for (px, filename) in macSizes {
    try pngData(px: px).write(to: iconsetDir.appendingPathComponent(filename))
}

let icnsURL = resourcesDir.appendingPathComponent("AppIcon.icns")
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
if proc.terminationStatus != 0 {
    fputs("iconutil 生成 .icns 失败\n", stderr)
    exit(1)
}
try? FileManager.default.removeItem(at: iconsetParent)

// 3. Windows .ico（标准 ICONDIR + PNG 帧：16, 32, 48, 64, 128, 256）
let winSizes = [16, 32, 48, 64, 128, 256]
let frames: [(Int, Data)] = winSizes.map { ($0, pngData(px: $0)) }

var ico = Data()
func appendUInt16LE(_ v: UInt16) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { ico.append(contentsOf: $0) }
}
func appendUInt32LE(_ v: UInt32) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { ico.append(contentsOf: $0) }
}

// ICONDIR (6 bytes)
appendUInt16LE(0) // Reserved
appendUInt16LE(1) // Type: 1 = ICO
appendUInt16LE(UInt16(frames.count))

var offset = 6 + frames.count * 16
for (sz, data) in frames {
    let dimByte: UInt8 = sz >= 256 ? 0 : UInt8(sz)
    ico.append(dimByte)      // Width
    ico.append(dimByte)      // Height
    ico.append(0)            // ColorCount
    ico.append(0)            // Reserved
    appendUInt16LE(1)        // Planes
    appendUInt16LE(32)       // BitCount
    appendUInt32LE(UInt32(data.count))
    appendUInt32LE(UInt32(offset))
    offset += data.count
}
for (_, data) in frames {
    ico.append(data)
}

try ico.write(to: winResourcesDir.appendingPathComponent("AppIcon.ico"))
print("✅ 图标资源生成完成：Resources/AppIcon.png, Resources/AppIcon.icns, assets/icon.png, windows/resources/AppIcon.ico")
