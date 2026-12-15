import AppKit
import CoreGraphics
import Foundation
import MagicKVMCore

/// 跨屏无缝接力拖拽接收侧控制器（@MainActor）：
/// 1. 收到远端 `dragRelayStart` 后，若文件尚未传输完成则在光标旁显示轻量进度浮标（不抢焦点、鼠标穿透）；
/// 2. 传输完成后若鼠标左键仍处于按住状态，立即通过隐形原生拖拽源面板接管并唤起 `NSDraggingSession`；
/// 3. 若未传完即提前松手，平滑转为后台保存至接收目录并写入剪贴板。
@MainActor
public final class DragRelayController {
    public enum Phase: Equatable {
        case idle
        case receiving(
            batchID: String,
            title: String,
            totalBytes: UInt64,
            completedBytes: UInt64,
            isLocalPhysicalHold: Bool,
            releasedEarly: Bool
        )
        case draggingNative(
            batchID: String,
            urls: [URL]
        )
    }

    public private(set) var phase: Phase = .idle

    public var isReceivingOrWaiting: Bool {
        switch phase {
        case .idle:
            return false
        case .receiving(_, _, _, _, _, let releasedEarly):
            return !releasedEarly
        case .draggingNative:
            return true
        }
    }

    public var isWaitingLocalPhysicalRelease: Bool {
        switch phase {
        case .receiving(_, _, _, _, let isLocal, let releasedEarly):
            return isLocal && !releasedEarly
        default:
            return false
        }
    }

    public var activeBatchID: String? {
        switch phase {
        case .idle:
            return nil
        case .receiving(let id, _, _, _, _, _):
            return id
        case .draggingNative(let id, _):
            return id
        }
    }

    /// 传输完成且用户仍在按住左键时，向协调器请求当前鼠标 AppKit 坐标与事件序号；若此时已非拖拽按住态则返回 nil 回退剪贴板
    public var onPrepareNativeDrag: ((_ isLocalPhysicalHold: Bool) -> (appKitPoint: NSPoint, eventNumber: Int)?)?
    /// 原生拖拽会话已直接启动（用于通知协调器同步剪贴板 changeCount 并补发原地拖拽帧）
    public var onNativeDragStarted: ((_ isLocalPhysicalHold: Bool, _ urls: [URL]) -> Void)?
    /// 未传完提前松手或接力完成后需要回退/提示剪贴板时触发
    public var onFallbackToClipboard: (([URL]) -> Void)?
    /// 原生拖拽会话结束
    public var onNativeDragEnded: ((_ urls: [URL], _ operation: NSDragOperation) -> Void)?

    private let displayGeometry: DisplayGeometry
    private let hudPanel = DragRelayHUDPanel()
    private let sourcePanel = DragRelaySourcePanel()
    private var lastQuartzPoint: CGPoint = .zero

    public init(displayGeometry: DisplayGeometry) {
        self.displayGeometry = displayGeometry
        sourcePanel.onNativeSessionEnded = { [weak self] operation in
            guard let self else { return }
            let finishedURLs: [URL]
            switch self.phase {
            case .draggingNative(_, let urls):
                finishedURLs = urls
            default:
                finishedURLs = []
            }
            self.phase = .idle
            if !finishedURLs.isEmpty {
                self.onNativeDragEnded?(finishedURLs, operation)
            }
        }
    }

    public func beginReceiving(
        batchID: String,
        topLevelNames: [String],
        totalBytes: UInt64,
        atQuartzPoint point: CGPoint,
        isLocalPhysicalHold: Bool
    ) {
        cancel(batchID: nil)
        lastQuartzPoint = point
        let title = Self.formatTitle(topLevelNames)
        phase = .receiving(
            batchID: batchID,
            title: title,
            totalBytes: totalBytes,
            completedBytes: 0,
            isLocalPhysicalHold: isLocalPhysicalHold,
            releasedEarly: false
        )
        updateHUD(title: title, completed: 0, total: totalBytes, quartzPoint: point)
    }

    public func updateCursor(quartzPoint: CGPoint) {
        lastQuartzPoint = quartzPoint
        switch phase {
        case .receiving(_, let title, let totalBytes, let completedBytes, _, let releasedEarly):
            if !releasedEarly {
                updateHUD(title: title, completed: completedBytes, total: totalBytes, quartzPoint: quartzPoint)
            }
        default:
            break
        }
    }

    public func updateProgress(batchID: String, completedBytes: UInt64, totalBytes: UInt64) {
        guard case .receiving(let currentID, let title, let prevTotal, _, let isLocal, let releasedEarly) = phase,
              currentID == batchID else {
            return
        }
        let effectiveTotal = totalBytes > 0 ? totalBytes : prevTotal
        phase = .receiving(
            batchID: batchID,
            title: title,
            totalBytes: effectiveTotal,
            completedBytes: completedBytes,
            isLocalPhysicalHold: isLocal,
            releasedEarly: releasedEarly
        )
        if !releasedEarly {
            updateHUD(title: title, completed: completedBytes, total: effectiveTotal, quartzPoint: lastQuartzPoint)
        }
    }

    public func completeTransfer(batchID: String, urls: [URL]) {
        guard case .receiving(let currentID, _, _, _, let isLocal, let releasedEarly) = phase,
              currentID == batchID else {
            return
        }
        hudPanel.orderOut(nil)

        guard !urls.isEmpty else {
            phase = .idle
            return
        }

        let hidLeftDown = CGEventSource.buttonState(.hidSystemState, button: .left)
        let stillPhysicallyHeld = !isLocal || hidLeftDown
        if releasedEarly || !stillPhysicallyHeld {
            DiagnosticLogger.shared.info(
                "drag.relay",
                "接力转剪贴板回退: id=\(batchID.prefix(8)) localHold=\(isLocal) releasedEarly=\(releasedEarly) hidLeft=\(hidLeftDown)"
            )
            phase = .idle
            onFallbackToClipboard?(urls)
            return
        }

        guard let prep = onPrepareNativeDrag?(isLocal) else {
            phase = .idle
            onFallbackToClipboard?(urls)
            return
        }

        phase = .draggingNative(batchID: batchID, urls: urls)
        let started = sourcePanel.startNativeDragDirectly(
            urls: urls,
            centeredAtAppKitPoint: prep.appKitPoint,
            eventNumber: prep.eventNumber
        )
        if started {
            onNativeDragStarted?(isLocal, urls)
        } else {
            phase = .idle
            onFallbackToClipboard?(urls)
        }
    }

    public func failTransfer(batchID: String, reason: String) {
        guard activeBatchID == batchID else { return }
        hudPanel.orderOut(nil)
        sourcePanel.cancelPreparedDrag()
        phase = .idle
    }

    public func handleButtonReleased() {
        switch phase {
        case .receiving(let id, let title, let total, let completed, let isLocal, false):
            hudPanel.orderOut(nil)
            phase = .receiving(
                batchID: id,
                title: title,
                totalBytes: total,
                completedBytes: completed,
                isLocalPhysicalHold: isLocal,
                releasedEarly: true
            )
        default:
            break
        }
    }

    public func cancel(batchID: String?) {
        if let batchID, activeBatchID != batchID {
            return
        }
        hudPanel.orderOut(nil)
        sourcePanel.cancelPreparedDrag()
        phase = .idle
    }

    private func updateHUD(title: String, completed: UInt64, total: UInt64, quartzPoint: CGPoint) {
        let fraction: Double
        if total > 0 {
            fraction = min(1.0, Double(completed) / Double(total))
        } else {
            fraction = 0
        }
        hudPanel.showProgress(
            title: title,
            fraction: fraction,
            totalBytes: total,
            nearQuartzPoint: quartzPoint,
            displayGeometry: displayGeometry
        )
    }

    private static func formatTitle(_ names: [String]) -> String {
        guard let first = names.first else { return "接力文件" }
        if names.count == 1 {
            return first
        }
        return "\(first) 等 \(names.count) 项"
    }
}

// MARK: - 光标跟随进度胶囊

@MainActor
private final class DragRelayHUDPanel: NSPanel {
    private let effectView = NSVisualEffectView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var lastShownText: String = ""
    private var lastShownPoint: CGPoint = CGPoint(x: -10000, y: -10000)

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 34),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        ignoresMouseEvents = true

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 34))
        container.wantsLayer = true
        container.layer?.cornerRadius = 12
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 0.75
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(effectView)

        iconView.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)
        iconView.contentTintColor = .controlAccentColor
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(iconView)
        container.addSubview(label)

        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            effectView.topAnchor.constraint(equalTo: container.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            iconView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        contentView = container
    }

    func showProgress(
        title: String,
        fraction: Double,
        totalBytes: UInt64,
        nearQuartzPoint point: CGPoint,
        displayGeometry: DisplayGeometry
    ) {
        let pct = Int((fraction * 100).rounded())
        let nextText = totalBytes > 0 ? "\(title) · \(pct)%" : "正在接收 \(title)…"
        let moved = hypot(point.x - lastShownPoint.x, point.y - lastShownPoint.y)
        if isVisible && nextText == lastShownText && moved < 2.0 {
            return
        }
        lastShownText = nextText
        lastShownPoint = point
        label.stringValue = nextText

        let fittingWidth = min(280, max(150, label.intrinsicContentSize.width + 44))
        let quartzRect = CGRect(x: point.x + 18, y: point.y + 18, width: fittingWidth, height: 32)
        let appKitRect = displayGeometry.quartzToAppKitRect(quartzRect)
        setFrame(appKitRect, display: true)
        orderFrontRegardless()
    }
}

// MARK: - 隐形原生拖拽源面板（永久鼠标穿透，直接通过 beginDraggingSession 启动系统原生 CoreDrag）

@MainActor
private final class DragRelaySourcePanel: NSPanel {
    var onNativeSessionEnded: ((NSDragOperation) -> Void)?

    private let sourceView = DragRelaySourceView(frame: NSRect(x: 0, y: 0, width: 96, height: 96))

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 96, height: 96),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        ignoresMouseEvents = true

        sourceView.onSessionEnded = { [weak self] op in
            self?.orderOut(nil)
            self?.onNativeSessionEnded?(op)
        }
        contentView = sourceView
    }

    @discardableResult
    func startNativeDragDirectly(
        urls: [URL],
        centeredAtAppKitPoint appKitPoint: NSPoint,
        eventNumber: Int
    ) -> Bool {
        guard !urls.isEmpty else { return false }
        let size: CGFloat = 96
        let appKitRect = NSRect(
            x: appKitPoint.x - size * 0.5,
            y: appKitPoint.y - size * 0.5,
            width: size,
            height: size
        )
        alphaValue = 1.0
        ignoresMouseEvents = true
        setFrame(appKitRect, display: true)
        orderFrontRegardless()

        guard let syntheticDown = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: size * 0.5, y: size * 0.5),
            modifierFlags: NSEvent.modifierFlags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: 1,
            pressure: 1.0
        ) else {
            orderOut(nil)
            return false
        }

        return sourceView.startNativeDrag(urls: urls, with: syntheticDown)
    }

    func cancelPreparedDrag() {
        orderOut(nil)
    }
}

@MainActor
private final class DragRelaySourceView: NSView, NSDraggingSource {
    var onSessionEnded: ((NSDragOperation) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func startNativeDrag(urls: [URL], with event: NSEvent) -> Bool {
        guard !urls.isEmpty else { return false }

        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        var items: [NSDraggingItem] = []
        items.reserveCapacity(urls.count)

        for (index, url) in urls.enumerated() {
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 48, height: 48)
            let offset = CGFloat(min(index, 4)) * 3.0
            let frame = NSRect(
                x: center.x - 24 + offset,
                y: center.y - 24 - offset,
                width: 48,
                height: 48
            )
            item.setDraggingFrame(frame, contents: icon)
            items.append(item)
        }

        let session = beginDraggingSession(with: items, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        DiagnosticLogger.shared.info("drag.relay", "已直接调用 beginDraggingSession: count=\(items.count) win=\(window?.windowNumber ?? 0) evNum=\(event.eventNumber)")
        return true
    }

    func draggingSession(
        _ session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint
    ) {
        DiagnosticLogger.shared.info("drag.relay", "CoreDrag 原生拖拽已启动: point=(\(Int(screenPoint.x)),\(Int(screenPoint.y)))")
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        DiagnosticLogger.shared.info("drag.relay", "CoreDrag 原生拖拽结束: point=(\(Int(screenPoint.x)),\(Int(screenPoint.y))) op=\(operation.rawValue)")
        onSessionEnded?(operation)
    }
}
