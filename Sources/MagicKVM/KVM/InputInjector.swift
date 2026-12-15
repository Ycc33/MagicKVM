import AppKit
import CoreGraphics
import Foundation
import MagicKVMCore

@MainActor
public protocol InputInjectorDelegate: AnyObject {
    func inputInjector(
        _ injector: InputInjector,
        didCrossExitEdge edge: ScreenEdge,
        isMultiProtocol: Bool,
        normalizedOffset: Double,
        previousCursorPoint: CGPoint,
        parkedHidePoint: CGPoint
    )
    func inputInjectorDidObserveRemoteCopyActivity()
    func inputInjectorDidTriggerScreenshot()
    func inputInjector(_ injector: InputInjector, didUpdateRemoteDragPoint point: CGPoint, exitEdgesMask: UInt8)
    func inputInjectorDidEndRemoteDrag(_ injector: InputInjector)
    func inputInjector(_ injector: InputInjector, didUpdateDragRelayCursorPoint point: CGPoint)
    func inputInjectorDidReleaseDragRelayButton(_ injector: InputInjector)
    func inputInjector(
        _ injector: InputInjector,
        didCrossExitEdgeWithFileDrag edge: ScreenEdge,
        isMultiProtocol: Bool,
        normalizedOffset: Double,
        previousCursorPoint: CGPoint,
        parkedHidePoint: CGPoint
    )
}

/// 在被控端独立 .userInteractive 队列上高速还原远端键鼠事件：
/// 1. 内置待处理鼠标位移合并器（永远最多 1 个移动任务在飞，彻底消除排队延迟）
/// 2. 同步更新 CGWarpMouseCursorPosition 硬件光标图层并唤醒光标可见性（0.0s 抑制间隔）
public final class InputInjector: @unchecked Sendable {
    /// 写入所有注入事件的 userData 魔数，避免与 InputCapture 自身冲突
    public static let injectedEventMagic: Int64 = 0x4D4B564D // 'MKVM'

    @MainActor public weak var delegate: InputInjectorDelegate?
    /// 会话被对端结束（如主机收到 leaveRemote/断线切回）时在队列完成光标收纳后的回调
    public var onDidEndSessionParkCursor: (@Sendable (CGPoint, CGPoint) -> Void)?

    private let stateLock = NSLock()
    private var _remotePlatform: PeerPlatform = .macos
    private var _isSmartModifierMappingEnabled: Bool = true
    private var _isF1ScreenshotEnabled: Bool = false
    private var _isCmdShiftAScreenshotEnabled: Bool = false
    private var _isReceivingRemoteControl: Bool = false
    private var _isScreenshotOverlayActive: Bool = false
    private var _isDragRelayReceiving: Bool = false
    private var _isDragRelayNativeActive: Bool = false
    private var _isSeamlessDragRelayEnabled: Bool = true
    private var _seamlessRelayExitMask: UInt8 = 0
    private var _remoteDragHasFiles: Bool = false
    private var _latestCursorPoint: CGPoint = .zero
    private var _mouseEventNumber: Int64 = 0

    public var currentCursorPoint: CGPoint {
        stateLock.withLock { _latestCursorPoint }
    }

    public var isScreenshotOverlayActive: Bool {
        get { stateLock.withLock { _isScreenshotOverlayActive } }
        set { stateLock.withLock { _isScreenshotOverlayActive = newValue } }
    }

    public var isDragRelayReceiving: Bool {
        get { stateLock.withLock { _isDragRelayReceiving } }
        set { stateLock.withLock { _isDragRelayReceiving = newValue } }
    }

    public var isSeamlessDragRelayEnabled: Bool {
        get { stateLock.withLock { _isSeamlessDragRelayEnabled } }
        set { stateLock.withLock { _isSeamlessDragRelayEnabled = newValue } }
    }

    public var seamlessRelayExitMask: UInt8 {
        get { stateLock.withLock { _seamlessRelayExitMask } }
        set { stateLock.withLock { _seamlessRelayExitMask = newValue } }
    }

    public func setRemoteDragHasFiles(_ hasFiles: Bool) {
        stateLock.withLock { _remoteDragHasFiles = hasFiles }
    }

    public var remotePlatform: PeerPlatform {
        get { stateLock.withLock { _remotePlatform } }
        set { stateLock.withLock { _remotePlatform = newValue } }
    }

    public var isSmartModifierMappingEnabled: Bool {
        get { stateLock.withLock { _isSmartModifierMappingEnabled } }
        set { stateLock.withLock { _isSmartModifierMappingEnabled = newValue } }
    }

    public var isF1ScreenshotEnabled: Bool {
        get { stateLock.withLock { _isF1ScreenshotEnabled } }
        set { stateLock.withLock { _isF1ScreenshotEnabled = newValue } }
    }

    public var isCmdShiftAScreenshotEnabled: Bool {
        get { stateLock.withLock { _isCmdShiftAScreenshotEnabled } }
        set { stateLock.withLock { _isCmdShiftAScreenshotEnabled = newValue } }
    }

    public var isReceivingRemoteControl: Bool {
        stateLock.withLock { _isReceivingRemoteControl }
    }

    // 独立注入串行队列（完全脱离 UI 主线程）
    private let queue = DispatchQueue(label: "com.magickvm.hid.injector", qos: .userInteractive)
    private var pendingRemoteCopyKey: Bool = false
    private var suppressedScreenshotKeyCode: UInt16?

    // 高频位移合并器状态（moveLock 保护）
    private let moveLock = NSLock()
    private var pendingDX: Double = 0
    private var pendingDY: Double = 0
    private var isMoveScheduled: Bool = false

    // 远端拖拽边缘投送通知合并器
    private let remoteDragLock = NSLock()
    private var _pendingRemoteDragPoint: CGPoint = .zero
    private var _pendingRemoteExitMask: UInt8 = 0
    private var _isRemoteDragScheduled: Bool = false

    // 接力拖拽光标 HUD 更新合并器（最多 1 个在飞）
    private let dragRelayHudLock = NSLock()
    private var _pendingHudPoint: CGPoint = .zero
    private var _isHudUpdateScheduled: Bool = false

    // 以下状态仅在 queue 上读写
    private var returnEdge: ScreenEdge = .left
    private var exitEdgesMask: UInt8 = ScreenEdge.left.bitMask
    private var isMultiProtocol: Bool = false
    private var cursorPoint: CGPoint = .zero
    private var pressedButtons: Set<UInt8> = []
    private var pressedKeys: Set<UInt16> = []
    private var pressedModifiers: Set<UInt16> = []
    private var dragStartPoint: CGPoint?
    private var didNotifyRemoteDragActive: Bool = false
    private var didInspectRemoteDragOnce: Bool = false
    private var lastRemoteDragInspectPoint: CGPoint = .zero
    private var lastFallbackEdgeNotifyPoint: CGPoint = CGPoint(x: -10000, y: -10000)

    private let displayGeometry: DisplayGeometry
    private let eventSource: CGEventSource?

    public init(displayGeometry: DisplayGeometry) {
        self.displayGeometry = displayGeometry
        let source = CGEventSource(stateID: .hidSystemState)
        self.eventSource = source
        DisplayGeometry.configureZeroEventSuppression(extraSource: source)
    }

    public func beginRemoteSession(
        returnEdge: ScreenEdge,
        exitEdgesMask: UInt8? = nil,
        isMultiProtocol: Bool = false,
        normalizedOffset: Double
    ) {
        moveLock.withLock {
            pendingDX = 0
            pendingDY = 0
            isMoveScheduled = false
        }
        let bounds = self.displayGeometry.edgeBounds(for: returnEdge)
        let entryStart = self.displayGeometry.clampToActiveDisplays(
            ScreenGeometry.entryPoint(
                on: returnEdge,
                normalizedOffset: normalizedOffset,
                bounds: bounds,
                inset: 6.0
            )
        )
        stateLock.withLock {
            _isReceivingRemoteControl = true
            _isDragRelayNativeActive = false
            _latestCursorPoint = entryStart
        }

        queue.async { [self] in
            self.dragStartPoint = nil
            self.didNotifyRemoteDragActive = false
            self.didInspectRemoteDragOnce = false
            self.lastRemoteDragInspectPoint = .zero
            self.lastFallbackEdgeNotifyPoint = CGPoint(x: -10000, y: -10000)
            self.stateLock.withLock {
                self._remoteDragHasFiles = false
            }
            self.returnEdge = returnEdge
            self.exitEdgesMask = (exitEdgesMask ?? returnEdge.bitMask) | returnEdge.bitMask
            self.isMultiProtocol = isMultiProtocol
            DiagnosticLogger.shared.info(
                "hid.inject",
                "进入从机受控会话: returnEdge=\(returnEdge.rawValue) mask=\(self.exitEdgesMask) multi=\(isMultiProtocol)"
            )
            let bounds = self.displayGeometry.edgeBounds(for: returnEdge)
            let startPoint = ScreenGeometry.entryPoint(
                on: returnEdge,
                normalizedOffset: normalizedOffset,
                bounds: bounds,
                inset: 6.0
            )
            self.cursorPoint = self.displayGeometry.clampToActiveDisplays(startPoint)

            DisplayGeometry.configureZeroEventSuppression(extraSource: self.eventSource)
            MacCursorController.show()
            CGWarpMouseCursorPosition(self.cursorPoint)

            if let moveEvent = CGEvent(
                mouseEventSource: self.eventSource,
                mouseType: .mouseMoved,
                mouseCursorPosition: self.cursorPoint,
                mouseButton: .left
            ) {
                moveEvent.setDoubleValueField(.mouseEventDeltaX, value: 0)
                moveEvent.setDoubleValueField(.mouseEventDeltaY, value: 0)
                self.post(moveEvent)
            }
        }

        DispatchQueue.main.async {
            NSCursor.setHiddenUntilMouseMoves(false)
        }
    }

    public func endRemoteSession(parkCursor: Bool = true) {
        moveLock.withLock {
            pendingDX = 0
            pendingDY = 0
            isMoveScheduled = false
        }
        let wasReceiving = stateLock.withLock { () -> Bool in
            let prev = _isReceivingRemoteControl
            _isReceivingRemoteControl = false
            _isDragRelayReceiving = false
            _isDragRelayNativeActive = false
            _remoteDragHasFiles = false
            return prev
        }
        let parkCb = onDidEndSessionParkCursor
        queue.async { [self] in
            self.releaseAllHeldInputsOnQueue()
            self.dragStartPoint = nil
            self.didInspectRemoteDragOnce = false
            if self.didNotifyRemoteDragActive {
                self.didNotifyRemoteDragActive = false
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        self.delegate?.inputInjectorDidEndRemoteDrag(self)
                    }
                }
            }
            guard parkCursor && wasReceiving else { return }
            DiagnosticLogger.shared.info("hid.inject", "结束从机受控会话")
            let prevPoint = self.cursorPoint
            let hidePoint = ScreenGeometry.safeSlaveHidePoint(
                from: prevPoint,
                in: self.displayGeometry.unionDisplayBounds
            )
            self.cursorPoint = hidePoint
            MacCursorController.hide()
            DisplayGeometry.configureZeroEventSuppression(extraSource: self.eventSource)
            CGWarpMouseCursorPosition(hidePoint)
            parkCb?(prevPoint, hidePoint)
        }
    }

    public func handle(_ message: WireMessage) {
        guard stateLock.withLock({ _isReceivingRemoteControl }) else { return }

        if case .hidMouseMove(let dx, let dy, _) = message {
            let shouldSchedule = moveLock.withLock { () -> Bool in
                pendingDX += dx
                pendingDY += dy
                if isMoveScheduled {
                    return false
                }
                isMoveScheduled = true
                return true
            }
            if shouldSchedule {
                queue.async { [self] in
                    self.flushPendingMouseMoveOnQueue()
                }
            }
            return
        }

        queue.async { [self] in
            guard self.stateLock.withLock({ self._isReceivingRemoteControl }) else { return }
            // 点击/滚轮/按键前先将待处理位移一次性落位，确保交互精准对位
            self.flushPendingMouseMoveOnQueue()

            switch message {
            case .hidMouseButton(let button, let isDown, let clickCount, let flags):
                self.handleMouseButtonOnQueue(button: button, isDown: isDown, clickCount: clickCount, flags: flags)
            case .hidScroll(let dx, let dy, let isContinuous, let flags):
                self.handleScrollOnQueue(dx: dx, dy: dy, isContinuous: isContinuous, flags: flags)
            case .hidKey(let keyCode, let isDown, let isRepeat, let flags):
                self.handleKeyOnQueue(keyCode: keyCode, isDown: isDown, isRepeat: isRepeat, flags: flags)
            case .hidFlagsChanged(let keyCode, let flags):
                self.handleFlagsChangedOnQueue(keyCode: keyCode, flags: flags)
            default:
                break
            }
        }
    }

    private func flushPendingMouseMoveOnQueue() {
        let (dx, dy) = moveLock.withLock { () -> (Double, Double) in
            let outDX = pendingDX
            let outDY = pendingDY
            pendingDX = 0
            pendingDY = 0
            isMoveScheduled = false
            return (outDX, outDY)
        }
        guard stateLock.withLock({ _isReceivingRemoteControl }) else { return }
        guard dx != 0 || dy != 0 else { return }
        applyMouseMoveOnQueue(dx: dx, dy: dy)
    }

    /// 退出控制或断连时自动释放所有未抬起的按键、鼠标键与修饰键（在 queue 上运行）
    private func releaseAllHeldInputsOnQueue() {
        for button in pressedButtons {
            let (mouseType, cgButton) = mouseUpEventInfo(for: button)
            if let ev = CGEvent(
                mouseEventSource: eventSource,
                mouseType: mouseType,
                mouseCursorPosition: cursorPoint,
                mouseButton: cgButton
            ) {
                post(ev)
            }
        }
        pressedButtons.removeAll()

        for keyCode in pressedKeys {
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
                ev.flags = []
                post(ev)
            }
        }
        pressedKeys.removeAll()

        for modKeyCode in pressedModifiers {
            if let resetFlags = CGEvent(keyboardEventSource: eventSource, virtualKey: modKeyCode, keyDown: false) {
                resetFlags.type = .flagsChanged
                resetFlags.flags = []
                post(resetFlags)
            }
        }
        pressedModifiers.removeAll()
    }

    private func applyMouseMoveOnQueue(dx: Double, dy: Double) {
        let candidate = CGPoint(x: cursorPoint.x + dx, y: cursorPoint.y + dy)
        let (snipActive, dragRelayActive, dragRelayNativeActive, seamlessOn, relayExitMask, remoteHasFiles, currentEventNum) = stateLock.withLock {
            (
                _isScreenshotOverlayActive,
                _isDragRelayReceiving,
                _isDragRelayNativeActive,
                _isSeamlessDragRelayEnabled,
                _seamlessRelayExitMask,
                _remoteDragHasFiles,
                _mouseEventNumber
            )
        }

        // 仅当未按住鼠标拖拽且未在接力传输等待期、未打开截图遮罩时才允许空手切出边缘
        if pressedButtons.isEmpty && !snipActive && !dragRelayActive {
            var hitEdge: ScreenEdge?
            var hitNormalized: Double = 0.5
            for edge in ScreenEdge.allCases where (exitEdgesMask & edge.bitMask) != 0 {
                let bounds = displayGeometry.edgeBounds(for: edge)
                if let normalized = ScreenGeometry.checkEdgeCrossing(
                    point: candidate,
                    delta: CGVector(dx: dx, dy: dy),
                    bounds: bounds,
                    activeEdge: edge,
                    tolerance: 1.0
                ) {
                    hitEdge = edge
                    hitNormalized = normalized
                    break
                }
            }
            if let crossed = hitEdge {
                let multiFlag = self.isMultiProtocol
                stateLock.withLock {
                    _isReceivingRemoteControl = false
                }
                moveLock.withLock {
                    pendingDX = 0
                    pendingDY = 0
                    isMoveScheduled = false
                }
                releaseAllHeldInputsOnQueue()
                let prevPoint = cursorPoint
                let hidePoint = ScreenGeometry.safeSlaveHidePoint(
                    from: candidate,
                    in: displayGeometry.unionDisplayBounds
                )
                cursorPoint = hidePoint
                MacCursorController.hide()
                DisplayGeometry.configureZeroEventSuppression(extraSource: eventSource)
                CGWarpMouseCursorPosition(hidePoint)

                let normVal = hitNormalized
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        self.delegate?.inputInjector(
                            self,
                            didCrossExitEdge: crossed,
                            isMultiProtocol: multiFlag,
                            normalizedOffset: normVal,
                            previousCursorPoint: prevPoint,
                            parkedHidePoint: hidePoint
                        )
                    }
                }
                return
            }
        }

        // 从机按住左键拖拽本机文件撞击允许接力的边缘时，无缝接力反向拖回控制端（本机正在执行原生接力拖拽时禁止回弹）
        if pressedButtons.contains(0) && !snipActive && !dragRelayActive && !dragRelayNativeActive && seamlessOn && remoteHasFiles {
            let effectiveRelayMask = exitEdgesMask & relayExitMask
            if effectiveRelayMask != 0 {
                var hitRelayEdge: ScreenEdge?
                var hitNorm: Double = 0.5
                for edge in ScreenEdge.allCases where (effectiveRelayMask & edge.bitMask) != 0 {
                    let bounds = displayGeometry.edgeBounds(for: edge)
                    if let normalized = ScreenGeometry.checkEdgeCrossing(
                        point: candidate,
                        delta: CGVector(dx: dx, dy: dy),
                        bounds: bounds,
                        activeEdge: edge,
                        tolerance: 3.0
                    ) {
                        hitRelayEdge = edge
                        hitNorm = normalized
                        break
                    }
                }
                if let crossed = hitRelayEdge {
                    let multiFlag = self.isMultiProtocol
                    postDragCancelEscapeAndLeftUpOnQueue(at: cursorPoint)
                    stateLock.withLock {
                        _isReceivingRemoteControl = false
                        _remoteDragHasFiles = false
                    }
                    moveLock.withLock {
                        pendingDX = 0
                        pendingDY = 0
                        isMoveScheduled = false
                    }
                    pressedButtons.remove(0)
                    releaseAllHeldInputsOnQueue()
                    let prevPoint = cursorPoint
                    let hidePoint = ScreenGeometry.safeSlaveHidePoint(
                        from: candidate,
                        in: displayGeometry.unionDisplayBounds
                    )
                    cursorPoint = hidePoint
                    MacCursorController.hide()
                    DisplayGeometry.configureZeroEventSuppression(extraSource: eventSource)
                    CGWarpMouseCursorPosition(hidePoint)

                    let normVal = hitNorm
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        MainActor.assumeIsolated {
                            self.delegate?.inputInjector(
                                self,
                                didCrossExitEdgeWithFileDrag: crossed,
                                isMultiProtocol: multiFlag,
                                normalizedOffset: normVal,
                                previousCursorPoint: prevPoint,
                                parkedHidePoint: hidePoint
                            )
                        }
                    }
                    return
                }
            }
        }

        cursorPoint = displayGeometry.clampToActiveDisplays(candidate)
        stateLock.withLock {
            _latestCursorPoint = cursorPoint
        }

        let diagEnabled = DiagnosticLogger.shared.isEnabled
        let startNs: UInt64 = diagEnabled ? DispatchTime.now().uptimeNanoseconds : 0

        // 先同步移动 macOS 硬件光标层，再投递带增量的事件保证光标实体可见且顺滑
        CGWarpMouseCursorPosition(cursorPoint)

        let eventType: CGEventType
        let cgButton: CGMouseButton
        if dragRelayActive {
            eventType = .mouseMoved
            cgButton = .left
        } else if pressedButtons.contains(0) {
            eventType = .leftMouseDragged
            cgButton = .left
        } else if pressedButtons.contains(1) {
            eventType = .rightMouseDragged
            cgButton = .right
        } else if !pressedButtons.isEmpty {
            eventType = .otherMouseDragged
            cgButton = .center
        } else {
            eventType = .mouseMoved
            cgButton = .left
        }

        if let ev = CGEvent(
            mouseEventSource: eventSource,
            mouseType: eventType,
            mouseCursorPosition: cursorPoint,
            mouseButton: cgButton
        ) {
            ev.setDoubleValueField(.mouseEventDeltaX, value: dx)
            ev.setDoubleValueField(.mouseEventDeltaY, value: dy)
            if eventType != .mouseMoved && currentEventNum > 0 {
                ev.setIntegerValueField(.mouseEventNumber, value: currentEventNum)
                ev.setIntegerValueField(.mouseEventClickState, value: 1)
            }
            post(ev)
        }

        if dragRelayActive {
            let pt = cursorPoint
            let shouldDispatchHud = dragRelayHudLock.withLock { () -> Bool in
                _pendingHudPoint = pt
                if _isHudUpdateScheduled {
                    return false
                }
                _isHudUpdateScheduled = true
                return true
            }
            if shouldDispatchHud {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let latestPt = self.dragRelayHudLock.withLock { () -> CGPoint in
                        self._isHudUpdateScheduled = false
                        return self._pendingHudPoint
                    }
                    MainActor.assumeIsolated {
                        self.delegate?.inputInjector(self, didUpdateDragRelayCursorPoint: latestPt)
                    }
                }
            }
        }

        if diagEnabled {
            let elapsedUs = (DispatchTime.now().uptimeNanoseconds &- startNs) / 1000
            DiagnosticLogger.shared.recordHIDInject(durationUs: elapsedUs)
        }

        if pressedButtons.contains(0), !snipActive, !dragRelayActive, !dragRelayNativeActive {
            let movedEnough = dragStartPoint.map {
                hypot(cursorPoint.x - $0.x, cursorPoint.y - $0.y) >= 12.0
            } ?? true
            if movedEnough {
                let effectiveFallbackMask = seamlessOn ? (exitEdgesMask & ~relayExitMask) : exitEdgesMask
                let nearFallbackEdge = didNotifyRemoteDragActive || ScreenEdge.allCases.contains { edge in
                    (effectiveFallbackMask & edge.bitMask) != 0 && ScreenGeometry.isNearEdge(
                        point: cursorPoint,
                        bounds: displayGeometry.edgeBounds(for: edge),
                        edge: edge,
                        threshold: InputCapture.edgeHideThreshold
                    )
                }
                let shouldInspectSeamless = seamlessOn
                    && (exitEdgesMask & relayExitMask) != 0
                    && !remoteHasFiles
                    && (!didInspectRemoteDragOnce || hypot(cursorPoint.x - lastRemoteDragInspectPoint.x, cursorPoint.y - lastRemoteDragInspectPoint.y) >= 40.0)
                let movedForFallback = nearFallbackEdge && hypot(cursorPoint.x - lastFallbackEdgeNotifyPoint.x, cursorPoint.y - lastFallbackEdgeNotifyPoint.y) >= 6.0

                if movedForFallback || shouldInspectSeamless {
                    if nearFallbackEdge {
                        didNotifyRemoteDragActive = true
                        lastFallbackEdgeNotifyPoint = cursorPoint
                    }
                    if shouldInspectSeamless {
                        didInspectRemoteDragOnce = true
                        lastRemoteDragInspectPoint = cursorPoint
                    }
                    let pt = cursorPoint
                    let mask = exitEdgesMask
                    let shouldDispatch = remoteDragLock.withLock { () -> Bool in
                        _pendingRemoteDragPoint = pt
                        _pendingRemoteExitMask = mask
                        if _isRemoteDragScheduled {
                            return false
                        }
                        _isRemoteDragScheduled = true
                        return true
                    }
                    if shouldDispatch {
                        Task { @MainActor [weak self] in
                            self?.drainPendingRemoteDragUpdate()
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func drainPendingRemoteDragUpdate() {
        let (pt, mask) = remoteDragLock.withLock { () -> (CGPoint, UInt8) in
            _isRemoteDragScheduled = false
            return (_pendingRemoteDragPoint, _pendingRemoteExitMask)
        }
        guard isReceivingRemoteControl else { return }
        delegate?.inputInjector(self, didUpdateRemoteDragPoint: pt, exitEdgesMask: mask)
    }

    /// 接力文件落盘就绪后激活被控端原生拖拽持键状态，并返回供 `NSEvent.mouseEvent` 使用的 eventNumber；若此时已退出受控则返回 nil
    public func activateDragRelayNativeSession() -> Int? {
        let evNum: Int64? = stateLock.withLock {
            _isDragRelayReceiving = false
            _remoteDragHasFiles = false
            guard _isReceivingRemoteControl else { return nil }
            _isDragRelayNativeActive = true
            return bumpMouseEventNumberLocked()
        }
        guard let evNum else { return nil }
        queue.async { [self] in
            guard self.stateLock.withLock({ self._isReceivingRemoteControl }) else { return }
            self.pressedButtons.insert(0)
            self.dragStartPoint = self.cursorPoint
            self.didInspectRemoteDragOnce = false
        }
        return Int(evNum)
    }

    /// 原生 `NSDraggingSession` 直接启动后补发一帧原地拖拽事件，使 CoreDrag 立即绑定当前光标位置
    public func nudgeDragRelayNativeMoved() {
        nudgeActiveDragAfterPanelShown()
    }

    private func bumpMouseEventNumberLocked() -> Int64 {
        if _mouseEventNumber == 0 {
            let base =
                CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
                + CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)
                + CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDown)
            _mouseEventNumber = Int64(base) + 1
        } else {
            _mouseEventNumber += 1
        }
        return _mouseEventNumber
    }

    private func postDragCancelEscapeAndLeftUpOnQueue(at point: CGPoint) {
        if let escDown = CGEvent(keyboardEventSource: eventSource, virtualKey: 53, keyDown: true) {
            post(escDown)
        }
        if let escUp = CGEvent(keyboardEventSource: eventSource, virtualKey: 53, keyDown: false) {
            post(escUp)
        }
        if let leftUp = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            post(leftUp)
        }
    }

    /// 边缘投送面板刚在当前光标下方弹出时补发一次原地拖拽帧，使 Finder CoreDrag 立即命中 draggingEntered
    public func nudgeActiveDragAfterPanelShown() {
        queue.async { [self] in
            guard self.stateLock.withLock({ self._isReceivingRemoteControl }),
                  self.pressedButtons.contains(0) else { return }
            if let ev = CGEvent(
                mouseEventSource: self.eventSource,
                mouseType: .leftMouseDragged,
                mouseCursorPosition: self.cursorPoint,
                mouseButton: .left
            ) {
                ev.setDoubleValueField(.mouseEventDeltaX, value: 0)
                ev.setDoubleValueField(.mouseEventDeltaY, value: 0)
                let evNum = self.stateLock.withLock { self._mouseEventNumber }
                if evNum > 0 {
                    ev.setIntegerValueField(.mouseEventNumber, value: evNum)
                    ev.setIntegerValueField(.mouseEventClickState, value: 1)
                }
                self.post(ev)
            }
        }
    }

    private func handleMouseButtonOnQueue(button: UInt8, isDown: Bool, clickCount: Int64, flags: UInt64) {
        if button == 0 && !isDown {
            let wasRelayReceiving = stateLock.withLock { () -> Bool in
                let prev = _isDragRelayReceiving
                _isDragRelayReceiving = false
                _isDragRelayNativeActive = false
                _remoteDragHasFiles = false
                return prev
            }
            didInspectRemoteDragOnce = false
            if wasRelayReceiving {
                pressedButtons.remove(0)
                dragStartPoint = nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.delegate?.inputInjectorDidReleaseDragRelayButton(self)
                }
                return
            }
        }

        if button == 0 && isDown {
            dragStartPoint = cursorPoint
            didNotifyRemoteDragActive = false
            didInspectRemoteDragOnce = false
            lastRemoteDragInspectPoint = cursorPoint
            lastFallbackEdgeNotifyPoint = CGPoint(x: -10000, y: -10000)
            stateLock.withLock { _remoteDragHasFiles = false }
        }
        if isDown {
            pressedButtons.insert(button)
        } else {
            pressedButtons.remove(button)
        }

        let (mouseType, cgButton): (CGEventType, CGMouseButton) = isDown
            ? mouseDownEventInfo(for: button)
            : mouseUpEventInfo(for: button)

        let (plat, smart) = stateLock.withLock { (_remotePlatform, _isSmartModifierMappingEnabled) }
        let mappedFlags = CrossPlatformKeyMap.remapFlagsForLocalMac(
            flags,
            remotePlatform: plat,
            smartMapping: smart
        )
        let evNum = stateLock.withLock { () -> Int64 in
            isDown ? bumpMouseEventNumberLocked() : _mouseEventNumber
        }
        if let ev = CGEvent(
            mouseEventSource: eventSource,
            mouseType: mouseType,
            mouseCursorPosition: cursorPoint,
            mouseButton: cgButton
        ) {
            ev.setIntegerValueField(.mouseEventClickState, value: max(1, clickCount))
            ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
            if evNum > 0 {
                ev.setIntegerValueField(.mouseEventNumber, value: evNum)
            }
            ev.flags = CGEventFlags(rawValue: mappedFlags)
            post(ev)
            DiagnosticLogger.shared.recordMouseButtonRecv()
        }
        if button == 0 && !isDown {
            dragStartPoint = nil
            if didNotifyRemoteDragActive {
                didNotifyRemoteDragActive = false
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.delegate?.inputInjectorDidEndRemoteDrag(self)
                }
            }
            Task { @MainActor [weak self] in
                self?.delegate?.inputInjectorDidObserveRemoteCopyActivity()
            }
        }
    }

    private func handleScrollOnQueue(dx: Double, dy: Double, isContinuous: Bool, flags: UInt64) {
        let (plat, smart) = stateLock.withLock { (_remotePlatform, _isSmartModifierMappingEnabled) }
        let mappedFlags = CrossPlatformKeyMap.remapFlagsForLocalMac(
            flags,
            remotePlatform: plat,
            smartMapping: smart
        )
        let units: CGScrollEventUnit = isContinuous ? .pixel : .line
        let wheel1 = Int32(clamping: Int(dy.rounded()))
        let wheel2 = Int32(clamping: Int(dx.rounded()))
        if let ev = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: units,
            wheelCount: 2,
            wheel1: wheel1,
            wheel2: wheel2,
            wheel3: 0
        ) {
            if isContinuous {
                ev.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
                ev.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: dx)
            }
            ev.flags = CGEventFlags(rawValue: mappedFlags)
            post(ev)
            DiagnosticLogger.shared.recordScrollRecv()
        }
    }

    private func handleKeyOnQueue(keyCode: UInt16, isDown: Bool, isRepeat: Bool, flags: UInt64) {
        let (plat, smart, f1Enabled, cmdShiftEnabled) = stateLock.withLock {
            (_remotePlatform, _isSmartModifierMappingEnabled, _isF1ScreenshotEnabled, _isCmdShiftAScreenshotEnabled)
        }
        let mapped = CrossPlatformKeyMap.remapForLocalMac(
            keyCode: keyCode,
            flags: flags,
            remotePlatform: plat,
            smartMapping: smart
        )
        if !isDown && suppressedScreenshotKeyCode == mapped.keyCode {
            suppressedScreenshotKeyCode = nil
            return
        }
        if isDown && !isRepeat && ScreenshotGeometry.isScreenshotHotkey(
            keyCode: mapped.keyCode,
            cgFlagsRaw: mapped.flags,
            f1Enabled: f1Enabled,
            cmdShiftEnabled: cmdShiftEnabled
        ) {
            suppressedScreenshotKeyCode = mapped.keyCode
            Task { @MainActor [weak self] in
                self?.delegate?.inputInjectorDidTriggerScreenshot()
            }
            return
        }
        if isDown {
            pressedKeys.insert(mapped.keyCode)
        } else {
            pressedKeys.remove(mapped.keyCode)
        }

        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: mapped.keyCode, keyDown: isDown) {
            ev.flags = CGEventFlags(rawValue: mapped.flags)
            ev.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0)
            post(ev)
            DiagnosticLogger.shared.recordKeyRecv()
        }
        let mappedFlags = CGEventFlags(rawValue: mapped.flags)
        if isDown {
            if (mapped.keyCode == 8 || mapped.keyCode == 7) && mappedFlags.contains(.maskCommand) {
                pendingRemoteCopyKey = true
            }
        } else if pendingRemoteCopyKey && (mapped.keyCode == 8 || mapped.keyCode == 7) {
            pendingRemoteCopyKey = false
            Task { @MainActor [weak self] in
                self?.delegate?.inputInjectorDidObserveRemoteCopyActivity()
            }
        }
    }

    private func handleFlagsChangedOnQueue(keyCode: UInt16, flags: UInt64) {
        let (plat, smart) = stateLock.withLock { (_remotePlatform, _isSmartModifierMappingEnabled) }
        let mapped = CrossPlatformKeyMap.remapForLocalMac(
            keyCode: keyCode,
            flags: flags,
            remotePlatform: plat,
            smartMapping: smart
        )
        let cgFlags = CGEventFlags(rawValue: mapped.flags)
        if let modDown = Self.isMomentaryModifierPressed(keyCode: mapped.keyCode, flags: cgFlags) {
            if modDown {
                pressedModifiers.insert(mapped.keyCode)
            } else {
                pressedModifiers.remove(mapped.keyCode)
            }
        }
        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: mapped.keyCode, keyDown: true) {
            ev.type = .flagsChanged
            ev.flags = cgFlags
            post(ev)
        }
        if pendingRemoteCopyKey && !cgFlags.contains(.maskCommand) {
            pendingRemoteCopyKey = false
            Task { @MainActor [weak self] in
                self?.delegate?.inputInjectorDidObserveRemoteCopyActivity()
            }
        }
    }

    private static func isMomentaryModifierPressed(keyCode: UInt16, flags: CGEventFlags) -> Bool? {
        switch keyCode {
        case 55, 54: return flags.contains(.maskCommand)
        case 56, 60: return flags.contains(.maskShift)
        case 58, 61: return flags.contains(.maskAlternate)
        case 59, 62: return flags.contains(.maskControl)
        default: return nil
        }
    }

    private func mouseDownEventInfo(for button: UInt8) -> (CGEventType, CGMouseButton) {
        switch button {
        case 0: return (.leftMouseDown, .left)
        case 1: return (.rightMouseDown, .right)
        default: return (.otherMouseDown, .center)
        }
    }

    private func mouseUpEventInfo(for button: UInt8) -> (CGEventType, CGMouseButton) {
        switch button {
        case 0: return (.leftMouseUp, .left)
        case 1: return (.rightMouseUp, .right)
        default: return (.otherMouseUp, .center)
        }
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.injectedEventMagic)
        event.post(tap: .cghidEventTap)
    }
}
