import AppKit
import CoreGraphics
import Foundation
import MagicKVMCore

/// 负责查询 macOS 活跃显示器边界（Quartz 全局坐标系）并提供线程安全读取与零抑制间隔配置
public final class DisplayGeometry: @unchecked Sendable {
    private let lock = NSLock()
    private var _mainDisplayBounds: CGRect = .zero
    private var _unionDisplayBounds: CGRect = .zero
    private var _activeDisplayBounds: [CGRect] = []

    public var mainDisplayBounds: CGRect {
        lock.withLock { _mainDisplayBounds }
    }

    public var unionDisplayBounds: CGRect {
        lock.withLock { _unionDisplayBounds }
    }

    public var activeDisplayBounds: [CGRect] {
        lock.withLock { _activeDisplayBounds }
    }

    private var screenObserver: NSObjectProtocol?

    public init() {
        refresh()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
    }

    deinit {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 消除 macOS 调用 CGWarpMouseCursorPosition / CGEvent.post 时默认的 250ms 本地硬件抑制间隔
    public static func configureZeroEventSuppression(extraSource: CGEventSource? = nil) {
        let allEventClasses: CGEventSuppressionState = .eventSuppressionStateSuppressionInterval
        let dragSuppressionState: CGEventSuppressionState = .eventSuppressionStateRemoteMouseDrag
        let permitAllMask: CGEventFilterMask = [
            .permitLocalMouseEvents,
            .permitLocalKeyboardEvents,
            .permitSystemDefinedEvents
        ]

        let sources: [CGEventSource?] = [
            CGEventSource(stateID: .combinedSessionState),
            CGEventSource(stateID: .hidSystemState),
            extraSource
        ]

        for case let source? in sources {
            source.localEventsSuppressionInterval = 0.0
            source.setLocalEventsFilterDuringSuppressionState(permitAllMask, state: allEventClasses)
            source.setLocalEventsFilterDuringSuppressionState(permitAllMask, state: dragSuppressionState)
        }
    }

    public func refresh() {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            let fallback = CGDisplayBounds(CGMainDisplayID())
            lock.withLock {
                _mainDisplayBounds = fallback
                _unionDisplayBounds = fallback
                _activeDisplayBounds = [fallback]
            }
            return
        }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else {
            let fallback = CGDisplayBounds(CGMainDisplayID())
            lock.withLock {
                _mainDisplayBounds = fallback
                _unionDisplayBounds = fallback
                _activeDisplayBounds = [fallback]
            }
            return
        }

        let boundsList = displays.prefix(Int(displayCount)).map { CGDisplayBounds($0) }
        let main = CGDisplayBounds(CGMainDisplayID())
        let union = boundsList.reduce(CGRect.null) { partial, next in
            partial.union(next)
        }
        lock.withLock {
            _mainDisplayBounds = main
            _activeDisplayBounds = boundsList
            _unionDisplayBounds = union
        }
    }

    /// 查找包含指定 Quartz 坐标点的显示器边界，找不到则返回主显示器边界
    public func displayBounds(containing point: CGPoint) -> CGRect {
        lock.withLock {
            if let match = _activeDisplayBounds.first(where: { $0.contains(point) }) {
                return match
            }
            return _mainDisplayBounds
        }
    }

    /// 返回紧贴总桌面指定方向极值边缘的活跃显示器并集（确保多屏异形排列时入口/出口落在真实可见屏幕上）
    public func edgeBounds(for edge: ScreenEdge) -> CGRect {
        let (boundsList, union, main) = lock.withLock { (_activeDisplayBounds, _unionDisplayBounds, _mainDisplayBounds) }
        guard !boundsList.isEmpty, !union.isNull, union.width > 0, union.height > 0 else {
            return main
        }
        let matching = boundsList.filter { rect in
            switch edge {
            case .left:
                return abs(rect.minX - union.minX) <= 2.0
            case .right:
                return abs(rect.maxX - union.maxX) <= 2.0
            case .top:
                return abs(rect.minY - union.minY) <= 2.0
            case .bottom:
                return abs(rect.maxY - union.maxY) <= 2.0
            }
        }
        let combined = matching.reduce(CGRect.null) { partial, next in
            partial.union(next)
        }
        return (!combined.isNull && combined.width > 0 && combined.height > 0) ? combined : union
    }

    /// 将点钳制在活跃显示器集合内（优先保留当前所在屏幕或最近屏幕）
    public func clampToActiveDisplays(_ point: CGPoint) -> CGPoint {
        let (boundsList, main) = lock.withLock { (_activeDisplayBounds, _mainDisplayBounds) }
        if boundsList.contains(where: { $0.contains(point) }) {
            return point
        }
        // 找到距离最近的显示器并钳制进去，避免多屏非矩形排列出现死角
        var bestBounds = main
        var bestDist = CGFloat.greatestFiniteMagnitude
        for rect in boundsList {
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
    @MainActor
    public func quartzToAppKitRect(_ quartzRect: CGRect) -> NSRect {
        let currentMain = mainDisplayBounds
        let mainHeight = currentMain.height > 0 ? currentMain.height : (NSScreen.main?.frame.height ?? 0)
        let appKitY = mainHeight - quartzRect.maxY
        return NSRect(
            x: quartzRect.origin.x,
            y: appKitY,
            width: quartzRect.width,
            height: quartzRect.height
        )
    }
}
