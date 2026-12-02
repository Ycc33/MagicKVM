import AppKit
import CoreGraphics
import Foundation

public enum AnnotationTool: String, CaseIterable, Sendable {
    case select
    case rect
    case ellipse
    case arrow
    case pen
    case mosaic
    case text

    public var title: String {
        switch self {
        case .select: return "选区"
        case .rect: return "矩形"
        case .ellipse: return "椭圆"
        case .arrow: return "箭头"
        case .pen: return "画笔"
        case .mosaic: return "马赛克"
        case .text: return "文字"
        }
    }

    public var symbolName: String {
        switch self {
        case .select: return "rectangle.dashed"
        case .rect: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "pencil.tip"
        case .mosaic: return "checkerboard.rectangle"
        case .text: return "textformat"
        }
    }
}

public struct AnnotationColorPreset: Equatable, Sendable {
    public let name: String
    public let red: CGFloat
    public let green: CGFloat
    public let blue: CGFloat

    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
    }

    public static let presets: [AnnotationColorPreset] = [
        AnnotationColorPreset(name: "红", red: 0.96, green: 0.24, blue: 0.24),
        AnnotationColorPreset(name: "橙", red: 0.98, green: 0.58, blue: 0.14),
        AnnotationColorPreset(name: "黄", red: 0.98, green: 0.84, blue: 0.16),
        AnnotationColorPreset(name: "绿", red: 0.18, green: 0.82, blue: 0.42),
        AnnotationColorPreset(name: "蓝", red: 0.18, green: 0.56, blue: 0.98),
        AnnotationColorPreset(name: "白", red: 0.98, green: 0.98, blue: 0.98)
    ]
}

/// 单个标注条目（坐标均使用相对于截图覆盖视图的左下角原点 point 坐标）
public enum AnnotationItem: Equatable, Sendable {
    case rect(origin: CGPoint, end: CGPoint, color: AnnotationColorPreset, lineWidth: CGFloat)
    case ellipse(origin: CGPoint, end: CGPoint, color: AnnotationColorPreset, lineWidth: CGFloat)
    case arrow(start: CGPoint, end: CGPoint, color: AnnotationColorPreset, lineWidth: CGFloat)
    case pen(points: [CGPoint], color: AnnotationColorPreset, lineWidth: CGFloat)
    case mosaic(points: [CGPoint], brushRadius: CGFloat)
    case text(content: String, position: CGPoint, color: AnnotationColorPreset, fontSize: CGFloat)
}

public enum AnnotationRenderer {
    /// 将选区内的原图与所有标注合成为高清 PNG Data 与逻辑尺寸 NSImage
    public static func renderCroppedPNG(
        sourceCGImage: CGImage,
        viewSize: CGSize,
        selectionRect: CGRect,
        annotations: [AnnotationItem]
    ) -> (image: NSImage, pngData: Data)? {
        guard viewSize.width > 0, viewSize.height > 0,
              selectionRect.width >= 2, selectionRect.height >= 2
        else {
            return nil
        }

        let scaleX = CGFloat(sourceCGImage.width) / viewSize.width
        let scaleY = CGFloat(sourceCGImage.height) / viewSize.height

        // View 坐标为左下角原点（Y 向上），CGImage 像素坐标为左上角原点（Y 向下）
        let pixelCropRect = CGRect(
            x: (selectionRect.minX * scaleX).rounded(),
            y: ((viewSize.height - selectionRect.maxY) * scaleY).rounded(),
            width: max(1, (selectionRect.width * scaleX).rounded()),
            height: max(1, (selectionRect.height * scaleY).rounded())
        ).intersection(CGRect(x: 0, y: 0, width: sourceCGImage.width, height: sourceCGImage.height))

        guard pixelCropRect.width >= 1, pixelCropRect.height >= 1,
              let croppedCG = sourceCGImage.cropping(to: pixelCropRect)
        else {
            return nil
        }

        let pxW = croppedCG.width
        let pxH = croppedCG.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        // 先绘制裁剪后的底层高清原图（CGContext 默认原点在左下角，Y 向上，恰好与 NSView 方向一致）
        ctx.draw(croppedCG, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))

        // 先执行马赛克像素打码（必须在矢量图形之下）
        let mosaicItems = annotations.compactMap { item -> ([CGPoint], CGFloat)? in
            if case .mosaic(let pts, let radius) = item { return (pts, radius) }
            return nil
        }
        if !mosaicItems.isEmpty, let buffer = ctx.data {
            applyMosaic(
                buffer: buffer.assumingMemoryBound(to: UInt8.self),
                width: pxW,
                height: pxH,
                bytesPerRow: ctx.bytesPerRow,
                selectionOrigin: selectionRect.origin,
                scaleX: scaleX,
                scaleY: scaleY,
                strokes: mosaicItems
            )
        }

        // 将坐标系映射到相对于选区左下角的逻辑点空间，绘制高保真矢量标注与文字
        ctx.saveGState()
        ctx.scaleBy(x: scaleX, y: scaleY)
        ctx.translateBy(x: -selectionRect.minX, y: -selectionRect.minY)

        for item in annotations {
            drawVectorAnnotation(item, in: ctx)
        }
        ctx.restoreGState()

        guard let finalCG = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: finalCG)
        rep.size = selectionRect.size
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            return nil
        }
        let nsImage = NSImage(cgImage: finalCG, size: selectionRect.size)
        return (nsImage, pngData)
    }

    /// 在屏幕实时预览阶段绘制矢量标注（马赛克也会按原图预览块渲染）
    public static func drawPreviewAnnotation(
        _ item: AnnotationItem,
        in ctx: CGContext,
        sourceCGImage: CGImage?,
        viewSize: CGSize
    ) {
        if case .mosaic(let pts, let radius) = item {
            guard let sourceCGImage, viewSize.width > 0, viewSize.height > 0 else { return }
            let scaleX = CGFloat(sourceCGImage.width) / viewSize.width
            let scaleY = CGFloat(sourceCGImage.height) / viewSize.height
            let blockPt: CGFloat = 10.0
            let half = radius
            var visited = Set<Int64>()
            for pt in pts {
                let minBX = Int(floor((pt.x - half) / blockPt))
                let maxBX = Int(floor((pt.x + half) / blockPt))
                let minBY = Int(floor((pt.y - half) / blockPt))
                let maxBY = Int(floor((pt.y + half) / blockPt))
                for bx in minBX...maxBX {
                    for by in minBY...maxBY {
                        let key = (Int64(bx) << 32) ^ Int64(Int32(by))
                        if visited.contains(key) { continue }
                        visited.insert(key)
                        let rectPt = CGRect(
                            x: CGFloat(bx) * blockPt,
                            y: CGFloat(by) * blockPt,
                            width: blockPt,
                            height: blockPt
                        )
                        let pxX = min(max(Int((rectPt.midX * scaleX).rounded()), 0), sourceCGImage.width - 1)
                        let pxY = min(max(Int(((viewSize.height - rectPt.midY) * scaleY).rounded()), 0), sourceCGImage.height - 1)
                        if let sample = samplePixelColor(cgImage: sourceCGImage, x: pxX, y: pxY) {
                            ctx.setFillColor(sample)
                            ctx.fill(rectPt)
                        }
                    }
                }
            }
            return
        }

        drawVectorAnnotation(item, in: ctx)
    }

    public static func drawVectorAnnotation(_ item: AnnotationItem, in ctx: CGContext) {
        switch item {
        case .rect(let origin, let end, let color, let width):
            let r = normalizedRect(from: origin, to: end)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(width)
            ctx.setLineJoin(.round)
            ctx.stroke(r)

        case .ellipse(let origin, let end, let color, let width):
            let r = normalizedRect(from: origin, to: end)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(width)
            ctx.strokeEllipse(in: r)

        case .arrow(let start, let end, let color, let width):
            drawArrow(from: start, to: end, color: color.cgColor, lineWidth: width, in: ctx)

        case .pen(let points, let color, let width):
            guard points.count >= 2 else { return }
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(width)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.beginPath()
            ctx.move(to: points[0])
            for pt in points.dropFirst() {
                ctx.addLine(to: pt)
            }
            ctx.strokePath()

        case .mosaic:
            break

        case .text(let content, let position, let color, let fontSize):
            guard !content.isEmpty else { return }
            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.current = nsCtx
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.75)
            shadow.shadowBlurRadius = 2.5
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: color.nsColor,
                .shadow: shadow
            ]
            let attrStr = NSAttributedString(string: content, attributes: attrs)
            attrStr.draw(at: position)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    public static func normalizedRect(from p1: CGPoint, to p2: CGPoint) -> CGRect {
        CGRect(
            x: min(p1.x, p2.x),
            y: min(p1.y, p2.y),
            width: abs(p2.x - p1.x),
            height: abs(p2.y - p1.y)
        )
    }

    private static func drawArrow(from start: CGPoint, to end: CGPoint, color: CGColor, lineWidth: CGFloat, in ctx: CGContext) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = hypot(dx, dy)
        guard len >= 2 else { return }

        let angle = atan2(dy, dx)
        let headLen = min(len * 0.45, max(14.0, lineWidth * 4.5))
        let headWidth = headLen * 0.72
        let shaftEnd = CGPoint(
            x: end.x - cos(angle) * headLen * 0.72,
            y: end.y - sin(angle) * headLen * 0.72
        )

        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: start)
        ctx.addLine(to: shaftEnd)
        ctx.strokePath()

        let leftWing = CGPoint(
            x: end.x - cos(angle) * headLen + sin(angle) * (headWidth * 0.5),
            y: end.y - sin(angle) * headLen - cos(angle) * (headWidth * 0.5)
        )
        let rightWing = CGPoint(
            x: end.x - cos(angle) * headLen - sin(angle) * (headWidth * 0.5),
            y: end.y - sin(angle) * headLen + cos(angle) * (headWidth * 0.5)
        )
        ctx.setFillColor(color)
        ctx.beginPath()
        ctx.move(to: end)
        ctx.addLine(to: leftWing)
        ctx.addLine(to: rightWing)
        ctx.closePath()
        ctx.fillPath()
    }

    private static func applyMosaic(
        buffer: UnsafeMutablePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        selectionOrigin: CGPoint,
        scaleX: CGFloat,
        scaleY: CGFloat,
        strokes: [([CGPoint], CGFloat)]
    ) {
        let blockSize = max(8, Int((10.0 * scaleX).rounded()))
        var maskedBlocks = Set<Int64>()

        for (points, radiusPt) in strokes {
            let radiusPx = radiusPt * scaleX
            for pt in points {
                let cx = Int(((pt.x - selectionOrigin.x) * scaleX).rounded())
                // CGContext data 内存第 0 行在顶部（与 CoreGraphics 像素排布一致）
                let cyFromBottom = Int(((pt.y - selectionOrigin.y) * scaleY).rounded())
                let cy = height - 1 - cyFromBottom

                let minBX = max(0, (cx - Int(radiusPx)) / blockSize)
                let maxBX = min((width - 1) / blockSize, (cx + Int(radiusPx)) / blockSize)
                let minBY = max(0, (cy - Int(radiusPx)) / blockSize)
                let maxBY = min((height - 1) / blockSize, (cy + Int(radiusPx)) / blockSize)
                guard minBX <= maxBX, minBY <= maxBY else { continue }

                for bx in minBX...maxBX {
                    for by in minBY...maxBY {
                        let key = (Int64(bx) << 32) | Int64(by)
                        if maskedBlocks.contains(key) { continue }
                        maskedBlocks.insert(key)

                        let x0 = bx * blockSize
                        let y0 = by * blockSize
                        let x1 = min(width, x0 + blockSize)
                        let y1 = min(height, y0 + blockSize)
                        guard x0 < x1, y0 < y1 else { continue }

                        var sumR = 0, sumG = 0, sumB = 0, sumA = 0, count = 0
                        for y in y0..<y1 {
                            let rowPtr = buffer + y * bytesPerRow
                            for x in x0..<x1 {
                                let p = rowPtr + x * 4
                                sumR += Int(p[0])
                                sumG += Int(p[1])
                                sumB += Int(p[2])
                                sumA += Int(p[3])
                                count += 1
                            }
                        }
                        guard count > 0 else { continue }
                        let avgR = UInt8(sumR / count)
                        let avgG = UInt8(sumG / count)
                        let avgB = UInt8(sumB / count)
                        let avgA = UInt8(sumA / count)
                        for y in y0..<y1 {
                            let rowPtr = buffer + y * bytesPerRow
                            for x in x0..<x1 {
                                let p = rowPtr + x * 4
                                p[0] = avgR
                                p[1] = avgG
                                p[2] = avgB
                                p[3] = avgA
                            }
                        }
                    }
                }
            }
        }
    }

    private static func samplePixelColor(cgImage: CGImage, x: Int, y: Int) -> CGColor? {
        guard let provider = cgImage.dataProvider, let data = provider.data else { return nil }
        guard let ptr = CFDataGetBytePtr(data) else { return nil }
        let bpp = cgImage.bitsPerPixel / 8
        let bpr = cgImage.bytesPerRow
        guard bpp >= 4 else { return nil }
        let offset = y * bpr + x * bpp
        let length = CFDataGetLength(data)
        guard offset + 4 <= length else { return nil }

        // 常见 BGRA8888 (little-endian) 与 RGBA8888 兼容提取
        let info = cgImage.bitmapInfo
        let isLittle = info.contains(.byteOrder32Little)
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        if isLittle {
            b = CGFloat(ptr[offset]) / 255.0
            g = CGFloat(ptr[offset + 1]) / 255.0
            r = CGFloat(ptr[offset + 2]) / 255.0
        } else {
            r = CGFloat(ptr[offset]) / 255.0
            g = CGFloat(ptr[offset + 1]) / 255.0
            b = CGFloat(ptr[offset + 2]) / 255.0
        }
        return CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}
