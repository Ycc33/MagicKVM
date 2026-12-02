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
    private var _isSingleDisplay: Bool = true
    private var _edgeBoundsLeft: CGRect = .zero
    private var _edgeBoundsRight: CGRect = .zero
    private var _edgeBoundsTop: CGRect = .zero
    private var _edgeBoundsBottom: CGRect = .zero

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
            storeGeometryLocked(boundsList: [fallback], main: fallback, union: fallback)
            return
        }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else {
            let fallback = CGDisplayBounds(CGMainDisplayID())
            storeGeometryLocked(boundsList: [fallback], main: fallback, union: fallback)
            return
        }

        let boundsList = displays.prefix(Int(displayCount)).map { CGDisplayBounds($0) }
        let main = CGDisplayBounds(CGMainDisplayID())
        let union = boundsList.reduce(CGRect.null) { partial, next in
            partial.union(next)
        }
        storeGeometryLocked(boundsList: boundsList, main: main, union: union)
    }

    private func storeGeometryLocked(boundsList: [CGRect], main: CGRect, union: CGRect) {
        let single = boundsList.count <= 1
        let left = Self.computeEdgeBounds(for: .left, boundsList: boundsList, union: union, main: main)
        let right = Self.computeEdgeBounds(for: .right, boundsList: boundsList, union: union, main: main)
        let top = Self.computeEdgeBounds(for: .top, boundsList: boundsList, union: union, main: main)
        let bottom = Self.computeEdgeBounds(for: .bottom, boundsList: boundsList, union: union, main: main)
        lock.withLock {
            _mainDisplayBounds = main
            _activeDisplayBounds = boundsList
            _unionDisplayBounds = union
            _isSingleDisplay = single
            _edgeBoundsLeft = left
            _edgeBoundsRight = right
            _edgeBoundsTop = top
            _edgeBoundsBottom = bottom
        }
    }

    private static func computeEdgeBounds(
        for edge: ScreenEdge,
        boundsList: [CGRect],
        union: CGRect,
        main: CGRect
    ) -> CGRect {
        guard !boundsList.isEmpty, !union.isNull, union.width > 0, union.height > 0 else {
            return main
        }
        if boundsList.count == 1 {
            return boundsList[0]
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

    /// 查找包含指定 Quartz 坐标点的显示器边界，找不到则返回主显示器边界
    public func displayBounds(containing point: CGPoint) -> CGRect {
        lock.withLock {
            if _isSingleDisplay {
                return _mainDisplayBounds
            }
            if let match = _activeDisplayBounds.first(where: { $0.contains(point) }) {
                return match
            }
            return _mainDisplayBounds
        }
    }

    /// O(1) 返回预计算的极值边缘显示器并集，零堆分配
    public func edgeBounds(for edge: ScreenEdge) -> CGRect {
        lock.withLock {
            switch edge {
            case .left: return _edgeBoundsLeft
            case .right: return _edgeBoundsRight
            case .top: return _edgeBoundsTop
            case .bottom: return _edgeBoundsBottom
            }
        }
    }

    /// 将点钳制在活跃显示器集合内（单屏直接 O(1) 钳制，零数组分配）
    public func clampToActiveDisplays(_ point: CGPoint) -> CGPoint {
        let (isSingle, boundsList, main) = lock.withLock { (_isSingleDisplay, _activeDisplayBounds, _mainDisplayBounds) }
        if isSingle {
            return ScreenGeometry.clampPoint(point, to: main)
        }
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
