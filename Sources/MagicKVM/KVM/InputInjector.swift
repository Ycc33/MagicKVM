import CoreGraphics
import Foundation
import MagicKVMCore

@MainActor
public protocol InputInjectorDelegate: AnyObject {
    func inputInjector(_ injector: InputInjector, didCrossReturnEdge normalizedOffset: Double)
}

/// 在被控端通过 CGEvent 还原远端传来的鼠标移动、双击拖拽、平滑滚轮与键盘组合键
@MainActor
public final class InputInjector {
    /// 写入所有注入事件的 userData 魔数，避免与 InputCapture 自身冲突
    public static let injectedEventMagic: Int64 = 0x4D4B564D // 'MKVM'

    public weak var delegate: InputInjectorDelegate?

    public var remotePlatform: PeerPlatform = .macos
    public var isSmartModifierMappingEnabled: Bool = true
    public private(set) var isReceivingRemoteControl: Bool = false
    private var returnEdge: ScreenEdge = .left
    private var cursorPoint: CGPoint = .zero
    private var pressedButtons: Set<UInt8> = []
    private var pressedKeys: Set<UInt16> = []

    private let displayGeometry: DisplayGeometry
    private let eventSource: CGEventSource?

    public init(displayGeometry: DisplayGeometry) {
        self.displayGeometry = displayGeometry
        self.eventSource = CGEventSource(stateID: .privateState)
    }

    public func beginRemoteSession(returnEdge: ScreenEdge, normalizedOffset: Double) {
        self.returnEdge = returnEdge
        let bounds = displayGeometry.unionDisplayBounds
        let startPoint = ScreenGeometry.entryPoint(
            on: returnEdge,
            normalizedOffset: normalizedOffset,
            bounds: bounds,
            inset: 4.0
        )
        self.cursorPoint = displayGeometry.clampToActiveDisplays(startPoint)
        self.isReceivingRemoteControl = true

        CGWarpMouseCursorPosition(self.cursorPoint)
        if let moveEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .mouseMoved,
            mouseCursorPosition: self.cursorPoint,
            mouseButton: .left
        ) {
            post(moveEvent)
        }
    }

    public func endRemoteSession() {
        isReceivingRemoteControl = false
        releaseAllHeldInputs()
    }

    public func handle(_ message: WireMessage) {
        guard isReceivingRemoteControl else { return }

        switch message {
        case .hidMouseMove(let dx, let dy, _):
            handleMouseMove(dx: dx, dy: dy)
        case .hidMouseButton(let button, let isDown, let clickCount, let flags):
            handleMouseButton(button: button, isDown: isDown, clickCount: clickCount, flags: flags)
        case .hidScroll(let dx, let dy, let isContinuous, let flags):
            handleScroll(dx: dx, dy: dy, isContinuous: isContinuous, flags: flags)
        case .hidKey(let keyCode, let isDown, let isRepeat, let flags):
            handleKey(keyCode: keyCode, isDown: isDown, isRepeat: isRepeat, flags: flags)
        case .hidFlagsChanged(let keyCode, let flags):
            handleFlagsChanged(keyCode: keyCode, flags: flags)
        default:
            break
        }
    }

    /// 退出控制或断连时自动释放所有未抬起的按键、鼠标键与修饰键
    public func releaseAllHeldInputs() {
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

        if let resetFlags = CGEvent(source: eventSource) {
            resetFlags.type = .flagsChanged
            resetFlags.flags = []
            post(resetFlags)
        }
    }

    private func handleMouseMove(dx: Double, dy: Double) {
        let candidate = CGPoint(x: cursorPoint.x + dx, y: cursorPoint.y + dy)
        let unionBounds = displayGeometry.unionDisplayBounds

        // 仅当未按住鼠标拖拽时才允许穿越返回边缘切回控制端
        if pressedButtons.isEmpty,
           let normalized = ScreenGeometry.checkEdgeCrossing(
               point: candidate,
               delta: CGVector(dx: dx, dy: dy),
               bounds: unionBounds,
               activeEdge: returnEdge,
               tolerance: 1.0
           ) {
            endRemoteSession()
            delegate?.inputInjector(self, didCrossReturnEdge: normalized)
            return
        }

        cursorPoint = displayGeometry.clampToActiveDisplays(candidate)

        let eventType: CGEventType
        let cgButton: CGMouseButton
        if pressedButtons.contains(0) {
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
            post(ev)
        }
    }

    private func handleMouseButton(button: UInt8, isDown: Bool, clickCount: Int64, flags: UInt64) {
        if isDown {
            pressedButtons.insert(button)
        } else {
            pressedButtons.remove(button)
        }

        let (mouseType, cgButton): (CGEventType, CGMouseButton) = isDown
            ? mouseDownEventInfo(for: button)
            : mouseUpEventInfo(for: button)

        let mappedFlags = CrossPlatformKeyMap.remapFlagsForLocalMac(
            flags,
            remotePlatform: remotePlatform,
            smartMapping: isSmartModifierMappingEnabled
        )
        if let ev = CGEvent(
            mouseEventSource: eventSource,
            mouseType: mouseType,
            mouseCursorPosition: cursorPoint,
            mouseButton: cgButton
        ) {
            ev.setIntegerValueField(.mouseEventClickState, value: max(1, clickCount))
            ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
            ev.flags = CGEventFlags(rawValue: mappedFlags)
            post(ev)
        }
    }

    private func handleScroll(dx: Double, dy: Double, isContinuous: Bool, flags: UInt64) {
        let mappedFlags = CrossPlatformKeyMap.remapFlagsForLocalMac(
            flags,
            remotePlatform: remotePlatform,
            smartMapping: isSmartModifierMappingEnabled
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
        }
    }

    private func handleKey(keyCode: UInt16, isDown: Bool, isRepeat: Bool, flags: UInt64) {
        let mapped = CrossPlatformKeyMap.remapForLocalMac(
            keyCode: keyCode,
            flags: flags,
            remotePlatform: remotePlatform,
            smartMapping: isSmartModifierMappingEnabled
        )
        if isDown {
            pressedKeys.insert(mapped.keyCode)
        } else {
            pressedKeys.remove(mapped.keyCode)
        }

        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: mapped.keyCode, keyDown: isDown) {
            ev.flags = CGEventFlags(rawValue: mapped.flags)
            ev.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0)
            post(ev)
        }
    }

    private func handleFlagsChanged(keyCode: UInt16, flags: UInt64) {
        let mapped = CrossPlatformKeyMap.remapForLocalMac(
            keyCode: keyCode,
            flags: flags,
            remotePlatform: remotePlatform,
            smartMapping: isSmartModifierMappingEnabled
        )
        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: mapped.keyCode, keyDown: true) {
            ev.type = .flagsChanged
            ev.flags = CGEventFlags(rawValue: mapped.flags)
            post(ev)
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
