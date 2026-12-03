import AppKit
import MagicKVMCore

@MainActor
public protocol EdgeDropPanelDelegate: AnyObject {
    func edgeDropPanel(_ panel: EdgeDropPanel, didReceiveDroppedURLs urls: [URL])
}

/// 屏幕边缘半透明毛玻璃感应投送条（拖着文件靠近跨屏边缘时滑出，松手即传输）
@MainActor
public final class EdgeDropPanel: NSPanel {
    public weak var dropDelegate: EdgeDropPanelDelegate?
    public private(set) var isDragHovering: Bool = false

    private let dropView = EdgeDropTargetView()
    private var currentEdge: ScreenEdge = .right
    private var targetDeviceName: String = "对端 Mac"
    private var pendingHideAfterDrag: Bool = false
    private var currentQuartzFrame: CGRect = .zero

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 92, height: 340),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false

        dropView.onHoverChanged = { [weak self] hovering in
            guard let self else { return }
            self.isDragHovering = hovering
            if !hovering && self.pendingHideAfterDrag {
                self.hidePanel()
            }
        }
        dropView.onDragSessionEnded = { [weak self] in
            self?.hidePanel()
        }
        dropView.onDropURLs = { [weak self] urls in
            guard let self else { return }
            self.hidePanel()
            self.dropDelegate?.edgeDropPanel(self, didReceiveDroppedURLs: urls)
        }
        contentView = dropView
    }

    public func showPanel(
        on edge: ScreenEdge,
        nearQuartzPoint cursorPoint: CGPoint? = nil,
        displayGeometry: DisplayGeometry,
        targetDeviceName: String
    ) {
        self.pendingHideAfterDrag = false
        if isVisible && currentEdge == edge {
            if let cursorPoint {
                if currentQuartzFrame.insetBy(dx: -24, dy: -24).contains(cursorPoint) {
                    if self.targetDeviceName != targetDeviceName {
                        self.targetDeviceName = targetDeviceName
                        dropView.configure(edge: edge, targetDeviceName: targetDeviceName, isHovered: isDragHovering)
                    }
                    orderFrontRegardless()
                    return
                }
            } else {
                orderFrontRegardless()
                return
            }
        }

        self.currentEdge = edge
        self.targetDeviceName = targetDeviceName
        self.isDragHovering = false

        let quartzScreen = displayGeometry.edgeBounds(for: edge)
        let margin: CGFloat = 6
        let quartzFrame: CGRect

        switch edge {
        case .left:
            let w: CGFloat = 96
            let h: CGFloat = min(360, quartzScreen.height * 0.5)
            let rawY = (cursorPoint?.y ?? quartzScreen.midY) - h / 2
            let minY = quartzScreen.minY + margin
            let maxY = max(minY, quartzScreen.maxY - h - margin)
            quartzFrame = CGRect(
                x: quartzScreen.minX + margin,
                y: min(max(rawY, minY), maxY),
                width: w,
                height: h
            )
        case .right:
            let w: CGFloat = 96
            let h: CGFloat = min(360, quartzScreen.height * 0.5)
            let rawY = (cursorPoint?.y ?? quartzScreen.midY) - h / 2
            let minY = quartzScreen.minY + margin
            let maxY = max(minY, quartzScreen.maxY - h - margin)
            quartzFrame = CGRect(
                x: quartzScreen.maxX - w - margin,
                y: min(max(rawY, minY), maxY),
                width: w,
                height: h
            )
        case .top:
            let w: CGFloat = min(400, quartzScreen.width * 0.45)
            let h: CGFloat = 84
            let rawX = (cursorPoint?.x ?? quartzScreen.midX) - w / 2
            let minX = quartzScreen.minX + margin
            let maxX = max(minX, quartzScreen.maxX - w - margin)
            quartzFrame = CGRect(
                x: min(max(rawX, minX), maxX),
                y: quartzScreen.minY + margin,
                width: w,
                height: h
            )
        case .bottom:
            let w: CGFloat = min(400, quartzScreen.width * 0.45)
            let h: CGFloat = 84
            let rawX = (cursorPoint?.x ?? quartzScreen.midX) - w / 2
            let minX = quartzScreen.minX + margin
            let maxX = max(minX, quartzScreen.maxX - w - margin)
            quartzFrame = CGRect(
                x: min(max(rawX, minX), maxX),
                y: quartzScreen.maxY - h - margin,
                width: w,
                height: h
            )
        }

        self.currentQuartzFrame = quartzFrame
        let appKitFrame = displayGeometry.quartzToAppKitRect(quartzFrame)
        setFrame(appKitFrame, display: true)
        dropView.configure(edge: edge, targetDeviceName: targetDeviceName, isHovered: false)
        orderFrontRegardless()
    }

    /// 松手瞬间若鼠标正悬停于投送条内，延迟到系统原生 CoreDrag 完成投递后再隐藏，避免抢先 orderOut 导致投递被取消
    public func hidePanelIfNotHovered() {
        if isDragHovering {
            pendingHideAfterDrag = true
            return
        }
        hidePanel()
    }

    public func hidePanel() {
        isDragHovering = false
        pendingHideAfterDrag = false
        dropView.configure(edge: currentEdge, targetDeviceName: targetDeviceName, isHovered: false)
        orderOut(nil)
    }
}

private final class EdgeDropTargetView: NSView {
    var onDropURLs: (([URL]) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onDragSessionEnded: (() -> Void)?

    private let effectView = NSVisualEffectView()
    private let borderLayer = CAShapeLayer()
    private let stackView = NSStackView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    private var edge: ScreenEdge = .right
    private var targetName: String = "对端 Mac"
    private var isHovered: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = 20
        layer?.masksToBounds = true

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)

        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.lineWidth = 2.5
        borderLayer.lineDashPattern = [6, 4]
        layer?.addSublayer(borderLayer)

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 26, weight: .semibold)
        iconView.contentTintColor = .controlAccentColor

        titleLabel.alignment = .center
        titleLabel.maximumNumberOfLines = 3
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor

        stackView.orientation = .vertical
        stackView.alignment = .centerX
        stackView.spacing = 8
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(titleLabel)
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.centerXAnchor.constraint(equalTo: centerXAnchor),
            stackView.centerYAnchor.constraint(equalTo: centerYAnchor),
            stackView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            stackView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)
        ])
    }

    override func layout() {
        super.layout()
        let insetRect = bounds.insetBy(dx: 3, dy: 3)
        borderLayer.path = CGPath(roundedRect: insetRect, cornerWidth: 18, cornerHeight: 18, transform: nil)
    }

    func configure(edge: ScreenEdge, targetDeviceName: String, isHovered: Bool) {
        self.edge = edge
        self.targetName = targetDeviceName
        self.isHovered = isHovered

        stackView.orientation = (edge == .left || edge == .right) ? .vertical : .horizontal
        iconView.image = NSImage(
            systemSymbolName: isHovered ? "arrow.up.doc.fill" : "tray.and.arrow.up.fill",
            accessibilityDescription: "局域网投送"
        )
        titleLabel.stringValue = isHovered
            ? "松开传至\n\(targetDeviceName)"
            : "拖至此处\n极速发送"

        borderLayer.strokeColor = (isHovered ? NSColor.controlAccentColor : NSColor.secondaryLabelColor.withAlphaComponent(0.6)).cgColor
        iconView.contentTintColor = isHovered ? .controlAccentColor : .labelColor
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else {
            onHoverChanged?(false)
            return []
        }
        configure(edge: edge, targetDeviceName: targetName, isHovered: true)
        onHoverChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractFileURLs(from: sender.draggingPasteboard)
        return urls.isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        configure(edge: edge, targetDeviceName: targetName, isHovered: false)
        onHoverChanged?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = extractFileURLs(from: sender.draggingPasteboard)
        configure(edge: edge, targetDeviceName: targetName, isHovered: false)
        onHoverChanged?(false)
        guard !urls.isEmpty else { return false }
        onDropURLs?(urls)
        return true
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        configure(edge: edge, targetDeviceName: targetName, isHovered: false)
        onHoverChanged?(false)
        onDragSessionEnded?()
    }

    private func extractFileURLs(from pb: NSPasteboard) -> [URL] {
        (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}
