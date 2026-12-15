import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import MagicKVMCore

/// 进程级线程安全硬件光标显隐控制器：
/// 通过 WindowServer `SetsCursorInBackground` 连接属性让后台常驻进程也能合法隐藏/恢复全局硬件光标，
/// 无需激活前台应用或唤醒主控制台窗口，并严格保证隐藏计数最多 0 <-> 1 平衡。
enum MacCursorController {
    private typealias CGSDefaultConnectionFn = @convention(c) () -> Int32
    private typealias CGSSetConnectionPropertyFn = @convention(c) (Int32, Int32, CFString, CFBoolean) -> CGError

    private static let lock = NSLock()
    nonisolated(unsafe) private static var isHidden: Bool = false

    private static let cgsFunctions: (getConn: CGSDefaultConnectionFn, setProp: CGSSetConnectionPropertyFn)? = {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let getSym = dlsym(handle, "_CGSDefaultConnection"),
              let setSym = dlsym(handle, "CGSSetConnectionProperty") else {
            return nil
        }
        return (
            unsafeBitCast(getSym, to: CGSDefaultConnectionFn.self),
            unsafeBitCast(setSym, to: CGSSetConnectionPropertyFn.self)
        )
    }()

    private static func applyBackgroundPropertyLocked() {
        guard let fns = cgsFunctions else { return }
        let cid = fns.getConn()
        _ = fns.setProp(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }

    static func prepare() {
        lock.withLock {
            applyBackgroundPropertyLocked()
        }
    }

    static func hide() {
        lock.withLock {
            applyBackgroundPropertyLocked()
            guard !isHidden else { return }
            _ = CGDisplayHideCursor(CGMainDisplayID())
            _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            isHidden = true
        }
    }

    static func show() {
        lock.withLock {
            applyBackgroundPropertyLocked()
            if isHidden {
                _ = CGDisplayShowCursor(CGMainDisplayID())
                isHidden = false
            }
            _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        }
    }
}

@MainActor
public protocol InputCaptureDelegate: AnyObject {
    func inputCaptureDidCrossToRemote(edge: ScreenEdge, normalizedOffset: Double)
    func inputCaptureDidTriggerEmergencyReturn()
    func inputCaptureDidTriggerScreenshot()
    func inputCapture(_ capture: InputCapture, didSendRemoteHID message: WireMessage)
    func inputCapture(_ capture: InputCapture, didUpdateEdgeDragHover edge: ScreenEdge?, nearPoint: CGPoint, isNearEdge: Bool)
    func inputCaptureDidEndFileDrag(_ capture: InputCapture)
    func inputCaptureDidObserveLocalClipboardActivity()
    func inputCapture(_ capture: InputCapture, didCrossToRemoteWithFileDragOn edge: ScreenEdge, normalizedOffset: Double, urls: [URL])
    func inputCapture(_ capture: InputCapture, didHitEdgeWithPromisedFileDragOn edge: ScreenEdge, at point: CGPoint, normalizedOffset: Double)
    func inputCapture(_ capture: InputCapture, didMoveLocalDestinationDragRelayTo point: CGPoint)
    func inputCaptureDidReleaseLocalDestinationDragRelay(_ capture: InputCapture)
    func inputCaptureDidCancelLocalDestinationDragRelay(_ capture: InputCapture)
}

/// 隐藏停靠光标的透明窗口视图（使用真实全零位图游标 + 非零极微底色防 WindowServer 穿透 + .activeAlways 跟踪区）
private final class HiddenCursorOverlayView: NSView {
    static let invisibleCursor: NSCursor = makeTransparentCursor()
    private var cursorTrackingArea: NSTrackingArea?

    private static func makeTransparentCursor() -> NSCursor {
        let size = 16
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) {
            if let data = rep.bitmapData {
                memset(data, 0, rep.bytesPerRow * rep.pixelsHigh)
            }
            let image = NSImage(size: NSSize(width: size, height: size))
            image.addRepresentation(rep)
            return NSCursor(image: image, hotSpot: NSPoint(x: 8, y: 8))
        }
        return NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // 使用约 1/255 的人眼不可见底色，确保 WindowServer 命中测试绝不穿透至下层应用
        layer?.backgroundColor = NSColor(white: 0.0, alpha: 0.005).cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = cursorTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.cursorUpdate, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        Self.invisibleCursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        Self.invisibleCursor.set()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: Self.invisibleCursor)
    }
}

/// 全局 CGEventTap 输入捕获与拖拽边缘热区探测器
/// 核心事件拦截运行在独立 .userInteractive 线程的 CFRunLoop 上，完全脱离主线程并直通发送队列（零定时器/零轮询/零睡眠）
public final class InputCapture: @unchecked Sendable {
    public static let edgeShowThreshold: CGFloat = 96.0
    public static let edgeHideThreshold: CGFloat = 160.0

    @MainActor public weak var delegate: InputCaptureDelegate?

    /// 高速 HID 事件直通发送闭包（在独立捕获线程直接触发，不经过主线程）
    public var onDirectHIDSend: (@Sendable (WireMessage) -> Void)? {
        get { stateLock.withLock { _onDirectHIDSend } }
        set { stateLock.withLock { _onDirectHIDSend = newValue } }
    }

    /// 跨屏切入直通闭包：在 CGEventTap 线程同步发送 enterRemote 并绑定目标 Peer，严禁首帧鼠标移动抢跑
    public var onDirectCrossToRemote: (@Sendable (ScreenEdge, Double) -> Bool)? {
        get { stateLock.withLock { _onDirectCrossToRemote } }
        set { stateLock.withLock { _onDirectCrossToRemote = newValue } }
    }

    public var isConnected: Bool {
        get { stateLock.withLock { _isConnected } }
        set {
            let becameDisconnected = stateLock.withLock { () -> Bool in
                _isConnected = newValue
                return !newValue
            }
            if becameDisconnected {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.setControllingRemote(false)
                    self.setBeingControlledByRemote(false)
                    self.resetDragState()
                }
            }
        }
    }

    public var edgeTowardsPeer: ScreenEdge {
        get { stateLock.withLock { _edgeTowardsPeer } }
        set {
            stateLock.withLock {
                _edgeTowardsPeer = newValue
                if _activeLocalEdgesMask == 0 {
                    _activeLocalEdgesMask = newValue.bitMask
                }
            }
        }
    }

    public var activeLocalEdgesMask: UInt8 {
        get { stateLock.withLock { _activeLocalEdgesMask } }
        set { stateLock.withLock { _activeLocalEdgesMask = newValue } }
    }

    public var edgeTolerance: CGFloat {
        get { stateLock.withLock { _edgeTolerance } }
        set { stateLock.withLock { _edgeTolerance = max(0.5, min(12.0, newValue)) } }
    }

    public var isEdgeDropEnabled: Bool {
        get { stateLock.withLock { _isEdgeDropEnabled } }
        set { stateLock.withLock { _isEdgeDropEnabled = newValue } }
    }

    public var isSeamlessDragRelayEnabled: Bool {
        get { stateLock.withLock { _isSeamlessDragRelayEnabled } }
        set { stateLock.withLock { _isSeamlessDragRelayEnabled = newValue } }
    }

    public var seamlessRelayEdgesMask: UInt8 {
        get { stateLock.withLock { _seamlessRelayEdgesMask } }
        set { stateLock.withLock { _seamlessRelayEdgesMask = newValue } }
    }

    public var isDestinationDragRelayWaitingLocalRelease: Bool {
        get { stateLock.withLock { _isDestinationDragRelayWaitingLocalRelease } }
        set { stateLock.withLock { _isDestinationDragRelayWaitingLocalRelease = newValue } }
    }

    public var currentPhysicalLeftEventNumber: Int {
        stateLock.withLock {
            if _lastPhysicalLeftEventNumber > 0 {
                return Int(_lastPhysicalLeftEventNumber)
            }
            let base =
                CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
                + CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)
                + CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDown)
            let fallback = Int64(base) + 1
            _lastPhysicalLeftEventNumber = fallback
            return Int(fallback)
        }
    }

    public func setLocalDestinationNativeDragActive(_ active: Bool, eventNumber: Int64 = 0) {
        stateLock.withLock {
            _isLocalDestinationNativeDragActive = active
            if active {
                _localDestinationNativeDragEventNumber = eventNumber
                _loggedLocalNativeDragMove = false
            } else {
                _localDestinationNativeDragEventNumber = 0
                _loggedLocalNativeDragMove = false
            }
        }
    }

    public static func postSyntheticLocalDragNudge(at point: CGPoint, eventNumber: Int64) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let ev = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left) {
            ev.setIntegerValueField(.eventSourceUserData, value: InputInjector.injectedEventMagic)
            ev.setDoubleValueField(.mouseEventDeltaX, value: 0)
            ev.setDoubleValueField(.mouseEventDeltaY, value: 0)
            ev.setIntegerValueField(.mouseEventButtonNumber, value: 0)
            ev.setIntegerValueField(.mouseEventClickState, value: 1)
            if eventNumber > 0 {
                ev.setIntegerValueField(.mouseEventNumber, value: eventNumber)
            }
            ev.post(tap: .cghidEventTap)
        }
    }

    public var isF1ScreenshotEnabled: Bool {
        get { stateLock.withLock { _isF1ScreenshotEnabled } }
        set { stateLock.withLock { _isF1ScreenshotEnabled = newValue } }
    }

    public var isCmdShiftAScreenshotEnabled: Bool {
        get { stateLock.withLock { _isCmdShiftAScreenshotEnabled } }
        set { stateLock.withLock { _isCmdShiftAScreenshotEnabled = newValue } }
    }

    public var isScreenshotOverlayActive: Bool {
        get { stateLock.withLock { _isScreenshotOverlayActive } }
        set { stateLock.withLock { _isScreenshotOverlayActive = newValue } }
    }

    public var isControllingRemote: Bool {
        stateLock.withLock { _isControllingRemote }
    }

    public var isTapRunning: Bool {
        stateLock.withLock { _isTapRunning }
    }

    private let displayGeometry: DisplayGeometry
    private let stateLock = NSLock()
    private let tapLock = NSLock()

    // 快速状态快照（捕获线程与主线程共享）
    private var _isConnected: Bool = false
    private var _isControllingRemote: Bool = false
    private var _isBeingControlledByRemote: Bool = false
    private var _edgeTowardsPeer: ScreenEdge = .right
    private var _activeLocalEdgesMask: UInt8 = ScreenEdge.right.bitMask
    private var _edgeTolerance: CGFloat = 1.5
    private var _isEdgeDropEnabled: Bool = true
    private var _isSeamlessDragRelayEnabled: Bool = true
    private var _seamlessRelayEdgesMask: UInt8 = 0
    private var _isDestinationDragRelayWaitingLocalRelease: Bool = false
    private var _lastPhysicalLeftEventNumber: Int64 = 0
    private var _isLocalDestinationNativeDragActive: Bool = false
    private var _localDestinationNativeDragEventNumber: Int64 = 0
    private var _loggedLocalNativeDragMove: Bool = false
    private var _localDragHasFiles: Bool = false
    private var _localDragNeedsCaptureDrop: Bool = false
    private var _localDragInspectDone: Bool = false
    private var _lastDragInspectPoint: CGPoint = .zero
    private var _awaitingStealthCapture: Bool = false
    private var _lastRelayTrackPoint: CGPoint = .zero
    private var _hasLastRelayTrackPoint: Bool = false
    private var _isF1ScreenshotEnabled: Bool = false
    private var _isCmdShiftAScreenshotEnabled: Bool = false
    private var _isScreenshotOverlayActive: Bool = false
    private var _localHeldKeys: Set<UInt16> = []
    private var _parkPoint: CGPoint = .zero
    private var _lastCursorLocation: CGPoint = .zero
    private var _warpOrigin: CGPoint = .zero
    private var _expectWarpDelta: Bool = false
    private var _isParkedAtCenter: Bool = false
    private var _alreadyWarpedOnTap: Bool = false
    private var _remoteButtonMask: UInt8 = 0
    private var _hasActiveDropPanel: Bool = false
    private var _isDragInspectScheduled: Bool = false
    private var _didTriggerDragInspect: Bool = false
    private var _pendingCopyShortcut: Bool = false
    private var _pendingDragPoint: CGPoint = .zero
    private var _localDragStartPoint: CGPoint?
    private var _hasSlaveExitShield: Bool = false
    private var _slaveShieldPoint: CGPoint = .zero
    private var _slaveShieldWarpOrigin: CGPoint = .zero
    private var _expectSlaveShieldWarp: Bool = false
    private var _returnWarpOrigin: CGPoint = .zero
    private var _returnTargetPoint: CGPoint = .zero
    private var _expectReturnWarpDelta: Bool = false
    private var _onDirectHIDSend: (@Sendable (WireMessage) -> Void)?
    private var _onDirectCrossToRemote: (@Sendable (ScreenEdge, Double) -> Bool)?

    // 独立捕获线程资源
    private var captureThread: Thread?
    private var captureRunLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var _isTapRunning: Bool = false

    // 主线程 UI 状态
    private var terminateObserver: NSObjectProtocol?
    private var slaveExitShieldPanel: NSPanel?
    private var isUIParkedForRemote: Bool = false

    // 拖拽监测状态（仅主线程读写）
    private var lastDragChangeCount: Int = -1
    private var isDraggingLocalFiles: Bool = false
    private var cachedLocalDragURLs: [URL] = []
    private var activeDropEdge: ScreenEdge?

    public init(displayGeometry: DisplayGeometry) {
        self.displayGeometry = displayGeometry
        DisplayGeometry.configureZeroEventSuppression()
        MacCursorController.prepare()
        if Thread.isMainThread {
            self.lastDragChangeCount = NSPasteboard(name: .drag).changeCount
        }
        self.terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.emergencyRestoreCursorAssociation()
        }
    }

    deinit {
        if let observer = terminateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        stopCaptureThreadOnly()
        MacCursorController.show()
    }

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    @MainActor
    public static func requestAccessibilityPermission() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    @discardableResult
    public func startIfPermitted() -> Bool {
        guard Self.hasAccessibilityPermission() else {
            stop()
            return false
        }

        let alreadyRunning = tapLock.withLock { () -> Bool in
            if let tap = eventTap, captureThread != nil, _isTapRunning {
                CGEvent.tapEnable(tap: tap, enable: true)
                return true
            }
            return false
        }
        if alreadyRunning {
            return true
        }

        // 确保旧线程完全退出后再新建
        stopCaptureThreadOnly()

        let startupSemaphore = DispatchSemaphore(value: 0)
        var startSucceeded = false

        let thread = Thread { [weak self] in
            guard let self else {
                startupSemaphore.signal()
                return
            }
            self.runCaptureThread(startupSemaphore: startupSemaphore, resultFlag: &startSucceeded)
        }
        thread.name = "com.magickvm.hid.capture"
        thread.qualityOfService = .userInteractive
        tapLock.withLock {
            self.captureThread = thread
        }
        thread.start()
        startupSemaphore.wait()
        if startSucceeded {
            syncDragPasteboardChangeCount()
        }
        return startSucceeded
    }

    /// 同步当前 `.drag` 剪贴板 changeCount，避免自身接力或旧拖拽残留被误判为新文件拖拽
    @MainActor
    public func syncDragPasteboardChangeCount() {
        lastDragChangeCount = NSPasteboard(name: .drag).changeCount
        cachedLocalDragURLs = []
        isDraggingLocalFiles = false
        stateLock.withLock {
            _localDragHasFiles = false
            _localDragNeedsCaptureDrop = false
        }
    }

    private func runCaptureThread(startupSemaphore: DispatchSemaphore, resultFlag: UnsafeMutablePointer<Bool>) {
        let eventMask: CGEventMask = [
            CGEventType.mouseMoved,
            CGEventType.leftMouseDown,
            CGEventType.leftMouseUp,
            CGEventType.leftMouseDragged,
            CGEventType.rightMouseDown,
            CGEventType.rightMouseUp,
            CGEventType.rightMouseDragged,
            CGEventType.otherMouseDown,
            CGEventType.otherMouseUp,
            CGEventType.otherMouseDragged,
            CGEventType.scrollWheel,
            CGEventType.keyDown,
            CGEventType.keyUp,
            CGEventType.flagsChanged
        ].reduce(0) { partial, type in
            partial | (1 << type.rawValue)
        }

        let retainedSelf = Unmanaged.passRetained(self)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { proxy, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else {
                    return Unmanaged.passUnretained(event)
                }
                let capture = Unmanaged<InputCapture>.fromOpaque(userInfo).takeUnretainedValue()
                return capture.handleTapEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: retainedSelf.toOpaque()
        ) else {
            retainedSelf.release()
            tapLock.withLock {
                self._isTapRunning = false
                self.captureThread = nil
            }
            DiagnosticLogger.shared.error("hid.tap", "CGEventTap 创建失败，可能缺少辅助功能权限或被系统阻止")
            resultFlag.pointee = false
            startupSemaphore.signal()
            return
        }

        let currentLoop = CFRunLoopGetCurrent()
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(currentLoop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        tapLock.withLock {
            self.eventTap = tap
            self.runLoopSource = source
            self.captureRunLoop = currentLoop
            self._isTapRunning = true
        }
        resultFlag.pointee = true
        startupSemaphore.signal()

        CFRunLoopRun()

        // 退出 CFRunLoop 后清理所有事件监听句柄并平衡保留计数
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source {
            CFRunLoopRemoveSource(currentLoop, source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        CFMachPortInvalidate(tap)

        tapLock.withLock {
            if self.eventTap === tap { self.eventTap = nil }
            if self.runLoopSource === source { self.runLoopSource = nil }
            if self.captureRunLoop === currentLoop { self.captureRunLoop = nil }
            self.captureThread = nil
            self._isTapRunning = false
        }
        retainedSelf.release()
    }

    private func stopCaptureThreadOnly() {
        let loopToStop = tapLock.withLock { () -> CFRunLoop? in
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: false)
            }
            if let src = runLoopSource, let loop = captureRunLoop {
                CFRunLoopRemoveSource(loop, src, .commonModes)
                CFRunLoopSourceInvalidate(src)
            }
            if let tap = eventTap {
                CFMachPortInvalidate(tap)
            }
            _isTapRunning = false
            return captureRunLoop
        }
        if let loopToStop {
            CFRunLoopStop(loopToStop)
        }
    }

    private func performOnCaptureRunLoop(_ block: @escaping @Sendable () -> Void) {
        let loop = tapLock.withLock { _isTapRunning ? captureRunLoop : nil }
        guard let loop else {
            block()
            return
        }
        if CFRunLoopGetCurrent() === loop {
            block()
        } else {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, block)
            CFRunLoopWakeUp(loop)
        }
    }

    @MainActor
    public func stop() {
        stopCaptureThreadOnly()
        setControllingRemote(false)
        setBeingControlledByRemote(false)
        resetDragState()
    }

    public func setBeingControlledByRemote(_ active: Bool) {
        let shouldCleanParkUI = stateLock.withLock { () -> Bool in
            _isBeingControlledByRemote = active
            if active {
                _hasSlaveExitShield = false
                _expectSlaveShieldWarp = false
                // 若双端几乎同时跨屏，立即原子退出主控标志并清理本机隐藏停靠窗态
                let wasControlling = _isControllingRemote
                _isControllingRemote = false
                _remoteButtonMask = 0
                _alreadyWarpedOnTap = false
                _expectWarpDelta = false
                _isParkedAtCenter = false
                _expectReturnWarpDelta = false
                return wasControlling
            }
            return false
        }
        if active {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.slaveExitShieldPanel?.orderOut(nil)
                    if shouldCleanParkUI || self.isUIParkedForRemote {
                        self.isUIParkedForRemote = false
                        NSCursor.setHiddenUntilMouseMoves(false)
                        NSCursor.arrow.set()
                        self.performOnCaptureRunLoop {
                            MacCursorController.show()
                        }
                    }
                }
            }
        }
    }

    /// 在从机退出被动控制时放置非激活透明光标遮罩（直到本机物理移动/点击才恢复本机光标）
    @MainActor
    public func showSlaveExitCursorShield(from previousPoint: CGPoint, at hidePoint: CGPoint) {
        let alreadyControllingOrControlled = stateLock.withLock { () -> Bool in
            guard !_isControllingRemote && !_isBeingControlledByRemote else {
                return true
            }
            _hasSlaveExitShield = true
            _slaveShieldPoint = hidePoint
            _slaveShieldWarpOrigin = previousPoint
            _expectSlaveShieldWarp = true
            return false
        }
        guard !alreadyControllingOrControlled else { return }

        let size: CGFloat = 24
        let quartzRect = CGRect(x: hidePoint.x - size * 0.5, y: hidePoint.y - size * 0.5, width: size, height: size)
        let appKitRect = displayGeometry.quartzToAppKitRect(quartzRect)

        let panel: NSPanel
        if let existing = slaveExitShieldPanel {
            panel = existing
            panel.setFrame(appKitRect, display: true)
        } else {
            let created = NSPanel(
                contentRect: appKitRect,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isFloatingPanel = false
            created.animationBehavior = .none
            created.isReleasedWhenClosed = false
            created.isOpaque = false
            created.backgroundColor = NSColor(white: 0.0, alpha: 0.005)
            created.hasShadow = false
            created.level = .screenSaver
            created.hidesOnDeactivate = false
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            created.ignoresMouseEvents = false
            let view = HiddenCursorOverlayView(frame: NSRect(origin: .zero, size: appKitRect.size))
            created.contentView = view
            self.slaveExitShieldPanel = created
            panel = created
        }

        // 仅置顶而不夺取前台焦点的遮罩：同时在 WindowServer 层隐藏硬件光标，直到用户主动拨动本机鼠标
        panel.orderFrontRegardless()
        panel.invalidateCursorRects(for: panel.contentView ?? NSView())
        HiddenCursorOverlayView.invisibleCursor.set()
        performOnCaptureRunLoop { [weak self] in
            let stillShielded = self?.stateLock.withLock {
                self?._hasSlaveExitShield == true && self?._isControllingRemote == false && self?._isBeingControlledByRemote == false
            } ?? false
            guard stillShielded else { return }
            MacCursorController.hide()
            DisplayGeometry.configureZeroEventSuppression()
            CGWarpMouseCursorPosition(hidePoint)
        }
    }

    @MainActor
    public func hideSlaveExitCursorShield() {
        let shouldShow = stateLock.withLock { () -> Bool in
            _hasSlaveExitShield = false
            _expectSlaveShieldWarp = false
            return !_isControllingRemote
        }
        slaveExitShieldPanel?.orderOut(nil)
        if shouldShow {
            performOnCaptureRunLoop {
                MacCursorController.show()
            }
        }
    }

    @MainActor
    public func setControllingRemote(_ active: Bool, returnPoint: CGPoint? = nil) {
        if active {
            let mainBounds = displayGeometry.mainDisplayBounds
            let parkPt = Self.computeParkPoint(in: mainBounds)
            let (alreadyControlling, alreadyWarped) = stateLock.withLock { () -> (Bool, Bool) in
                let prev = _isControllingRemote
                let warped = _alreadyWarpedOnTap
                _isControllingRemote = true
                _alreadyWarpedOnTap = false
                _hasSlaveExitShield = false
                _expectSlaveShieldWarp = false
                _isDestinationDragRelayWaitingLocalRelease = false
                _isLocalDestinationNativeDragActive = false
                _localDestinationNativeDragEventNumber = 0
                if !prev && !warped {
                    _remoteButtonMask = 0
                    _parkPoint = parkPt
                    _lastCursorLocation = parkPt
                    _warpOrigin = parkPt
                    _expectWarpDelta = false
                    _isParkedAtCenter = true
                }
                return (prev, warped)
            }
            if alreadyControlling && isUIParkedForRemote {
                return
            }

            resetDragState()
            isUIParkedForRemote = true
            slaveExitShieldPanel?.orderOut(nil)

            // 若由 CGEventTap 在高优先级线程原子切入且已完成隐藏与中心停靠，绝不覆盖 _warpOrigin 或重复 Warp
            if !alreadyControlling && !alreadyWarped {
                performOnCaptureRunLoop { [weak self] in
                    guard let self else { return }
                    let stillControlling = self.stateLock.withLock { self._isControllingRemote }
                    guard stillControlling else { return }
                    MacCursorController.hide()
                    DisplayGeometry.configureZeroEventSuppression()
                    CGWarpMouseCursorPosition(parkPt)
                    _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
                }
            }
        } else {
            let (wasControlling, isNowBeingControlled) = stateLock.withLock { () -> (Bool, Bool) in
                let prev = _isControllingRemote
                _isControllingRemote = false
                _remoteButtonMask = 0
                _alreadyWarpedOnTap = false
                _expectWarpDelta = false
                _isParkedAtCenter = false
                if let point = returnPoint, !_isBeingControlledByRemote {
                    _returnWarpOrigin = _lastCursorLocation
                    _returnTargetPoint = point
                    _expectReturnWarpDelta = true
                } else {
                    _expectReturnWarpDelta = false
                }
                return (prev, _isBeingControlledByRemote)
            }
            let wasParked = isUIParkedForRemote
            isUIParkedForRemote = false

            if !wasControlling && !wasParked {
                if let point = returnPoint, !isNowBeingControlled {
                    performOnCaptureRunLoop { [weak self] in
                        guard let self else { return }
                        let canRestore = self.stateLock.withLock { !self._isControllingRemote && !self._isBeingControlledByRemote }
                        guard canRestore else { return }
                        DisplayGeometry.configureZeroEventSuppression()
                        CGWarpMouseCursorPosition(point)
                    }
                }
                return
            }

            NSCursor.setHiddenUntilMouseMoves(false)
            if !isNowBeingControlled {
                NSCursor.arrow.set()
            }
            performOnCaptureRunLoop { [weak self] in
                guard let self else { return }
                let (reEnteredControlling, nowBeingControlled, hasShield) = self.stateLock.withLock {
                    (self._isControllingRemote, self._isBeingControlledByRemote, self._hasSlaveExitShield)
                }
                guard !reEnteredControlling else { return }
                DisplayGeometry.configureZeroEventSuppression()
                _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
                if let point = returnPoint, !nowBeingControlled {
                    CGWarpMouseCursorPosition(point)
                }
                if !nowBeingControlled && !hasShield {
                    MacCursorController.show()
                }
            }
        }
    }

    /// 隐形捕获（NSFilePromiseReceiver / 沙盒临时容器）完成后切入远端并保持左键按住状态，实现无缝接力
    @MainActor
    public func enterRemoteHoldingLeftButton(edge: ScreenEdge, normalizedOffset: Double) {
        let mainBounds = displayGeometry.mainDisplayBounds
        let parkPt = Self.computeParkPoint(in: mainBounds)
        let entered = stateLock.withLock { () -> Bool in
            guard _isConnected, !_isBeingControlledByRemote else { return false }
            _awaitingStealthCapture = false
            _localDragHasFiles = false
            _localDragNeedsCaptureDrop = false
            _localDragInspectDone = false
            _isControllingRemote = true
            _remoteButtonMask = 0x01
            _parkPoint = parkPt
            _lastCursorLocation = parkPt
            _warpOrigin = parkPt
            _expectWarpDelta = false
            _isParkedAtCenter = true
            _alreadyWarpedOnTap = true
            _hasSlaveExitShield = false
            _expectSlaveShieldWarp = false
            return true
        }
        guard entered else { return }
        resetDragState()
        isUIParkedForRemote = true
        slaveExitShieldPanel?.orderOut(nil)
        performOnCaptureRunLoop { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({ self._isControllingRemote }) else { return }
            MacCursorController.hide()
            DisplayGeometry.configureZeroEventSuppression()
            CGWarpMouseCursorPosition(parkPt)
            _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
        }
        delegate?.inputCaptureDidCrossToRemote(edge: edge, normalizedOffset: normalizedOffset)
    }

    public func emergencyRestoreCursorAssociation() {
        stateLock.withLock {
            _isControllingRemote = false
            _isBeingControlledByRemote = false
            _isLocalDestinationNativeDragActive = false
            _localDestinationNativeDragEventNumber = 0
            _remoteButtonMask = 0
            _hasSlaveExitShield = false
            _expectSlaveShieldWarp = false
            _expectWarpDelta = false
            _isParkedAtCenter = false
            _alreadyWarpedOnTap = false
            _localHeldKeys.removeAll()
        }
        performOnCaptureRunLoop {
            DisplayGeometry.configureZeroEventSuppression()
            MacCursorController.show()
        }
        let restoreUI = { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.isUIParkedForRemote = false
                NSCursor.setHiddenUntilMouseMoves(false)
                NSCursor.arrow.set()
                self.slaveExitShieldPanel?.orderOut(nil)
            }
        }
        if Thread.isMainThread {
            restoreUI()
        } else {
            DispatchQueue.main.async(execute: restoreUI)
        }
    }

    private static func computeParkPoint(in mainBounds: CGRect) -> CGPoint {
        guard mainBounds.width > 16, mainBounds.height > 16 else {
            return CGPoint(x: mainBounds.midX, y: mainBounds.midY)
        }
        return CGPoint(x: mainBounds.midX, y: mainBounds.midY)
    }

    // MARK: - CGEventTap 主回调（运行在独立高优先级线程）

    private func handleTapEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            DiagnosticLogger.shared.recordTapDisabled(byTimeout: type == .tapDisabledByTimeout)
            let tap = tapLock.withLock { eventTap }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // 放行由 InputInjector 自身注入的事件，防止循环拦截与额外开销
        if event.getIntegerValueField(.eventSourceUserData) == InputInjector.injectedEventMagic {
            return Unmanaged.passUnretained(event)
        }

        let (controlling, beingControlled, connected, dropEnabled, edgesMask, tol, f1Enabled, cmdShiftEnabled, snipActive) = stateLock.withLock {
            (
                _isControllingRemote,
                _isBeingControlledByRemote,
                _isConnected,
                _isEdgeDropEnabled,
                _activeLocalEdgesMask,
                _edgeTolerance,
                _isF1ScreenshotEnabled,
                _isCmdShiftAScreenshotEnabled,
                _isScreenshotOverlayActive
            )
        }

        if controlling {
            return handleRemoteControlEvent(type: type, event: event)
        } else if beingControlled {
            // 被对端控制期间，除了紧急退出热键，也允许通过从机本机键盘直接触发截图标注
            if type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged || type == .leftMouseDown || type == .rightMouseDown {
            let isMoveEvent = (type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged)
            enum ShieldAction {
                case none
                case swallowWarp
                case dismiss
            }
            let shieldAct = stateLock.withLock { () -> ShieldAction in
                guard _hasSlaveExitShield else { return .none }
                if isMoveEvent && _expectSlaveShieldWarp {
                    let dx = event.getDoubleValueField(.mouseEventDeltaX)
                    let dy = event.getDoubleValueField(.mouseEventDeltaY)
                    if (dx == 0 && dy == 0) || WarpDeltaFilter.shouldSuppress(
                        dx: dx,
                        dy: dy,
                        eventLocation: event.location,
                        parkPoint: _slaveShieldPoint,
                        warpOrigin: _slaveShieldWarpOrigin
                    ) {
                        _expectSlaveShieldWarp = false
                        return .swallowWarp
                    }
                }
                _hasSlaveExitShield = false
                _expectSlaveShieldWarp = false
                return .dismiss
            }
            switch shieldAct {
            case .swallowWarp:
                return Unmanaged.passUnretained(event)
            case .dismiss:
                MacCursorController.show()
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.slaveExitShieldPanel?.orderOut(nil)
                    }
                }
            case .none:
                break
            }
        }

        if type == .keyDown {
                let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                let flags = event.flags
                if keyCode == 53 && flags.contains(.maskControl) && flags.contains(.maskAlternate) {
                    Task { @MainActor [weak self] in
                        self?.delegate?.inputCaptureDidTriggerEmergencyReturn()
                    }
                    return nil
                }
                if ScreenshotGeometry.isScreenshotHotkey(
                    keyCode: keyCode,
                    cgFlagsRaw: flags.rawValue,
                    f1Enabled: f1Enabled,
                    cmdShiftEnabled: cmdShiftEnabled
                ) {
                    Task { @MainActor [weak self] in
                        self?.delegate?.inputCaptureDidTriggerScreenshot()
                    }
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)
        } else {
            return handleLocalModeEvent(
                type: type,
                event: event,
                connected: connected,
                dropEnabled: dropEnabled,
                edgesMask: edgesMask,
                tol: tol,
                f1Enabled: f1Enabled,
                cmdShiftEnabled: cmdShiftEnabled,
                snipActive: snipActive
            )
        }
    }

    private func handleLocalModeEvent(
        type: CGEventType,
        event: CGEvent,
        connected: Bool,
        dropEnabled: Bool,
        edgesMask: UInt8,
        tol: CGFloat,
        f1Enabled: Bool,
        cmdShiftEnabled: Bool,
        snipActive: Bool
    ) -> Unmanaged<CGEvent>? {
        if type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged || type == .leftMouseDown || type == .rightMouseDown {
            let isMoveEvent = (type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged)
            enum ShieldAction {
                case none
                case swallowWarp
                case dismiss
            }
            let shieldAct = stateLock.withLock { () -> ShieldAction in
                guard _hasSlaveExitShield else { return .none }
                if isMoveEvent && _expectSlaveShieldWarp {
                    let dx = event.getDoubleValueField(.mouseEventDeltaX)
                    let dy = event.getDoubleValueField(.mouseEventDeltaY)
                    if (dx == 0 && dy == 0) || WarpDeltaFilter.shouldSuppress(
                        dx: dx,
                        dy: dy,
                        eventLocation: event.location,
                        parkPoint: _slaveShieldPoint,
                        warpOrigin: _slaveShieldWarpOrigin
                    ) {
                        _expectSlaveShieldWarp = false
                        return .swallowWarp
                    }
                }
                _hasSlaveExitShield = false
                _expectSlaveShieldWarp = false
                return .dismiss
            }
            switch shieldAct {
            case .swallowWarp:
                return Unmanaged.passUnretained(event)
            case .dismiss:
                MacCursorController.show()
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.slaveExitShieldPanel?.orderOut(nil)
                    }
                }
            case .none:
                break
            }
        }

        if type == .keyDown {
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            if keyCode == 53 && stateLock.withLock({ _isDestinationDragRelayWaitingLocalRelease }) {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.delegate?.inputCaptureDidCancelLocalDestinationDragRelay(self)
                }
                return nil
            }
            if ScreenshotGeometry.isScreenshotHotkey(
                keyCode: keyCode,
                cgFlagsRaw: flags.rawValue,
                f1Enabled: f1Enabled,
                cmdShiftEnabled: cmdShiftEnabled
            ) {
                Task { @MainActor [weak self] in
                    self?.delegate?.inputCaptureDidTriggerScreenshot()
                }
                return nil
            }
            if connected && (keyCode == 8 || keyCode == 7) && flags.contains(.maskCommand) {
                stateLock.withLock {
                    _pendingCopyShortcut = true
                }
            }
            stateLock.withLock {
                _ = _localHeldKeys.insert(keyCode)
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyUp {
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            stateLock.withLock {
                _ = _localHeldKeys.remove(keyCode)
            }
        }

        guard connected else { return Unmanaged.passUnretained(event) }

        switch type {
        case .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            if keyCode == 8 || keyCode == 7 {
                let triggered = stateLock.withLock { () -> Bool in
                    let p = _pendingCopyShortcut
                    if p { _pendingCopyShortcut = false }
                    return p
                }
                if triggered {
                    Task { @MainActor [weak self] in
                        self?.delegate?.inputCaptureDidObserveLocalClipboardActivity()
                    }
                }
            }
            return Unmanaged.passUnretained(event)

        case .flagsChanged:
            if !event.flags.contains(.maskCommand) {
                let triggered = stateLock.withLock { () -> Bool in
                    let p = _pendingCopyShortcut
                    if p { _pendingCopyShortcut = false }
                    return p
                }
                if triggered {
                    Task { @MainActor [weak self] in
                        self?.delegate?.inputCaptureDidObserveLocalClipboardActivity()
                    }
                }
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseDown:
            let evNum = event.getIntegerValueField(.mouseEventNumber)
            stateLock.withLock {
                if evNum > 0 {
                    _lastPhysicalLeftEventNumber = evNum
                }
                _isLocalDestinationNativeDragActive = false
                _localDestinationNativeDragEventNumber = 0
            }
            if !snipActive && dropEnabled {
                let loc = event.location
                stateLock.withLock {
                    _localDragStartPoint = loc
                    _lastDragInspectPoint = loc
                    _lastRelayTrackPoint = loc
                    _hasLastRelayTrackPoint = true
                    _localDragHasFiles = false
                    _localDragNeedsCaptureDrop = false
                    _localDragInspectDone = false
                    _awaitingStealthCapture = false
                }
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseDragged:
            let loc = event.location
            let (isDestRelayWaiting, isNativeDrag, nativeEvNum) = stateLock.withLock {
                (
                    _isDestinationDragRelayWaitingLocalRelease,
                    _isLocalDestinationNativeDragActive,
                    _localDestinationNativeDragEventNumber
                )
            }
            if isNativeDrag {
                event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                if nativeEvNum > 0 {
                    event.setIntegerValueField(.mouseEventNumber, value: nativeEvNum)
                }
                return Unmanaged.passUnretained(event)
            }
            if isDestRelayWaiting {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.delegate?.inputCapture(self, didMoveLocalDestinationDragRelayTo: loc)
                }
                return Unmanaged.passUnretained(event)
            }
            if !snipActive && dropEnabled && edgesMask != 0 {
                let (seamlessOn, relayMask, awaitingStealth, prevPoint, hasPrev, dragStart, inspectDone, lastInspectPt, hasFiles, needsCapture) = stateLock.withLock {
                    let prev = _lastRelayTrackPoint
                    let hadPrev = _hasLastRelayTrackPoint
                    _lastRelayTrackPoint = loc
                    _hasLastRelayTrackPoint = true
                    return (
                        _isSeamlessDragRelayEnabled,
                        _seamlessRelayEdgesMask,
                        _awaitingStealthCapture,
                        prev,
                        hadPrev,
                        _localDragStartPoint,
                        _localDragInspectDone,
                        _lastDragInspectPoint,
                        _localDragHasFiles,
                        _localDragNeedsCaptureDrop
                    )
                }
                if awaitingStealth {
                    return Unmanaged.passUnretained(event)
                }

                let movedEnough = dragStart.map { hypot(loc.x - $0.x, loc.y - $0.y) >= 12.0 } ?? true
                let movedSinceInspect = hypot(loc.x - lastInspectPt.x, loc.y - lastInspectPt.y) >= 28.0

                // 未检测到文件时，支持延迟写入 drag pasteboard 的应用在移动 >= 28pt 后最多探测一次（避免每帧派发）
                if movedEnough && !hasFiles && (!inspectDone || movedSinceInspect) {
                    let shouldInspect = stateLock.withLock { () -> Bool in
                        if _isDragInspectScheduled { return false }
                        _pendingDragPoint = loc
                        _lastDragInspectPoint = loc
                        _isDragInspectScheduled = true
                        return true
                    }
                    if shouldInspect {
                        Task { @MainActor [weak self] in
                            self?.drainPendingFileDragInspection()
                        }
                    }
                }

                // 若当前有活跃的文件拖拽且开启了无缝接力，优先检测是否撞击支持 v3 接力的边缘（使用原始硬件位移防止贴边被钳位成 0）
                if seamlessOn && relayMask != 0 && movedEnough && hasFiles {
                    let rawDX = event.getDoubleValueField(.mouseEventDeltaX)
                    let rawDY = event.getDoubleValueField(.mouseEventDeltaY)
                    let dx = (rawDX != 0 || rawDY != 0) ? rawDX : (hasPrev ? (loc.x - prevPoint.x) : 0)
                    let dy = (rawDX != 0 || rawDY != 0) ? rawDY : (hasPrev ? (loc.y - prevPoint.y) : 0)
                    var hitRelayEdge: ScreenEdge?
                    var hitNormalized: Double = 0.5
                    for edge in ScreenEdge.allCases where (relayMask & edge.bitMask) != 0 {
                        let bounds = displayGeometry.edgeBounds(for: edge)
                        if let normalized = ScreenGeometry.checkEdgeCrossing(
                            point: loc,
                            delta: CGVector(dx: dx, dy: dy),
                            bounds: bounds,
                            activeEdge: edge,
                            tolerance: max(tol, 3.0)
                        ) {
                            hitRelayEdge = edge
                            hitNormalized = normalized
                            break
                        }
                    }
                    if let hitEdge = hitRelayEdge {
                        if needsCapture {
                            let shouldTriggerStealth = stateLock.withLock { () -> Bool in
                                guard !_awaitingStealthCapture else { return false }
                                _awaitingStealthCapture = true
                                return true
                            }
                            if shouldTriggerStealth {
                                let norm = hitNormalized
                                Task { @MainActor [weak self] in
                                    guard let self else { return }
                                    self.delegate?.inputCapture(
                                        self,
                                        didHitEdgeWithPromisedFileDragOn: hitEdge,
                                        at: loc,
                                        normalizedOffset: norm
                                    )
                                }
                            }
                            return Unmanaged.passUnretained(event)
                        }

                        // 必须先发 Esc + leftMouseUp 取消本机 CoreDrag，再隐藏光标并切至中心停靠点
                        Self.postSyntheticDragCancelEscapeAndLeftUp(at: loc)
                        if crossToRemoteHoldingLeftButtonOnTap(edge: hitEdge, normalizedOffset: hitNormalized, loc: loc) {
                            let norm = hitNormalized
                            DispatchQueue.main.async { [weak self] in
                                guard let self else { return }
                                MainActor.assumeIsolated {
                                    let urls = self.cachedLocalDragURLs
                                    self.cachedLocalDragURLs = []
                                    self.delegate?.inputCapture(
                                        self,
                                        didCrossToRemoteWithFileDragOn: hitEdge,
                                        normalizedOffset: norm,
                                        urls: urls
                                    )
                                }
                            }
                            return nil
                        }
                    }
                }

                // 旧版边缘投送热区仅对不支持 v3 无缝接力的边缘启用
                let fallbackMask = seamlessOn ? (edgesMask & ~relayMask) : edgesMask
                if fallbackMask != 0 {
                    var nearFallbackEdge = false
                    for edge in ScreenEdge.allCases where (fallbackMask & edge.bitMask) != 0 {
                        let bounds = displayGeometry.edgeBounds(for: edge)
                        if ScreenGeometry.isNearEdge(
                            point: loc,
                            bounds: bounds,
                            edge: edge,
                            threshold: Self.edgeHideThreshold
                        ) {
                            nearFallbackEdge = true
                            break
                        }
                    }
                    let shouldSchedule = stateLock.withLock { () -> Bool in
                        guard _hasActiveDropPanel || (nearFallbackEdge && movedEnough) else {
                            return false
                        }
                        _pendingDragPoint = loc
                        _didTriggerDragInspect = true
                        if _isDragInspectScheduled {
                            return false
                        }
                        _isDragInspectScheduled = true
                        return true
                    }
                    if shouldSchedule {
                        Task { @MainActor [weak self] in
                            self?.drainPendingFileDragInspection()
                        }
                    }
                }
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseUp:
            let (isNativeDrag, nativeEvNum) = stateLock.withLock { () -> (Bool, Int64) in
                let active = _isLocalDestinationNativeDragActive
                let num = _localDestinationNativeDragEventNumber
                if active {
                    _isLocalDestinationNativeDragActive = false
                    _localDestinationNativeDragEventNumber = 0
                }
                return (active, num)
            }
            if isNativeDrag {
                event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                if nativeEvNum > 0 {
                    event.setIntegerValueField(.mouseEventNumber, value: nativeEvNum)
                }
                DiagnosticLogger.shared.info("drag.relay", "透传本地原生接力左键松开: evNum=\(nativeEvNum)")
                return Unmanaged.passUnretained(event)
            }
            if stateLock.withLock({ _isDestinationDragRelayWaitingLocalRelease }) {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.delegate?.inputCaptureDidReleaseLocalDestinationDragRelay(self)
                }
            }
            if dropEnabled {
                let needsReset = stateLock.withLock { () -> Bool in
                    _localDragStartPoint = nil
                    _hasLastRelayTrackPoint = false
                    _localDragHasFiles = false
                    _localDragNeedsCaptureDrop = false
                    _localDragInspectDone = false
                    _awaitingStealthCapture = false
                    let hadFlag = _hasActiveDropPanel || _didTriggerDragInspect
                    _didTriggerDragInspect = false
                    _isDragInspectScheduled = false
                    return hadFlag
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastDragChangeCount = NSPasteboard(name: .drag).changeCount
                    self.cachedLocalDragURLs = []
                    if needsReset && (self.isDraggingLocalFiles || self.activeDropEdge != nil) {
                        self.resetDragState(notifyHide: false)
                        self.delegate?.inputCaptureDidEndFileDrag(self)
                    } else {
                        self.isDraggingLocalFiles = false
                    }
                }
            }
            Task { @MainActor [weak self] in
                self?.delegate?.inputCaptureDidObserveLocalClipboardActivity()
            }
            return Unmanaged.passUnretained(event)

        case .mouseMoved:
            let (isNativeDrag, nativeEvNum) = stateLock.withLock {
                (_isLocalDestinationNativeDragActive, _localDestinationNativeDragEventNumber)
            }
            if isNativeDrag {
                let loc = event.location
                if CGEventSource.buttonState(.hidSystemState, button: .left) {
                    event.type = .leftMouseDragged
                    event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
                    event.setIntegerValueField(.mouseEventClickState, value: 1)
                    if nativeEvNum > 0 {
                        event.setIntegerValueField(.mouseEventNumber, value: nativeEvNum)
                    }
                    let shouldLog = stateLock.withLock { () -> Bool in
                        guard !_loggedLocalNativeDragMove else { return false }
                        _loggedLocalNativeDragMove = true
                        return true
                    }
                    if shouldLog {
                        DiagnosticLogger.shared.info("drag.relay", "桥接 mouseMoved -> leftMouseDragged 以驱动本地 CoreDrag: evNum=\(nativeEvNum)")
                    }
                    return Unmanaged.passUnretained(event)
                } else {
                    stateLock.withLock {
                        _isLocalDestinationNativeDragActive = false
                        _localDestinationNativeDragEventNumber = 0
                    }
                    DiagnosticLogger.shared.info("drag.relay", "检测到物理左键已松开，补发 leftMouseUp 结束本地 CoreDrag: evNum=\(nativeEvNum)")
                    let src = CGEventSource(stateID: .hidSystemState)
                    if let upEv = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: loc, mouseButton: .left) {
                        upEv.setIntegerValueField(.eventSourceUserData, value: InputInjector.injectedEventMagic)
                        upEv.setIntegerValueField(.mouseEventButtonNumber, value: 0)
                        upEv.setIntegerValueField(.mouseEventClickState, value: 1)
                        if nativeEvNum > 0 {
                            upEv.setIntegerValueField(.mouseEventNumber, value: nativeEvNum)
                        }
                        upEv.post(tap: .cghidEventTap)
                    }
                    return Unmanaged.passUnretained(event)
                }
            }
            if stateLock.withLock({ _isDestinationDragRelayWaitingLocalRelease }) {
                let loc = event.location
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.delegate?.inputCapture(self, didMoveLocalDestinationDragRelayTo: loc)
                }
            }
            guard edgesMask != 0 else { return Unmanaged.passUnretained(event) }
            let loc = event.location
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            let suppressReturnDelta = stateLock.withLock { () -> Bool in
                guard _expectReturnWarpDelta else { return false }
                if WarpDeltaFilter.shouldSuppress(
                    dx: dx,
                    dy: dy,
                    eventLocation: loc,
                    parkPoint: _returnTargetPoint,
                    warpOrigin: _returnWarpOrigin
                ) || (dx == 0 && dy == 0) {
                    _expectReturnWarpDelta = false
                    return true
                }
                _expectReturnWarpDelta = false
                return false
            }
            if suppressReturnDelta {
                return Unmanaged.passUnretained(event)
            }
            if snipActive {
                return Unmanaged.passUnretained(event)
            }
            var crossedEdge: ScreenEdge?
            var crossedNormalized: Double = 0.5
            for edge in ScreenEdge.allCases where (edgesMask & edge.bitMask) != 0 {
                let bounds = displayGeometry.edgeBounds(for: edge)
                if let normalized = ScreenGeometry.checkEdgeCrossing(
                    point: loc,
                    delta: CGVector(dx: dx, dy: dy),
                    bounds: bounds,
                    activeEdge: edge,
                    tolerance: tol
                ) {
                    crossedEdge = edge
                    crossedNormalized = normalized
                    break
                }
            }
            if let hitEdge = crossedEdge {
                let (canEnter, directCross) = stateLock.withLock { () -> (Bool, (@Sendable (ScreenEdge, Double) -> Bool)?) in
                    guard !_isControllingRemote, !_isBeingControlledByRemote, _isConnected else {
                        return (false, nil)
                    }
                    return (true, _onDirectCrossToRemote)
                }
                guard canEnter else { return Unmanaged.passUnretained(event) }

                // 先在当前事件线程同步发送 enterRemote 并绑定目标 Peer，严禁后续 hidMouseMove 抢跑
                if let directCross, !directCross(hitEdge, crossedNormalized) {
                    return Unmanaged.passUnretained(event)
                }

                let mainBounds = displayGeometry.mainDisplayBounds
                let parkPt = Self.computeParkPoint(in: mainBounds)
                let entered = stateLock.withLock { () -> Bool in
                    guard !_isControllingRemote, !_isBeingControlledByRemote, _isConnected else {
                        return false
                    }
                    _isControllingRemote = true
                    _remoteButtonMask = 0
                    _parkPoint = parkPt
                    _lastCursorLocation = parkPt
                    _warpOrigin = loc
                    _expectWarpDelta = true
                    _isParkedAtCenter = false
                    _alreadyWarpedOnTap = true
                    _hasSlaveExitShield = false
                    _expectSlaveShieldWarp = false
                    return true
                }
                if entered {
                    // 严格先在后台连接隐藏硬件光标，再停靠至主屏中心并解除光标物理联动，杜绝跳变闪现与边缘回流
                    MacCursorController.hide()
                    DisplayGeometry.configureZeroEventSuppression()
                    CGWarpMouseCursorPosition(parkPt)
                    _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
                    let normVal = crossedNormalized
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.delegate?.inputCaptureDidCrossToRemote(edge: hitEdge, normalizedOffset: normVal)
                        }
                    }
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleRemoteControlEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .keyDown:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            // 紧急切回快捷键：Control + Option + Esc (keyCode == 53)
            if keyCode == 53 && flags.contains(.maskControl) && flags.contains(.maskAlternate) {
                Task { @MainActor [weak self] in
                    self?.delegate?.inputCaptureDidTriggerEmergencyReturn()
                }
                return nil
            }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            dispatchHID(.hidKey(
                keyCode: keyCode,
                isDown: true,
                isRepeat: isRepeat,
                flags: flags.rawValue
            ))
            return nil

        case .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            // 若该键在跨屏前已在本机按下，则必须把 keyUp 放行给本机以闭合生命周期，避免本机卡键
            let wasHeldLocally = stateLock.withLock { _localHeldKeys.remove(keyCode) != nil }
            if wasHeldLocally {
                return Unmanaged.passUnretained(event)
            }
            let flags = event.flags
            dispatchHID(.hidKey(
                keyCode: keyCode,
                isDown: false,
                isRepeat: false,
                flags: flags.rawValue
            ))
            return nil

        case .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            dispatchHID(.hidFlagsChanged(keyCode: keyCode, flags: flags.rawValue))
            return nil

        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            let loc = event.location
            let mainBounds = displayGeometry.mainDisplayBounds
            let maxDriftX = max(120.0, min(320.0, mainBounds.width * 0.25))
            let maxDriftY = max(100.0, min(240.0, mainBounds.height * 0.25))

            enum MoveDecision {
                case swallow
                case forwardAndRewarp(UInt8, CGPoint)
                case forward(UInt8)
            }

            let decision = stateLock.withLock { () -> MoveDecision in
                let mask = _remoteButtonMask
                let parkPt = _parkPoint
                _lastCursorLocation = loc

                let nearPark = abs(loc.x - parkPt.x) <= 96.0 && abs(loc.y - parkPt.y) <= 96.0
                if nearPark {
                    _isParkedAtCenter = true
                }

                if _expectWarpDelta {
                    if WarpDeltaFilter.shouldSuppress(
                        dx: dx,
                        dy: dy,
                        eventLocation: loc,
                        parkPoint: parkPt,
                        warpOrigin: _warpOrigin
                    ) {
                        _expectWarpDelta = false
                        return .swallow
                    }
                    if nearPark {
                        _expectWarpDelta = false
                    }
                }

                // 若光标漂移出主屏安全中心区，将其安全拉回中心，但绝不吞掉当前这帧真实鼠标位移
                if _isParkedAtCenter && (abs(loc.x - parkPt.x) > maxDriftX || abs(loc.y - parkPt.y) > maxDriftY) {
                    _warpOrigin = loc
                    _expectWarpDelta = true
                    _isParkedAtCenter = false
                    _lastCursorLocation = parkPt
                    return .forwardAndRewarp(mask, parkPt)
                }

                return .forward(mask)
            }

            switch decision {
            case .swallow:
                return nil
            case .forwardAndRewarp(let mask, let parkPt):
                if dx != 0 || dy != 0 {
                    dispatchHID(.hidMouseMove(dx: dx, dy: dy, buttonMask: mask))
                }
                DisplayGeometry.configureZeroEventSuppression()
                CGWarpMouseCursorPosition(parkPt)
                _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
                return nil
            case .forward(let mask):
                if dx != 0 || dy != 0 {
                    dispatchHID(.hidMouseMove(dx: dx, dy: dy, buttonMask: mask))
                }
                return nil
            }

        case .leftMouseDown:
            let evNum = event.getIntegerValueField(.mouseEventNumber)
            stateLock.withLock {
                if evNum > 0 {
                    _lastPhysicalLeftEventNumber = evNum
                }
                _remoteButtonMask |= 0x01
            }
            sendMouseButton(button: 0, isDown: true, event: event)
            return nil

        case .leftMouseUp:
            stateLock.withLock { _remoteButtonMask &= ~0x01 }
            sendMouseButton(button: 0, isDown: false, event: event)
            return nil

        case .rightMouseDown:
            stateLock.withLock { _remoteButtonMask |= 0x02 }
            sendMouseButton(button: 1, isDown: true, event: event)
            return nil

        case .rightMouseUp:
            stateLock.withLock { _remoteButtonMask &= ~0x02 }
            sendMouseButton(button: 1, isDown: false, event: event)
            return nil

        case .otherMouseDown:
            let btn = UInt8(clamping: event.getIntegerValueField(.mouseEventButtonNumber))
            stateLock.withLock { _remoteButtonMask |= 0x04 }
            sendMouseButton(button: btn, isDown: true, event: event)
            return nil

        case .otherMouseUp:
            let btn = UInt8(clamping: event.getIntegerValueField(.mouseEventButtonNumber))
            stateLock.withLock { _remoteButtonMask &= ~0x04 }
            sendMouseButton(button: btn, isDown: false, event: event)
            return nil

        case .scrollWheel:
            let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let dx: Double
            let dy: Double
            if isContinuous {
                dx = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
                dy = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            } else {
                dx = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
                dy = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            }
            if dx != 0 || dy != 0 {
                dispatchHID(.hidScroll(
                    dx: dx,
                    dy: dy,
                    isContinuous: isContinuous,
                    flags: event.flags.rawValue
                ))
            }
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func sendMouseButton(button: UInt8, isDown: Bool, event: CGEvent) {
        let clickCount = event.getIntegerValueField(.mouseEventClickState)
        dispatchHID(.hidMouseButton(
            button: button,
            isDown: isDown,
            clickCount: clickCount,
            flags: event.flags.rawValue
        ))
    }

    private func dispatchHID(_ message: WireMessage) {
        if let fastSend = stateLock.withLock({ _onDirectHIDSend }) {
            fastSend(message)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.delegate?.inputCapture(self, didSendRemoteHID: message)
        }
    }

    private func crossToRemoteHoldingLeftButtonOnTap(
        edge: ScreenEdge,
        normalizedOffset: Double,
        loc: CGPoint
    ) -> Bool {
        let (canEnter, directCross) = stateLock.withLock { () -> (Bool, (@Sendable (ScreenEdge, Double) -> Bool)?) in
            guard !_isControllingRemote, !_isBeingControlledByRemote, _isConnected else {
                return (false, nil)
            }
            return (true, _onDirectCrossToRemote)
        }
        guard canEnter else { return false }
        if let directCross, !directCross(edge, normalizedOffset) {
            return false
        }

        let mainBounds = displayGeometry.mainDisplayBounds
        let parkPt = Self.computeParkPoint(in: mainBounds)
        let entered = stateLock.withLock { () -> Bool in
            guard !_isControllingRemote, !_isBeingControlledByRemote, _isConnected else {
                return false
            }
            _isControllingRemote = true
            _remoteButtonMask = 0x01
            _parkPoint = parkPt
            _lastCursorLocation = parkPt
            _warpOrigin = loc
            _expectWarpDelta = true
            _isParkedAtCenter = false
            _alreadyWarpedOnTap = true
            _hasSlaveExitShield = false
            _expectSlaveShieldWarp = false
            return true
        }
        if entered {
            MacCursorController.hide()
            DisplayGeometry.configureZeroEventSuppression()
            CGWarpMouseCursorPosition(parkPt)
            _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.delegate?.inputCaptureDidCrossToRemote(edge: edge, normalizedOffset: normalizedOffset)
                }
            }
        }
        return entered
    }

    /// 注入带魔数的合成 Esc 与左键松开事件，干净结束本机 CoreDrag 会话而不触发系统误投递
    private static func postSyntheticDragCancelEscapeAndLeftUp(at point: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let escDown = CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: true) {
            escDown.setIntegerValueField(.eventSourceUserData, value: InputInjector.injectedEventMagic)
            escDown.post(tap: .cghidEventTap)
        }
        if let escUp = CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: false) {
            escUp.setIntegerValueField(.eventSourceUserData, value: InputInjector.injectedEventMagic)
            escUp.post(tap: .cghidEventTap)
        }
        if let leftUp = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            leftUp.setIntegerValueField(.eventSourceUserData, value: InputInjector.injectedEventMagic)
            leftUp.post(tap: .cghidEventTap)
        }
    }

    // MARK: - 拖拽文件检测与边缘热区触发（仅主线程调用）

    @MainActor
    private func drainPendingFileDragInspection() {
        let point = stateLock.withLock { () -> CGPoint in
            _isDragInspectScheduled = false
            return _pendingDragPoint
        }
        inspectFileDragAtCurrentPoint(point)
        let panelActive = activeDropEdge != nil
        stateLock.withLock {
            _hasActiveDropPanel = panelActive
        }
    }

    /// 解析拖拽剪贴板中的真实本地文件路径（解决 Finder 写入 `file:///.file/id=...` 导致 `isReadableFile` 误判的问题）
    @MainActor
    public static func resolveDraggedFileURLs(from pb: NSPasteboard) -> [URL] {
        var resolved: [URL] = []
        if let rawURLs = pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            for raw in rawURLs {
                let candidate = ((raw as NSURL).filePathURL ?? raw.standardizedFileURL)
                if candidate.isFileURL, !candidate.path.isEmpty, !candidate.path.hasPrefix("/.file/") {
                    resolved.append(candidate)
                }
            }
        }
        if resolved.isEmpty,
           let paths = pb.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String]
        {
            for path in paths where !path.isEmpty {
                resolved.append(URL(fileURLWithPath: path))
            }
        }
        return resolved
    }

    @MainActor
    private func inspectFileDragAtCurrentPoint(_ point: CGPoint) {
        guard isConnected, isEdgeDropEnabled, !isControllingRemote else { return }
        let dragPasteboard = NSPasteboard(name: .drag)
        let currentCount = dragPasteboard.changeCount
        if currentCount != lastDragChangeCount {
            lastDragChangeCount = currentCount
            let resolvedURLs = Self.resolveDraggedFileURLs(from: dragPasteboard)
            let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
            let hasPromise = dragPasteboard.availableType(from: promiseTypes) != nil
            let hasFiles = !resolvedURLs.isEmpty || hasPromise
            let allReadable = !resolvedURLs.isEmpty && resolvedURLs.allSatisfy {
                FileManager.default.isReadableFile(atPath: $0.path)
            }
            let needsCapture = !allReadable && (hasPromise || !resolvedURLs.isEmpty)
            isDraggingLocalFiles = hasFiles
            cachedLocalDragURLs = resolvedURLs
            stateLock.withLock {
                _localDragHasFiles = hasFiles
                _localDragNeedsCaptureDrop = needsCapture
                _localDragInspectDone = true
            }
        } else if stateLock.withLock({ !_localDragInspectDone }) {
            stateLock.withLock {
                _localDragHasFiles = false
                _localDragNeedsCaptureDrop = false
                _localDragInspectDone = true
            }
        }

        guard isDraggingLocalFiles else { return }

        let seamlessOn = isSeamlessDragRelayEnabled
        let relayMask = seamlessRelayEdgesMask
        let edgesMask = seamlessOn ? (activeLocalEdgesMask & ~relayMask) : activeLocalEdgesMask
        if let active = activeDropEdge {
            let bounds = displayGeometry.edgeBounds(for: active)
            if (edgesMask & active.bitMask) == 0 || !ScreenGeometry.isNearEdge(
                point: point,
                bounds: bounds,
                edge: active,
                threshold: Self.edgeHideThreshold
            ) {
                activeDropEdge = nil
                delegate?.inputCapture(self, didUpdateEdgeDragHover: nil, nearPoint: point, isNearEdge: false)
            } else {
                delegate?.inputCapture(self, didUpdateEdgeDragHover: active, nearPoint: point, isNearEdge: true)
            }
        } else {
            for candidateEdge in ScreenEdge.allCases where (edgesMask & candidateEdge.bitMask) != 0 {
                let bounds = displayGeometry.edgeBounds(for: candidateEdge)
                if ScreenGeometry.isNearEdge(
                    point: point,
                    bounds: bounds,
                    edge: candidateEdge,
                    threshold: Self.edgeShowThreshold
                ) {
                    activeDropEdge = candidateEdge
                    delegate?.inputCapture(self, didUpdateEdgeDragHover: candidateEdge, nearPoint: point, isNearEdge: true)
                    break
                }
            }
        }
    }

    @MainActor
    private func resetDragState(notifyHide: Bool = true) {
        isDraggingLocalFiles = false
        cachedLocalDragURLs = []
        stateLock.withLock {
            _localDragStartPoint = nil
            _hasActiveDropPanel = false
            _isDragInspectScheduled = false
            _didTriggerDragInspect = false
        }
        let hadActiveEdge = activeDropEdge != nil
        activeDropEdge = nil
        if notifyHide && hadActiveEdge {
            delegate?.inputCapture(self, didUpdateEdgeDragHover: nil, nearPoint: .zero, isNearEdge: false)
        }
    }
}
