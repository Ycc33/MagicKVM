import AppKit
import Foundation
import MagicKVMCore

/// 跨屏随手拖拽浮卡控制器（@MainActor）：
/// 1. 收到远端 `dragRelayStart` 后，在光标旁显示轻量化传输进度卡片（鼠标穿透、不抢焦点）；
/// 2. 传输落盘完成后，自动写入剪贴板（可直接 ⌘V）：
///    - 单文件：展示紧凑原生文件卡片，按住即可拖走；
///    - 多文件（≥2）：自动展开为独立列表货架，既可按住顶栏一次全拖，也可按住任意单行单独拖出或移除；
/// 3. 100% 真实硬件 mouseDown 驱动原生 CoreDrag，绝不卡界面；投递成功后自动逐项移除或收起。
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
        shelfPanel.onDragEnded = { [weak self] draggedURLs, op in
            guard let self else { return }
            if op != [] {
                self.removeURLsFromReadyPhase(draggedURLs, hideIfEmpty: true)
            }
            self.onShelfDragEnded?(draggedURLs, op)
        }
        shelfPanel.onRemoveItemRequested = { [weak self] url in
            self?.removeURLsFromReadyPhase([url], hideIfEmpty: true)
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
        let title = DragRelayShelfLayout.formatTitle(for: topLevelNames)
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
        guard case .receiving(let currentID, _, let prevTotal, _, _) = phase,
              currentID == batchID else {
            return
        }
        guard !urls.isEmpty else {
            shelfPanel.orderOut(nil)
            phase = .idle
            return
        }

        let displayBytes = Self.computeTotalBytes(for: urls, fallback: prevTotal)
        let finalTitle = DragRelayShelfLayout.formatTitle(for: urls.map(\.lastPathComponent))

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

    private func removeURLsFromReadyPhase(_ urlsToRemove: [URL], hideIfEmpty: Bool) {
        guard case .ready(let batchID, let currentURLs, _, _) = phase else { return }
        let remaining = DragRelayShelfLayout.removing(urlsToRemove, from: currentURLs)
        if remaining.isEmpty {
            if hideIfEmpty {
                shelfPanel.orderOut(nil)
                phase = .idle
            }
            return
        }
        let nextBytes = Self.computeTotalBytes(for: remaining, fallback: 0)
        let nextTitle = DragRelayShelfLayout.formatTitle(for: remaining.map(\.lastPathComponent))
        phase = .ready(
            batchID: batchID,
            urls: remaining,
            title: nextTitle,
            totalBytes: nextBytes
        )
        shelfPanel.updateReadyKeepingTopLeft(urls: remaining, title: nextTitle, totalBytes: nextBytes)
    }

    private static func computeTotalBytes(for urls: [URL], fallback: UInt64) -> UInt64 {
        let actual: UInt64 = urls.reduce(0) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + UInt64(max(0, size))
        }
        return actual > 0 ? actual : fallback
    }
}

// MARK: - 随手拖拽浮卡（传输中鼠标穿透；单文件紧凑卡片，多文件自动展开为可单拖/全拖列表货架）

@MainActor
private final class DragRelayShelfPanel: NSPanel {
    var onDragStarted: (() -> Void)?
    var onDragEnded: (([URL], NSDragOperation) -> Void)?
    var onRemoveItemRequested: ((URL) -> Void)?
    var onCloseRequested: (() -> Void)?

    private let shelfView = DragRelayShelfView(
        frame: NSRect(
            x: 0,
            y: 0,
            width: DragRelayShelfLayout.compactWidth,
            height: DragRelayShelfLayout.compactHeight
        )
    )
    private var lastShownKey: String = ""
    private var lastShownPoint: CGPoint = CGPoint(x: -10000, y: -10000)

    init() {
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: DragRelayShelfLayout.compactWidth,
                height: DragRelayShelfLayout.compactHeight
            ),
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
            self?.onDragEnded?(urls, op)
        }
        shelfView.onRemoveItemRequested = { [weak self] url in
            self?.onRemoveItemRequested?(url)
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
        let size = DragRelayShelfLayout.panelSize(isReady: false, itemCount: 1)
        shelfView.configureReceiving(title: title, subtitle: subtitle, fraction: fraction, size: size)
        positionPanel(size: size, nearQuartzPoint: point, displayGeometry: displayGeometry, offset: 18)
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
        let size = DragRelayShelfLayout.panelSize(isReady: true, itemCount: urls.count)
        shelfView.configureReady(urls: urls, title: title, totalBytes: totalBytes, size: size)
        positionPanel(size: size, nearQuartzPoint: point, displayGeometry: displayGeometry, offset: 14)
        orderFrontRegardless()
    }

    func updateReadyKeepingTopLeft(urls: [URL], title: String, totalBytes: UInt64) {
        lastShownKey = "ready:\(urls.count):\(title)"
        ignoresMouseEvents = false
        let newSize = DragRelayShelfLayout.panelSize(isReady: true, itemCount: urls.count)
        let currentFrame = frame
        let topLeftY = currentFrame.maxY
        var nextFrame = NSRect(
            x: currentFrame.minX,
            y: topLeftY - newSize.height,
            width: newSize.width,
            height: newSize.height
        )
        nextFrame = clampToScreenVisibleFrame(nextFrame)
        shelfView.configureReady(urls: urls, title: title, totalBytes: totalBytes, size: newSize)
        setFrame(nextFrame, display: true)
        orderFrontRegardless()
    }

    private func positionPanel(
        size: NSSize,
        nearQuartzPoint point: CGPoint,
        displayGeometry: DisplayGeometry,
        offset: CGFloat
    ) {
        let rawQuartz = CGRect(x: point.x + offset, y: point.y + offset, width: size.width, height: size.height)
        let appKitRect = clampToScreenVisibleFrame(displayGeometry.quartzToAppKitRect(rawQuartz))
        setFrame(appKitRect, display: true)
    }

    private func clampToScreenVisibleFrame(_ rect: NSRect) -> NSRect {
        var clamped = rect
        let screen = NSScreen.screens.first(where: { $0.frame.contains(clamped.origin) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let margin: CGFloat = 16
            let minX = visible.minX + margin
            let maxX = max(minX, visible.maxX - clamped.width - margin)
            let minY = visible.minY + margin
            let maxY = max(minY, visible.maxY - clamped.height - margin)
            clamped.origin.x = min(max(clamped.origin.x, minX), maxX)
            clamped.origin.y = min(max(clamped.origin.y, minY), maxY)
        }
        return clamped
    }
}

// MARK: - 主视图容器（在紧凑单卡与多文件滚动列表之间切换）

@MainActor
private final class DragRelayShelfView: NSView {
    var onDragStarted: (() -> Void)?
    var onDragEnded: (([URL], NSDragOperation) -> Void)?
    var onRemoveItemRequested: ((URL) -> Void)?
    var onCloseRequested: (() -> Void)?

    private let effectView = NSVisualEffectView()
    private let compactCardView = DragRelayCompactCardView()
    private let listContainerView = NSView()
    private let listHeaderView = DragRelayListHeaderView()
    private let listDivider = NSView()
    private let scrollView = NSScrollView()
    private let documentView = FlippedStackDocumentView()
    private var rowViews: [DragRelayFileRowView] = []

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

        compactCardView.translatesAutoresizingMaskIntoConstraints = false
        compactCardView.onDragStarted = { [weak self] in self?.onDragStarted?() }
        compactCardView.onDragEnded = { [weak self] urls, op in self?.onDragEnded?(urls, op) }
        compactCardView.onCloseRequested = { [weak self] in self?.onCloseRequested?() }
        addSubview(compactCardView)

        listContainerView.translatesAutoresizingMaskIntoConstraints = false
        listContainerView.isHidden = true
        addSubview(listContainerView)

        listHeaderView.translatesAutoresizingMaskIntoConstraints = false
        listHeaderView.onDragStarted = { [weak self] in self?.onDragStarted?() }
        listHeaderView.onDragEnded = { [weak self] urls, op in self?.onDragEnded?(urls, op) }
        listHeaderView.onCloseRequested = { [weak self] in self?.onCloseRequested?() }
        listContainerView.addSubview(listHeaderView)

        listDivider.wantsLayer = true
        listDivider.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        listDivider.translatesAutoresizingMaskIntoConstraints = false
        listContainerView.addSubview(listDivider)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = documentView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        listContainerView.addSubview(scrollView)

        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),

            compactCardView.leadingAnchor.constraint(equalTo: leadingAnchor),
            compactCardView.trailingAnchor.constraint(equalTo: trailingAnchor),
            compactCardView.topAnchor.constraint(equalTo: topAnchor),
            compactCardView.bottomAnchor.constraint(equalTo: bottomAnchor),

            listContainerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            listContainerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            listContainerView.topAnchor.constraint(equalTo: topAnchor),
            listContainerView.bottomAnchor.constraint(equalTo: bottomAnchor),

            listHeaderView.leadingAnchor.constraint(equalTo: listContainerView.leadingAnchor),
            listHeaderView.trailingAnchor.constraint(equalTo: listContainerView.trailingAnchor),
            listHeaderView.topAnchor.constraint(equalTo: listContainerView.topAnchor),
            listHeaderView.heightAnchor.constraint(equalToConstant: DragRelayShelfLayout.listHeaderHeight),

            listDivider.leadingAnchor.constraint(equalTo: listContainerView.leadingAnchor, constant: 10),
            listDivider.trailingAnchor.constraint(equalTo: listContainerView.trailingAnchor, constant: -10),
            listDivider.topAnchor.constraint(equalTo: listHeaderView.bottomAnchor),
            listDivider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.leadingAnchor.constraint(equalTo: listContainerView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: listContainerView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: listDivider.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: listContainerView.bottomAnchor, constant: -DragRelayShelfLayout.listBottomPadding + 2),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureReceiving(title: String, subtitle: String, fraction: Double, size: NSSize) {
        frame.size = size
        compactCardView.isHidden = false
        listContainerView.isHidden = true
        compactCardView.configureReceiving(title: title, subtitle: subtitle, fraction: fraction, width: size.width)
    }

    func configureReady(urls: [URL], title: String, totalBytes: UInt64, size: NSSize) {
        frame.size = size
        if urls.count <= 1 {
            compactCardView.isHidden = false
            listContainerView.isHidden = true
            compactCardView.configureReady(urls: urls, title: title, totalBytes: totalBytes)
        } else {
            compactCardView.isHidden = true
            listContainerView.isHidden = false
            listHeaderView.configure(urls: urls, totalBytes: totalBytes)
            rebuildRows(urls: urls, width: size.width)
        }
    }

    private func rebuildRows(urls: [URL], width: CGFloat) {
        for v in rowViews {
            v.removeFromSuperview()
        }
        rowViews.removeAll()

        let rowH = DragRelayShelfLayout.listRowHeight
        let totalH = CGFloat(urls.count) * rowH
        documentView.frame = NSRect(x: 0, y: 0, width: width, height: totalH)

        for (idx, url) in urls.enumerated() {
            let row = DragRelayFileRowView(frame: NSRect(x: 0, y: CGFloat(idx) * rowH, width: width, height: rowH))
            row.configure(url: url)
            row.onDragStarted = { [weak self] in self?.onDragStarted?() }
            row.onDragEnded = { [weak self] draggedURLs, op in self?.onDragEnded?(draggedURLs, op) }
            row.onRemoveRequested = { [weak self] removedURL in self?.onRemoveItemRequested?(removedURL) }
            documentView.addSubview(row)
            rowViews.append(row)
        }
        scrollView.hasVerticalScroller = urls.count > DragRelayShelfLayout.maxVisibleRows
        documentView.scroll(NSPoint(x: 0, y: 0))
    }
}

private final class FlippedStackDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 紧凑单卡视图（接收中 & 单文件）

@MainActor
private final class DragRelayCompactCardView: NSView, NSDraggingSource {
    var onDragStarted: (() -> Void)?
    var onDragEnded: (([URL], NSDragOperation) -> Void)?
    var onCloseRequested: (() -> Void)?

    private let iconView = NSImageView()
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

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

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

        configureToolbarIconButton(revealButton, symbolName: "folder", tooltip: "在访达中显示", target: self, action: #selector(handleRevealClicked))
        configureToolbarIconButton(closeButton, symbolName: "xmark", tooltip: "关闭浮卡", target: self, action: #selector(handleCloseClicked))
        addSubview(revealButton)
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 38),
            iconView.heightAnchor.constraint(equalToConstant: 38),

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

    func configureReceiving(title: String, subtitle: String, fraction: Double, width: CGFloat) {
        isReadyMode = false
        readyURLs = []
        iconView.image = NSImage(systemSymbolName: "arrow.down.doc.fill", accessibilityDescription: nil)
        iconView.contentTintColor = .controlAccentColor
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        revealButton.isHidden = true
        closeButton.isHidden = true
        progressTrack.isHidden = false
        let trackWidth = max(0, width - 24)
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
        titleLabel.stringValue = title
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
        subtitleLabel.stringValue = "\(sizeText) · 拖走使用 · 已复制 ⌘V"
        revealButton.isHidden = false
        closeButton.isHidden = false
        progressTrack.isHidden = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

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
        guard isReadyMode, !readyURLs.isEmpty, !didBeginDragForCurrentDown else { return }
        let dist = hypot(event.locationInWindow.x - dragStartInWindow.x, event.locationInWindow.y - dragStartInWindow.y)
        guard dist >= 3.0 else { return }

        didBeginDragForCurrentDown = true
        let downEvent = pendingMouseDownEvent ?? event
        pendingMouseDownEvent = nil

        let iconCenter = NSPoint(x: iconView.frame.midX, y: iconView.frame.midY)
        startNativeFileDrag(urls: readyURLs, anchorCenter: iconCenter, downEvent: downEvent, view: self, source: self)
        onDragStarted?()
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

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        DiagnosticLogger.shared.info("drag.relay", "单卡原生拖拽结束: op=\(operation.rawValue)")
        onDragEnded?(readyURLs, operation)
    }
}

// MARK: - 多文件列表顶部汇总栏（按住拖动一次全选拖走全部文件）

@MainActor
private final class DragRelayListHeaderView: NSView, NSDraggingSource {
    var onDragStarted: (() -> Void)?
    var onDragEnded: (([URL], NSDragOperation) -> Void)?
    var onCloseRequested: (() -> Void)?

    private let countBadge = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let revealButton = NSButton()
    private let closeButton = NSButton()

    private var allURLs: [URL] = []
    private var pendingMouseDownEvent: NSEvent?
    private var dragStartInWindow: NSPoint = .zero
    private var didBeginDragForCurrentDown: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        countBadge.font = .systemFont(ofSize: 11, weight: .bold)
        countBadge.textColor = .white
        countBadge.alignment = .center
        countBadge.wantsLayer = true
        countBadge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        countBadge.layer?.cornerRadius = 10
        countBadge.layer?.masksToBounds = true
        countBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(countBadge)

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        subtitleLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitleLabel)

        configureToolbarIconButton(revealButton, symbolName: "folder", tooltip: "在访达中显示全部", target: self, action: #selector(handleRevealClicked))
        configureToolbarIconButton(closeButton, symbolName: "xmark", tooltip: "关闭列表", target: self, action: #selector(handleCloseClicked))
        addSubview(revealButton)
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            countBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            countBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            countBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
            countBadge.heightAnchor.constraint(equalToConstant: 20),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),

            revealButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            revealButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            revealButton.widthAnchor.constraint(equalToConstant: 22),
            revealButton.heightAnchor.constraint(equalToConstant: 22),

            titleLabel.leadingAnchor.constraint(equalTo: countBadge.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: revealButton.leadingAnchor, constant: -6),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 7),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1.5),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(urls: [URL], totalBytes: UInt64) {
        allURLs = urls
        countBadge.stringValue = " \(urls.count) "
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
        titleLabel.stringValue = "已收到 \(urls.count) 项 · \(sizeText)"
        subtitleLabel.stringValue = "拖此处全选 · 按行单拖 · ⌘V"
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard !allURLs.isEmpty else {
            super.mouseDown(with: event)
            return
        }
        pendingMouseDownEvent = event
        dragStartInWindow = event.locationInWindow
        didBeginDragForCurrentDown = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !allURLs.isEmpty, !didBeginDragForCurrentDown else { return }
        let dist = hypot(event.locationInWindow.x - dragStartInWindow.x, event.locationInWindow.y - dragStartInWindow.y)
        guard dist >= 3.0 else { return }

        didBeginDragForCurrentDown = true
        let downEvent = pendingMouseDownEvent ?? event
        pendingMouseDownEvent = nil

        let anchor = NSPoint(x: countBadge.frame.midX, y: countBadge.frame.midY)
        startNativeFileDrag(urls: allURLs, anchorCenter: anchor, downEvent: downEvent, view: self, source: self)
        onDragStarted?()
    }

    override func mouseUp(with event: NSEvent) {
        pendingMouseDownEvent = nil
        didBeginDragForCurrentDown = false
    }

    @objc private func handleRevealClicked() {
        guard !allURLs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(allURLs)
    }

    @objc private func handleCloseClicked() {
        onCloseRequested?()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        DiagnosticLogger.shared.info("drag.relay", "列表顶栏全选拖拽结束: count=\(allURLs.count) op=\(operation.rawValue)")
        onDragEnded?(allURLs, operation)
    }
}

// MARK: - 多文件列表单行视图（悬停高亮 + 独立拖出单个文件 + 单行移除）

@MainActor
private final class DragRelayFileRowView: NSView, NSDraggingSource {
    var onDragStarted: (() -> Void)?
    var onDragEnded: (([URL], NSDragOperation) -> Void)?
    var onRemoveRequested: ((URL) -> Void)?

    private let hoverBg = NSView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let removeButton = NSButton()
    private var hoverArea: NSTrackingArea?

    private var fileURL: URL?
    private var pendingMouseDownEvent: NSEvent?
    private var dragStartInWindow: NSPoint = .zero
    private var didBeginDragForCurrentDown: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        hoverBg.wantsLayer = true
        hoverBg.layer?.cornerRadius = 8
        hoverBg.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        hoverBg.isHidden = true
        hoverBg.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hoverBg)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameLabel)

        metaLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.alignment = .right
        metaLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        metaLabel.setContentHuggingPriority(.required, for: .horizontal)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metaLabel)

        configureToolbarIconButton(removeButton, symbolName: "xmark", tooltip: "从此列表移除", target: self, action: #selector(handleRemoveClicked))
        removeButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
        removeButton.alphaValue = 0.55
        addSubview(removeButton)

        NSLayoutConstraint.activate([
            hoverBg.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            hoverBg.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            hoverBg.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            hoverBg.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 18),
            removeButton.heightAnchor.constraint(equalToConstant: 18),

            metaLabel.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor, constant: -6),
            metaLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: metaLabel.leadingAnchor, constant: -8),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(url: URL) {
        fileURL = url
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 24, height: 24)
        iconView.image = icon
        nameLabel.stringValue = url.lastPathComponent

        let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        if vals?.isDirectory == true {
            metaLabel.stringValue = "文件夹"
        } else {
            let sz = Int64(max(0, vals?.fileSize ?? 0))
            metaLabel.stringValue = ByteCountFormatter.string(fromByteCount: sz, countStyle: .file)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hoverBg.isHidden = false
        removeButton.alphaValue = 1.0
    }

    override func mouseExited(with event: NSEvent) {
        hoverBg.isHidden = true
        removeButton.alphaValue = 0.55
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard fileURL != nil else {
            super.mouseDown(with: event)
            return
        }
        pendingMouseDownEvent = event
        dragStartInWindow = event.locationInWindow
        didBeginDragForCurrentDown = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let url = fileURL, !didBeginDragForCurrentDown else { return }
        let dist = hypot(event.locationInWindow.x - dragStartInWindow.x, event.locationInWindow.y - dragStartInWindow.y)
        guard dist >= 3.0 else { return }

        didBeginDragForCurrentDown = true
        let downEvent = pendingMouseDownEvent ?? event
        pendingMouseDownEvent = nil

        let anchor = NSPoint(x: iconView.frame.midX, y: iconView.frame.midY)
        startNativeFileDrag(urls: [url], anchorCenter: anchor, downEvent: downEvent, view: self, source: self)
        onDragStarted?()
    }

    override func mouseUp(with event: NSEvent) {
        pendingMouseDownEvent = nil
        didBeginDragForCurrentDown = false
    }

    @objc private func handleRemoveClicked() {
        guard let url = fileURL else { return }
        onRemoveRequested?(url)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard let url = fileURL else { return }
        DiagnosticLogger.shared.info("drag.relay", "列表单行拖拽结束: file=\(url.lastPathComponent) op=\(operation.rawValue)")
        onDragEnded?([url], operation)
    }
}

// MARK: - 共享辅助函数

@MainActor
private func configureToolbarIconButton(
    _ btn: NSButton,
    symbolName: String,
    tooltip: String,
    target: AnyObject,
    action: Selector
) {
    btn.isBordered = false
    btn.bezelStyle = .regularSquare
    btn.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
    btn.imagePosition = .imageOnly
    btn.contentTintColor = .secondaryLabelColor
    btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
    btn.toolTip = tooltip
    btn.target = target
    btn.action = action
    btn.translatesAutoresizingMaskIntoConstraints = false
}

@MainActor
private func startNativeFileDrag(
    urls: [URL],
    anchorCenter: NSPoint,
    downEvent: NSEvent,
    view: NSView,
    source: NSDraggingSource
) {
    var items: [NSDraggingItem] = []
    items.reserveCapacity(urls.count)
    for (index, url) in urls.enumerated() {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 42, height: 42)
        let offset = CGFloat(min(index, 4)) * 3.0
        let frame = NSRect(
            x: anchorCenter.x - 21 + offset,
            y: anchorCenter.y - 21 - offset,
            width: 42,
            height: 42
        )
        item.setDraggingFrame(frame, contents: icon)
        items.append(item)
    }
    let session = view.beginDraggingSession(with: items, event: downEvent, source: source)
    session.animatesToStartingPositionsOnCancelOrFail = true
    DiagnosticLogger.shared.info("drag.relay", "从随手浮卡启动原生拖拽: count=\(items.count)")
}
