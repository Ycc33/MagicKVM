import AppKit
import Foundation
import MagicKVMCore

/// 跨屏随手拖拽浮卡控制器（@MainActor）：
/// 1. 收到远端 `dragRelayStart` 后，在光标旁显示轻量化传输进度卡片（鼠标穿透、不抢焦点）；
/// 2. 传输落盘完成后，自动写入剪贴板（可直接 ⌘V）并将浮卡切换为可点击/拖出的原生文件卡片；
/// 3. 用户可直接从浮卡按住拖出（100% 真实硬件 mouseDown 驱动原生 CoreDrag，绝不卡界面），投递成功后自动收起。
@MainActor
public final class DragRelayController {
    public enum Phase: Equatable {
        case idle
        case receiving(
            batchID: String,
            title: String,
            totalBytes: UInt64,
            completedBytes: UInt64,
            isLocalPhysicalHold: Bool
        )
        case ready(
            batchID: String,
            urls: [URL],
            title: String,
            totalBytes: UInt64
        )
    }

    public private(set) var phase: Phase = .idle

    public var isReceivingOrWaiting: Bool {
        if case .receiving = phase { return true }
        return false
    }

    public var isWaitingLocalPhysicalRelease: Bool {
        if case .receiving(_, _, _, _, let isLocal) = phase {
            return isLocal
        }
        return false
    }

    public var activeBatchID: String? {
        switch phase {
        case .idle:
            return nil
        case .receiving(let id, _, _, _, _):
            return id
        case .ready(let id, _, _, _):
            return id
        }
    }

    /// 传输完成且文件已永久保存至接收目录，通知协调器自动写入剪贴板并更新提示
    public var onFilesReady: (([URL]) -> Void)?
    /// 用户从浮卡按住拖起文件时触发，用于同步 `.drag` 剪贴板 changeCount 防止反向回弹
    public var onShelfDragStarted: (() -> Void)?
    /// 浮卡原生拖拽会话结束
    public var onShelfDragEnded: ((_ urls: [URL], _ operation: NSDragOperation) -> Void)?

    private let displayGeometry: DisplayGeometry
    private let shelfPanel = DragRelayShelfPanel()
    private var lastQuartzPoint: CGPoint = .zero

    public init(displayGeometry: DisplayGeometry) {
        self.displayGeometry = displayGeometry
        shelfPanel.onDragStarted = { [weak self] in
            self?.onShelfDragStarted?()
        }
        shelfPanel.onDragEnded = { [weak self] urls, op in
            guard let self else { return }
            if op != [] {
                self.phase = .idle
            }
            self.onShelfDragEnded?(urls, op)
        }
        shelfPanel.onCloseRequested = { [weak self] in
            guard let self else { return }
            self.shelfPanel.orderOut(nil)
            self.phase = .idle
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
            isLocalPhysicalHold: isLocalPhysicalHold
        )
        shelfPanel.showReceiving(
            title: title,
            completedBytes: 0,
            totalBytes: totalBytes,
            nearQuartzPoint: point,
            displayGeometry: displayGeometry
        )
    }

    public func updateCursor(quartzPoint: CGPoint) {
        lastQuartzPoint = quartzPoint
        if case .receiving(_, let title, let totalBytes, let completedBytes, _) = phase {
            shelfPanel.showReceiving(
                title: title,
                completedBytes: completedBytes,
                totalBytes: totalBytes,
                nearQuartzPoint: quartzPoint,
                displayGeometry: displayGeometry
            )
        }
    }

    public func updateProgress(batchID: String, completedBytes: UInt64, totalBytes: UInt64) {
        guard case .receiving(let currentID, let title, let prevTotal, _, let isLocal) = phase,
              currentID == batchID else {
            return
        }
        let effectiveTotal = totalBytes > 0 ? totalBytes : prevTotal
        phase = .receiving(
            batchID: batchID,
            title: title,
            totalBytes: effectiveTotal,
            completedBytes: completedBytes,
            isLocalPhysicalHold: isLocal
        )
        shelfPanel.showReceiving(
            title: title,
            completedBytes: completedBytes,
            totalBytes: effectiveTotal,
            nearQuartzPoint: lastQuartzPoint,
            displayGeometry: displayGeometry
        )
    }

    public func completeTransfer(batchID: String, urls: [URL]) {
        guard case .receiving(let currentID, let title, let prevTotal, _, _) = phase,
              currentID == batchID else {
            return
        }
        guard !urls.isEmpty else {
            shelfPanel.orderOut(nil)
            phase = .idle
            return
        }

        let actualBytes: UInt64 = urls.reduce(0) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + UInt64(max(0, size))
        }
        let displayBytes = actualBytes > 0 ? actualBytes : prevTotal
        let finalTitle = urls.count == 1 ? urls[0].lastPathComponent : title

        phase = .ready(
            batchID: batchID,
            urls: urls,
            title: finalTitle,
            totalBytes: displayBytes
        )
        shelfPanel.showReady(
            urls: urls,
            title: finalTitle,
            totalBytes: displayBytes,
            nearQuartzPoint: lastQuartzPoint,
            displayGeometry: displayGeometry
        )
        onFilesReady?(urls)
    }

    public func failTransfer(batchID: String, reason: String) {
        guard activeBatchID == batchID else { return }
        shelfPanel.orderOut(nil)
        phase = .idle
    }

    public func handleButtonReleased() {
        if case .receiving(let id, let title, let total, let completed, _) = phase {
            phase = .receiving(
                batchID: id,
                title: title,
                totalBytes: total,
                completedBytes: completed,
                isLocalPhysicalHold: false
            )
        }
    }

    public func cancelIfReceiving() {
        if case .receiving = phase {
            shelfPanel.orderOut(nil)
            phase = .idle
        }
    }

    public func cancel(batchID: String?) {
        if let batchID, activeBatchID != batchID {
            return
        }
        shelfPanel.orderOut(nil)
        phase = .idle
    }

    private static func formatTitle(_ names: [String]) -> String {
        guard let first = names.first else { return "接力文件" }
        if names.count == 1 {
            return first
        }
        return "\(first) 等 \(names.count) 项"
    }
}

// MARK: - 随手拖拽浮卡（传输中鼠标穿透，就绪后支持真实硬件左键直接拖出）

@MainActor
private final class DragRelayShelfPanel: NSPanel {
    var onDragStarted: (() -> Void)?
    var onDragEnded: (([URL], NSDragOperation) -> Void)?
    var onCloseRequested: (() -> Void)?

    private let shelfView = DragRelayShelfView(frame: NSRect(x: 0, y: 0, width: 272, height: 68))
    private var lastShownKey: String = ""
    private var lastShownPoint: CGPoint = CGPoint(x: -10000, y: -10000)

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 272, height: 68),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        ignoresMouseEvents = true

        shelfView.onDragStarted = { [weak self] in
            self?.onDragStarted?()
        }
        shelfView.onDragEnded = { [weak self] urls, op in
            if op != [] {
                self?.orderOut(nil)
            }
            self?.onDragEnded?(urls, op)
        }
        shelfView.onCloseRequested = { [weak self] in
            self?.onCloseRequested?()
        }
        contentView = shelfView
    }

    func showReceiving(
        title: String,
        completedBytes: UInt64,
        totalBytes: UInt64,
        nearQuartzPoint point: CGPoint,
        displayGeometry: DisplayGeometry
    ) {
        let fraction = totalBytes > 0 ? min(1.0, Double(completedBytes) / Double(totalBytes)) : 0.0
        let pct = Int((fraction * 100).rounded())
        let subtitle = totalBytes > 0 ? "正在接收 · \(pct)%" : "正在接收文件…"
        let key = "rx:\(title):\(pct)"
        let moved = hypot(point.x - lastShownPoint.x, point.y - lastShownPoint.y)
        if isVisible && key == lastShownKey && moved < 2.0 {
            return
        }
        lastShownKey = key
        lastShownPoint = point

        ignoresMouseEvents = true
        shelfView.configureReceiving(title: title, subtitle: subtitle, fraction: fraction)
        positionPanel(nearQuartzPoint: point, displayGeometry: displayGeometry, offset: 18)
        orderFrontRegardless()
    }

    func showReady(
        urls: [URL],
        title: String,
        totalBytes: UInt64,
        nearQuartzPoint point: CGPoint,
        displayGeometry: DisplayGeometry
    ) {
        lastShownKey = "ready:\(urls.count):\(title)"
        lastShownPoint = point

        ignoresMouseEvents = false
        shelfView.configureReady(urls: urls, title: title, totalBytes: totalBytes)
        positionPanel(nearQuartzPoint: point, displayGeometry: displayGeometry, offset: 14)
        orderFrontRegardless()
    }

    private func positionPanel(
        nearQuartzPoint point: CGPoint,
        displayGeometry: DisplayGeometry,
        offset: CGFloat
    ) {
        let size = NSSize(width: 272, height: 68)
        let rawQuartz = CGRect(x: point.x + offset, y: point.y + offset, width: size.width, height: size.height)
        var appKitRect = displayGeometry.quartzToAppKitRect(rawQuartz)

        let screen = NSScreen.screens.first(where: { $0.frame.contains(appKitRect.origin) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let margin: CGFloat = 16
            let minX = visible.minX + margin
            let maxX = max(minX, visible.maxX - size.width - margin)
            let minY = visible.minY + margin
            let maxY = max(minY, visible.maxY - size.height - margin)
            appKitRect.origin.x = min(max(appKitRect.origin.x, minX), maxX)
            appKitRect.origin.y = min(max(appKitRect.origin.y, minY), maxY)
        }
        setFrame(appKitRect, display: true)
    }
}

@MainActor
private final class DragRelayShelfView: NSView, NSDraggingSource {
    var onDragStarted: (() -> Void)?
    var onDragEnded: (([URL], NSDragOperation) -> Void)?
    var onCloseRequested: (() -> Void)?

    private let effectView = NSVisualEffectView()
    private let iconView = NSImageView()
    private let countBadge = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let progressTrack = NSView()
    private let progressFill = NSView()
    private let revealButton = NSButton()
    private let closeButton = NSButton()

    private var readyURLs: [URL] = []
    private var isReadyMode: Bool = false
    private var pendingMouseDownEvent: NSEvent?
    private var dragStartInWindow: NSPoint = .zero
    private var didBeginDragForCurrentDown: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        countBadge.font = .systemFont(ofSize: 10, weight: .bold)
        countBadge.textColor = .white
        countBadge.alignment = .center
        countBadge.wantsLayer = true
        countBadge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        countBadge.layer?.cornerRadius = 8
        countBadge.layer?.masksToBounds = true
        countBadge.isHidden = true
        countBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(countBadge)

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        subtitleLabel.font = .systemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitleLabel)

        progressTrack.wantsLayer = true
        progressTrack.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        progressTrack.layer?.cornerRadius = 1.5
        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(progressTrack)

        progressFill.wantsLayer = true
        progressFill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        progressFill.layer?.cornerRadius = 1.5
        progressTrack.addSubview(progressFill)

        configureIconButton(revealButton, symbolName: "folder", tooltip: "在访达中显示", action: #selector(handleRevealClicked))
        configureIconButton(closeButton, symbolName: "xmark", tooltip: "关闭浮卡", action: #selector(handleCloseClicked))
        addSubview(revealButton)
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 38),
            iconView.heightAnchor.constraint(equalToConstant: 38),

            countBadge.trailingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            countBadge.topAnchor.constraint(equalTo: iconView.topAnchor, constant: -3),
            countBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 16),
            countBadge.heightAnchor.constraint(equalToConstant: 16),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),

            revealButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            revealButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            revealButton.widthAnchor.constraint(equalToConstant: 22),
            revealButton.heightAnchor.constraint(equalToConstant: 22),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: revealButton.leadingAnchor, constant: -8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 15),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),

            progressTrack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            progressTrack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            progressTrack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            progressTrack.heightAnchor.constraint(equalToConstant: 3),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureIconButton(_ btn: NSButton, symbolName: String, tooltip: String, action: Selector) {
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        btn.imagePosition = .imageOnly
        btn.contentTintColor = .secondaryLabelColor
        btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        btn.toolTip = tooltip
        btn.target = self
        btn.action = action
        btn.translatesAutoresizingMaskIntoConstraints = false
    }

    func configureReceiving(title: String, subtitle: String, fraction: Double) {
        isReadyMode = false
        readyURLs = []
        iconView.image = NSImage(systemSymbolName: "arrow.down.doc.fill", accessibilityDescription: nil)
        iconView.contentTintColor = .controlAccentColor
        countBadge.isHidden = true
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        revealButton.isHidden = true
        closeButton.isHidden = true
        progressTrack.isHidden = false
        let trackWidth = max(0, bounds.width - 24)
        progressFill.frame = NSRect(x: 0, y: 0, width: trackWidth * min(1, max(0, fraction)), height: 3)
    }

    func configureReady(urls: [URL], title: String, totalBytes: UInt64) {
        isReadyMode = true
        readyURLs = urls
        if let first = urls.first {
            let fileIcon = NSWorkspace.shared.icon(forFile: first.path)
            fileIcon.size = NSSize(width: 38, height: 38)
            iconView.image = fileIcon
            iconView.contentTintColor = nil
        }
        if urls.count > 1 {
            countBadge.stringValue = " \(urls.count) "
            countBadge.isHidden = false
        } else {
            countBadge.isHidden = true
        }
        titleLabel.stringValue = title
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
        subtitleLabel.stringValue = "\(sizeText) · 拖走使用 · 已复制 ⌘V"
        revealButton.isHidden = false
        closeButton.isHidden = false
        progressTrack.isHidden = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard isReadyMode, !readyURLs.isEmpty else {
            super.mouseDown(with: event)
            return
        }
        pendingMouseDownEvent = event
        dragStartInWindow = event.locationInWindow
        didBeginDragForCurrentDown = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard isReadyMode, !readyURLs.isEmpty, !didBeginDragForCurrentDown else {
            return
        }
        let dist = hypot(event.locationInWindow.x - dragStartInWindow.x, event.locationInWindow.y - dragStartInWindow.y)
        guard dist >= 3.0 else { return }

        didBeginDragForCurrentDown = true
        let downEvent = pendingMouseDownEvent ?? event
        pendingMouseDownEvent = nil

        let iconCenter = NSPoint(x: iconView.frame.midX, y: iconView.frame.midY)
        var items: [NSDraggingItem] = []
        items.reserveCapacity(readyURLs.count)

        for (index, url) in readyURLs.enumerated() {
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 44, height: 44)
            let offset = CGFloat(min(index, 4)) * 3.0
            let frame = NSRect(
                x: iconCenter.x - 22 + offset,
                y: iconCenter.y - 22 - offset,
                width: 44,
                height: 44
            )
            item.setDraggingFrame(frame, contents: icon)
            items.append(item)
        }

        let session = beginDraggingSession(with: items, event: downEvent, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        onDragStarted?()
        DiagnosticLogger.shared.info("drag.relay", "从随手浮卡启动原生拖拽: count=\(items.count)")
    }

    override func mouseUp(with event: NSEvent) {
        pendingMouseDownEvent = nil
        didBeginDragForCurrentDown = false
    }

    @objc private func handleRevealClicked() {
        guard !readyURLs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(readyURLs)
    }

    @objc private func handleCloseClicked() {
        onCloseRequested?()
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
        DiagnosticLogger.shared.info("drag.relay", "浮卡原生拖拽结束: op=\(operation.rawValue)")
        onDragEnded?(readyURLs, operation)
    }
}
