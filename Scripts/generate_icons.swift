import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift generate_icons.swift <source_image_path>\n", stderr)
    exit(2)
}

let sourcePath = CommandLine.arguments[1]
let rootDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let resourcesDir = rootDir.appendingPathComponent("Resources", isDirectory: true)
let assetsDir = rootDir.appendingPathComponent("assets", isDirectory: true)
let winResourcesDir = rootDir.appendingPathComponent("windows/resources", isDirectory: true)

try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: winResourcesDir, withIntermediateDirectories: true)

guard let sourceImage = NSImage(contentsOfFile: sourcePath) else {
    fputs("无法读取原图: \(sourcePath)\n", stderr)
    exit(1)
}

func makeIconBitmap(px: Int, roundedMask: Bool) -> NSBitmapImageRep {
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
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    ctx.imageInterpolation = .high
    NSGraphicsContext.current = ctx

    NSColor.clear.setFill()
    NSRect(x: 0, y: 0, width: s, height: s).fill()

    if roundedMask {
        // 标准 macOS Big Sur+ 超椭圆网格比例（约 82.0% 内容区 + 22.3% 圆角）
        let inset = s * (92.0 / 1024.0)
        let innerRect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
        let radius = innerRect.width * (188.0 / 840.0)
        let clipPath = NSBezierPath(roundedRect: innerRect, xRadius: radius, yRadius: radius)

        NSGraphicsContext.saveGraphicsState()
        clipPath.addClip()
        // 将原图中心区域微微放大裁切，避免自带边框
        let srcSize = sourceImage.size
        let srcRect = NSRect(origin: .zero, size: srcSize)
        sourceImage.draw(in: innerRect, from: srcRect, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        // 柔和内高光描边提升玻璃立体感
        NSColor.white.withAlphaComponent(0.22).setStroke()
        clipPath.lineWidth = max(1.0, s * (2.5 / 1024.0))
        clipPath.stroke()
    } else {
        sourceImage.draw(
            in: NSRect(x: 0, y: 0, width: s, height: s),
            from: NSRect(origin: .zero, size: sourceImage.size),
            operation: .sourceOver,
            fraction: 1.0
        )
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func pngData(px: Int) -> Data {
    let rep = makeIconBitmap(px: px, roundedMask: true)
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
