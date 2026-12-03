import AppKit
import MagicKVMCore

public enum StatusBarVisualState: Hashable, Sendable {
    case disconnected
    case connecting
    case connected
    case controllingPeer
    case controlledByPeer
    case error

    public init(sessionState: NetworkSessionState, role: KVMControlRole) {
        switch role {
        case .controllingPeer:
            self = .controllingPeer
        case .controlledByPeer:
            self = .controlledByPeer
        case .idle:
            switch sessionState {
            case .connected:
                self = .connected
            case .connecting, .awaitingPairing:
                self = .connecting
            case .error:
                self = .error
            case .idle:
                self = .disconnected
            }
        }
    }
}

/// 高精度 macOS 菜单栏矢量模板图标渲染器（Apple Continuity 级通透线框美学，自动适配深浅色模式与 Retina 缩放）
@MainActor
public enum StatusBarIconRenderer {
    public static let iconSize = NSSize(width: 22, height: 18)
    private static var cache: [StatusBarVisualState: NSImage] = [:]

    public static func image(state: NetworkSessionState, role: KVMControlRole) -> NSImage {
        let visual = StatusBarVisualState(sessionState: sessionStateOrIdle(state), role: role)
        return image(for: visual)
    }

    private static func sessionStateOrIdle(_ state: NetworkSessionState) -> NetworkSessionState {
        state
    }

    public static func image(for state: StatusBarVisualState) -> NSImage {
        if let cached = cache[state] {
            return cached
        }
        let img = NSImage(size: iconSize, flipped: false) { _ in
            draw(state: state)
            return true
        }
        img.isTemplate = true
        cache[state] = img
        return img
    }

    private static func draw(state: StatusBarVisualState) {
        let leftRect = NSRect(x: 1.4, y: 4.1, width: 8.2, height: 9.8)
        let rightRect = NSRect(x: 12.4, y: 4.1, width: 8.2, height: 9.8)

        switch state {
        case .disconnected:
            strokeScreen(leftRect, alpha: 0.88, openSide: nil, lineWidth: 1.45)
            strokeScreen(rightRect, alpha: 0.36, openSide: nil, lineWidth: 1.35)
            strokeBaseStand(xCenter: leftRect.midX, y: 2.35, halfWidth: 2.2, alpha: 0.72)

        case .connecting:
            strokeScreen(leftRect, alpha: 0.58, openSide: .maxX, lineWidth: 1.45)
            strokeScreen(rightRect, alpha: 0.58, openSide: .minX, lineWidth: 1.45)
            drawDot(center: NSPoint(x: 9.3, y: 9.0), radius: 1.05, alpha: 0.75)
            drawDot(center: NSPoint(x: 11.0, y: 9.0), radius: 1.25, alpha: 1.0)
            drawDot(center: NSPoint(x: 12.7, y: 9.0), radius: 1.05, alpha: 0.75)

        case .connected:
            // 左右双屏内侧做极简缺口呼吸感，中央悬浮锐利四芒星桥接光点，轻盈高级不厚重
            strokeScreen(leftRect, alpha: 0.92, openSide: .maxX, lineWidth: 1.5)
            strokeScreen(rightRect, alpha: 0.92, openSide: .minX, lineWidth: 1.5)
            drawPortalSpark(center: NSPoint(x: 11.0, y: 9.0), outerRadius: 3.35, innerRadius: 0.88, alpha: 1.0)

        case .controllingPeer:
            strokeScreen(leftRect, alpha: 0.36, openSide: .maxX, lineWidth: 1.35)
            strokeScreen(rightRect, alpha: 0.96, openSide: .minX, lineWidth: 1.55)
            drawCrossingArrow(pointingRight: true, alpha: 1.0)

        case .controlledByPeer:
            strokeScreen(leftRect, alpha: 0.96, openSide: .maxX, lineWidth: 1.55)
            strokeScreen(rightRect, alpha: 0.36, openSide: .minX, lineWidth: 1.35)
            drawCrossingArrow(pointingRight: false, alpha: 1.0)

        case .error:
            strokeScreen(leftRect, alpha: 0.42, openSide: .maxX, lineWidth: 1.4)
            strokeScreen(rightRect, alpha: 0.42, openSide: .minX, lineWidth: 1.4)
            drawErrorMark(centerX: 11.0, alpha: 1.0)
        }
    }

    private static func strokeScreen(
        _ rect: NSRect,
        alpha: CGFloat,
        openSide: NSRectEdge?,
        lineWidth: CGFloat
    ) {
        let r: CGFloat = 2.0
        let path = NSBezierPath()
        let minX = rect.minX
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY

        if let openSide {
            let gapHalf: CGFloat = 2.4
            let midY = rect.midY
            switch openSide {
            case .maxX:
                path.move(to: NSPoint(x: maxX, y: midY + gapHalf))
                path.line(to: NSPoint(x: maxX, y: maxY - r))
                path.appendArc(withCenter: NSPoint(x: maxX - r, y: maxY - r), radius: r, startAngle: 0, endAngle: 90)
                path.line(to: NSPoint(x: minX + r, y: maxY))
                path.appendArc(withCenter: NSPoint(x: minX + r, y: maxY - r), radius: r, startAngle: 90, endAngle: 180)
                path.line(to: NSPoint(x: minX, y: minY + r))
                path.appendArc(withCenter: NSPoint(x: minX + r, y: minY + r), radius: r, startAngle: 180, endAngle: 270)
                path.line(to: NSPoint(x: maxX - r, y: minY))
                path.appendArc(withCenter: NSPoint(x: maxX - r, y: minY + r), radius: r, startAngle: 270, endAngle: 360)
                path.line(to: NSPoint(x: maxX, y: midY - gapHalf))
            case .minX:
                path.move(to: NSPoint(x: minX, y: midY - gapHalf))
                path.line(to: NSPoint(x: minX, y: minY + r))
                path.appendArc(withCenter: NSPoint(x: minX + r, y: minY + r), radius: r, startAngle: 180, endAngle: 270)
                path.line(to: NSPoint(x: maxX - r, y: minY))
                path.appendArc(withCenter: NSPoint(x: maxX - r, y: minY + r), radius: r, startAngle: 270, endAngle: 360)
                path.line(to: NSPoint(x: maxX, y: maxY - r))
                path.appendArc(withCenter: NSPoint(x: maxX - r, y: maxY - r), radius: r, startAngle: 0, endAngle: 90)
                path.line(to: NSPoint(x: minX + r, y: maxY))
                path.appendArc(withCenter: NSPoint(x: minX + r, y: maxY - r), radius: r, startAngle: 90, endAngle: 180)
                path.line(to: NSPoint(x: minX, y: midY + gapHalf))
            default:
                path.appendRoundedRect(rect, xRadius: r, yRadius: r)
            }
        } else {
            path.appendRoundedRect(rect, xRadius: r, yRadius: r)
        }

        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.black.withAlphaComponent(alpha).setStroke()
        path.stroke()
    }

    private static func strokeBaseStand(xCenter: CGFloat, y: CGFloat, halfWidth: CGFloat, alpha: CGFloat) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: xCenter - halfWidth, y: y))
        path.line(to: NSPoint(x: xCenter + halfWidth, y: y))
        path.lineWidth = 1.35
        path.lineCapStyle = .round
        NSColor.black.withAlphaComponent(alpha).setStroke()
        path.stroke()
    }

    private static func drawPortalSpark(center: NSPoint, outerRadius: CGFloat, innerRadius: CGFloat, alpha: CGFloat) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: center.x, y: center.y + outerRadius))
        path.curve(
            to: NSPoint(x: center.x + outerRadius, y: center.y),
            controlPoint1: NSPoint(x: center.x + innerRadius * 0.55, y: center.y + innerRadius),
            controlPoint2: NSPoint(x: center.x + innerRadius, y: center.y + innerRadius * 0.55)
        )
        path.curve(
            to: NSPoint(x: center.x, y: center.y - outerRadius),
            controlPoint1: NSPoint(x: center.x + innerRadius, y: center.y - innerRadius * 0.55),
            controlPoint2: NSPoint(x: center.x + innerRadius * 0.55, y: center.y - innerRadius)
        )
        path.curve(
            to: NSPoint(x: center.x - outerRadius, y: center.y),
            controlPoint1: NSPoint(x: center.x - innerRadius * 0.55, y: center.y - innerRadius),
            controlPoint2: NSPoint(x: center.x - innerRadius, y: center.y - innerRadius * 0.55)
        )
        path.curve(
            to: NSPoint(x: center.x, y: center.y + outerRadius),
            controlPoint1: NSPoint(x: center.x - innerRadius, y: center.y + innerRadius * 0.55),
            controlPoint2: NSPoint(x: center.x - innerRadius * 0.55, y: center.y + innerRadius)
        )
        path.close()
        NSColor.black.withAlphaComponent(alpha).setFill()
        path.fill()
    }

    private static func drawCrossingArrow(pointingRight: Bool, alpha: CGFloat) {
        let path = NSBezierPath()
        if pointingRight {
            path.move(to: NSPoint(x: 7.4, y: 9.0))
            path.line(to: NSPoint(x: 15.6, y: 9.0))
            path.move(to: NSPoint(x: 12.9, y: 11.4))
            path.line(to: NSPoint(x: 15.8, y: 9.0))
            path.line(to: NSPoint(x: 12.9, y: 6.6))
        } else {
            path.move(to: NSPoint(x: 14.6, y: 9.0))
            path.line(to: NSPoint(x: 6.4, y: 9.0))
            path.move(to: NSPoint(x: 9.1, y: 11.4))
            path.line(to: NSPoint(x: 6.2, y: 9.0))
            path.line(to: NSPoint(x: 9.1, y: 6.6))
        }
        path.lineWidth = 1.65
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.black.withAlphaComponent(alpha).setStroke()
        path.stroke()
    }

    private static func drawDot(center: NSPoint, radius: CGFloat, alpha: CGFloat) {
        let rect = NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        NSColor.black.withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: rect).fill()
    }

    private static func drawErrorMark(centerX: CGFloat, alpha: CGFloat) {
        let stem = NSBezierPath()
        stem.move(to: NSPoint(x: centerX, y: 12.3))
        stem.line(to: NSPoint(x: centerX, y: 8.1))
        stem.lineWidth = 1.7
        stem.lineCapStyle = .round
        NSColor.black.withAlphaComponent(alpha).setStroke()
        stem.stroke()
        drawDot(center: NSPoint(x: centerX, y: 5.8), radius: 0.95, alpha: alpha)
    }
}
