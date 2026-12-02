import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MagicKVMCore

@MainActor
public protocol InputCaptureDelegate: AnyObject {
    func inputCaptureDidCrossToRemote(normalizedOffset: Double)
    func inputCaptureDidTriggerEmergencyReturn()
    func inputCaptureDidTriggerScreenshot()
    func inputCapture(_ capture: InputCapture, didSendRemoteHID message: WireMessage)
    func inputCapture(_ capture: InputCapture, didUpdateEdgeDragHover isNearEdge: Bool)
    func inputCaptureDidEndFileDrag(_ capture: InputCapture)
}

/// 隐藏停靠光标的 4x4 透明无焦点浮窗
private final class HiddenCursorOverlayView: NSView {
    private static let invisibleCursor: NSCursor = {
        let image = NSImage(size: NSSize(width: 16, height: 16))
        return NSCursor(image: image, hotSpot: NSPoint(x: 8, y: 8))
    }()

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: Self.invisibleCursor)
    }
}

/// 全局 CGEventTap 输入捕获与拖拽边缘热区探测器（纯事件驱动，无定时器/无轮询）
@MainActor
public final class InputCapture {
    public static let edgeShowThreshold: CGFloat = 96.0
    public static let edgeHideThreshold: CGFloat = 160.0

    public weak var delegate: InputCaptureDelegate?

    public var isConnected: Bool = false {
        didSet {
            if !isConnected {
                setControllingRemote(false)
                resetDragState()
            }
        }
    }
    public var edgeTowardsPeer: ScreenEdge = .right
    public var isEdgeDropEnabled: Bool = true
    public var isF1ScreenshotEnabled: Bool = false

    public private(set) var isControllingRemote: Bool = false
    public private(set) var isTapRunning: Bool = false

    private let displayGeometry: DisplayGeometry
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var selfReference: Unmanaged<InputCapture>?
    private var terminateObserver: NSObjectProtocol?

    // 停靠透明光标的小浮窗
    private var cursorParkPanel: NSPanel?

    // 拖拽监测状态
    private var lastDragChangeCount: Int = -1
    private var isDraggingLocalFiles: Bool = false
    private var isDropPanelShowing: Bool = false

    // 当前远端按下按键掩码（Bit0=左键, Bit1=右键, Bit2=中键）
    private var remoteButtonMask: UInt8 = 0

    public init(displayGeometry: DisplayGeometry) {
        self.displayGeometry = displayGeometry
        self.lastDragChangeCount = NSPasteboard(name: .drag).changeCount
        self.terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.emergencyRestoreCursorAssociation()
            }
        }
    }

    deinit {
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        if let observer = terminateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        selfReference?.release()
    }

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    public static func requestAccessibilityPermission() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @discardableResult
    public func startIfPermitted() -> Bool {
        guard Self.hasAccessibilityPermission() else {
            stop()
            return false
        }
        if eventTap != nil {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
                isTapRunning = true
            }
            return true
        }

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
                return MainActor.assumeIsolated {
                    capture.handleTapEvent(proxy: proxy, type: type, event: event)
                }
            },
            userInfo: retainedSelf.toOpaque()
        ) else {
            retainedSelf.release()
            isTapRunning = false
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.selfReference = retainedSelf
        self.eventTap = tap
        self.runLoopSource = source
        self.isTapRunning = true
        return true
    }

    public func stop() {
        setControllingRemote(false)
        resetDragState()
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let ref = selfReference {
            selfReference = nil
            ref.release()
        }
        isTapRunning = false
    }

    public func setControllingRemote(_ active: Bool, returnPoint: CGPoint? = nil) {
        if active == isControllingRemote {
            if !active, let point = returnPoint {
                CGWarpMouseCursorPosition(point)
            }
            return
        }

        isControllingRemote = active
        remoteButtonMask = 0

        if active {
            resetDragState()
            let mainBounds = displayGeometry.mainDisplayBounds
            let parkPoint = CGPoint(x: mainBounds.midX, y: mainBounds.midY)
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            CGWarpMouseCursorPosition(parkPoint)
            showCursorParkPanel(atQuartzPoint: parkPoint)
        } else {
            hideCursorParkPanel()
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            if let point = returnPoint {
                CGWarpMouseCursorPosition(point)
            }
        }
    }

    public func emergencyRestoreCursorAssociation() {
        hideCursorParkPanel()
        isControllingRemote = false
        remoteButtonMask = 0
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
    }

    // MARK: - CGEventTap 主回调

    private func handleTapEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // 放行由 InputInjector 自身注入的事件，防止循环拦截
        if event.getIntegerValueField(.eventSourceUserData) == InputInjector.injectedEventMagic {
            return Unmanaged.passUnretained(event)
        }

        if isControllingRemote {
            return handleRemoteControlEvent(type: type, event: event)
        } else {
            return handleLocalModeEvent(type: type, event: event)
        }
    }

    private func handleLocalModeEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .keyDown {
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let isCtrlOptA = keyCode == 0
                && flags.contains(.maskControl)
                && flags.contains(.maskAlternate)
                && !flags.contains(.maskCommand)
            let isPlainF1 = isF1ScreenshotEnabled
                && keyCode == 122
                && !flags.contains(.maskControl)
                && !flags.contains(.maskAlternate)
                && !flags.contains(.maskCommand)
            if isCtrlOptA || isPlainF1 {
                delegate?.inputCaptureDidTriggerScreenshot()
                return nil
            }
        }

        guard isConnected else { return Unmanaged.passUnretained(event) }

        switch type {
        case .leftMouseDragged:
            if isEdgeDropEnabled {
                inspectFileDragAtCurrentPoint(event.location)
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseUp:
            if isDraggingLocalFiles || isDropPanelShowing {
                resetDragState()
                delegate?.inputCaptureDidEndFileDrag(self)
            }
            return Unmanaged.passUnretained(event)

        case .mouseMoved:
            if isDraggingLocalFiles {
                return Unmanaged.passUnretained(event)
            }
            let loc = event.location
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            let bounds = displayGeometry.unionDisplayBounds
            if let normalized = ScreenGeometry.checkEdgeCrossing(
                point: loc,
                delta: CGVector(dx: dx, dy: dy),
                bounds: bounds,
                activeEdge: edgeTowardsPeer,
                tolerance: 1.5
            ) {
                delegate?.inputCaptureDidCrossToRemote(normalizedOffset: normalized)
                return nil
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
                delegate?.inputCaptureDidTriggerEmergencyReturn()
                return nil
            }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            delegate?.inputCapture(
                self,
                didSendRemoteHID: .hidKey(
                    keyCode: keyCode,
                    isDown: true,
                    isRepeat: isRepeat,
                    flags: flags.rawValue
                )
            )
            return nil

        case .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            delegate?.inputCapture(
                self,
                didSendRemoteHID: .hidKey(
                    keyCode: keyCode,
                    isDown: false,
                    isRepeat: false,
                    flags: flags.rawValue
                )
            )
            return nil

        case .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            delegate?.inputCapture(
                self,
                didSendRemoteHID: .hidFlagsChanged(keyCode: keyCode, flags: flags.rawValue)
            )
            return nil

        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            let dy = event.getDoubleValueField(.mouseEventDeltaY)
            if dx != 0 || dy != 0 {
                delegate?.inputCapture(
                    self,
                    didSendRemoteHID: .hidMouseMove(dx: dx, dy: dy, buttonMask: remoteButtonMask)
                )
            }
            return nil

        case .leftMouseDown:
            remoteButtonMask |= 0x01
            sendMouseButton(button: 0, isDown: true, event: event)
            return nil

        case .leftMouseUp:
            remoteButtonMask &= ~0x01
            sendMouseButton(button: 0, isDown: false, event: event)
            return nil

        case .rightMouseDown:
            remoteButtonMask |= 0x02
            sendMouseButton(button: 1, isDown: true, event: event)
            return nil

        case .rightMouseUp:
            remoteButtonMask &= ~0x02
            sendMouseButton(button: 1, isDown: false, event: event)
            return nil

        case .otherMouseDown:
            let btn = UInt8(clamping: event.getIntegerValueField(.mouseEventButtonNumber))
            remoteButtonMask |= 0x04
            sendMouseButton(button: btn, isDown: true, event: event)
            return nil

        case .otherMouseUp:
            let btn = UInt8(clamping: event.getIntegerValueField(.mouseEventButtonNumber))
            remoteButtonMask &= ~0x04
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
                delegate?.inputCapture(
                    self,
                    didSendRemoteHID: .hidScroll(
                        dx: dx,
                        dy: dy,
                        isContinuous: isContinuous,
                        flags: event.flags.rawValue
                    )
                )
            }
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func sendMouseButton(button: UInt8, isDown: Bool, event: CGEvent) {
        let clickCount = event.getIntegerValueField(.mouseEventClickState)
        delegate?.inputCapture(
            self,
            didSendRemoteHID: .hidMouseButton(
                button: button,
                isDown: isDown,
                clickCount: clickCount,
                flags: event.flags.rawValue
            )
        )
    }

    // MARK: - 拖拽文件检测与边缘热区触发

    private func inspectFileDragAtCurrentPoint(_ point: CGPoint) {
        let dragPasteboard = NSPasteboard(name: .drag)
        let currentCount = dragPasteboard.changeCount
        if currentCount != lastDragChangeCount {
            lastDragChangeCount = currentCount
            let urls = dragPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
            isDraggingLocalFiles = !(urls?.isEmpty ?? true)
        }

        guard isDraggingLocalFiles else { return }

        let bounds = displayGeometry.unionDisplayBounds
        if !isDropPanelShowing {
            if ScreenGeometry.isNearEdge(
                point: point,
                bounds: bounds,
                edge: edgeTowardsPeer,
                threshold: Self.edgeShowThreshold
            ) {
                isDropPanelShowing = true
                delegate?.inputCapture(self, didUpdateEdgeDragHover: true)
            }
        } else {
            if !ScreenGeometry.isNearEdge(
                point: point,
                bounds: bounds,
                edge: edgeTowardsPeer,
                threshold: Self.edgeHideThreshold
            ) {
                isDropPanelShowing = false
                delegate?.inputCapture(self, didUpdateEdgeDragHover: false)
            }
        }
    }

    private func resetDragState() {
        isDraggingLocalFiles = false
        if isDropPanelShowing {
            isDropPanelShowing = false
            delegate?.inputCapture(self, didUpdateEdgeDragHover: false)
        }
    }

    // MARK: - 透明光标停靠面板

    private func showCursorParkPanel(atQuartzPoint point: CGPoint) {
        let quartzRect = CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)
        let appKitRect = displayGeometry.quartzToAppKitRect(quartzRect)

        let panel: NSPanel
        if let existing = cursorParkPanel {
            panel = existing
            panel.setFrame(appKitRect, display: true)
        } else {
            let created = NSPanel(
                contentRect: appKitRect,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.level = .screenSaver
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            created.ignoresMouseEvents = false
            let view = HiddenCursorOverlayView(frame: NSRect(origin: .zero, size: appKitRect.size))
            created.contentView = view
            self.cursorParkPanel = created
            panel = created
        }

        panel.orderFrontRegardless()
        panel.invalidateCursorRects(for: panel.contentView ?? NSView())
    }

    private func hideCursorParkPanel() {
        cursorParkPanel?.orderOut(nil)
    }
}
