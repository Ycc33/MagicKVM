import AppKit
import MagicKVMCore

@MainActor
public protocol EdgeDropPanelDelegate: AnyObject {
    func edgeDropPanel(_ panel: EdgeDropPanel, didReceiveDroppedURLs urls: [URL], cleanupDirectory: URL?)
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
    private var stealthCaptureCallback: (([URL], URL?) -> Void)?
    private var stealthEnteredCallback: (() -> Void)?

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
            if hovering, let enteredCb = self.stealthEnteredCallback {
                self.stealthEnteredCallback = nil
                enteredCb()
            }
            if !hovering && self.pendingHideAfterDrag {
                self.hidePanel()
            }
        }
        dropView.onDragSessionEnded = { [weak self] in
            self?.hidePanel()
        }
        dropView.onDropURLs = { [weak self] urls, cleanupDir in
            guard let self else { return }
            let stealthCb = self.stealthCaptureCallback
            self.stealthCaptureCallback = nil
            self.hidePanel()
            if let stealthCb {
                stealthCb(urls, cleanupDir)
            } else {
                self.dropDelegate?.edgeDropPanel(self, didReceiveDroppedURLs: urls, cleanupDirectory: cleanupDir)
            }
        }
        contentView = dropView
    }

    public func showPanel(
        on edge: ScreenEdge,
        nearQuartzPoint cursorPoint: CGPoint? = nil,
        displayGeometry: DisplayGeometry,
        targetDeviceName: String
    ) {
        self.stealthCaptureCallback = nil
        self.alphaValue = 1.0
        self.hasShadow = true
        self.level = .popUpMenu
        self.dropView.isStealthMode = false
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

    /// 无缝接力拖拽遇到文件承诺（NSFilePromiseReceiver）或不可直接读取的沙盒容器文件时，
    /// 在光标下方弹出极微隐形捕获窗接住系统 `performDragOperation` 授权窗口完成同步暂存
    public func showStealthCapture(
        on edge: ScreenEdge,
        atQuartzPoint cursorPoint: CGPoint,
        displayGeometry: DisplayGeometry,
        onEntered: (() -> Void)? = nil,
        onCaptured: @escaping ([URL], URL?) -> Void
    ) {
        self.stealthEnteredCallback = onEntered
        self.stealthCaptureCallback = onCaptured
        self.currentEdge = edge
        self.pendingHideAfterDrag = false
        self.isDragHovering = false
        self.dropView.isStealthMode = true
        self.hasShadow = false
        self.level = .screenSaver
        self.alphaValue = 0.01

        let size: CGFloat = 24
        let quartzFrame = CGRect(
            x: cursorPoint.x - size * 0.5,
            y: cursorPoint.y - size * 0.5,
            width: size,
            height: size
        )
        self.currentQuartzFrame = quartzFrame
        setFrame(displayGeometry.quartzToAppKitRect(quartzFrame), display: true)
        orderFrontRegardless()
    }

    public func hideStealthCapture() {
        guard stealthCaptureCallback != nil || stealthEnteredCallback != nil || dropView.isStealthMode else { return }
        stealthCaptureCallback = nil
        stealthEnteredCallback = nil
        hidePanel()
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
        stealthCaptureCallback = nil
        stealthEnteredCallback = nil
        dropView.isStealthMode = false
        alphaValue = 1.0
        hasShadow = true
        level = .popUpMenu
        dropView.configure(edge: currentEdge, targetDeviceName: targetDeviceName, isHovered: false)
        orderOut(nil)
    }

    /// 将来自沙盒临时目录（如 `.../drag/`）或小体积文件的拖放 URL 同步克隆/读取到应用缓存暂存目录
    public static func stageFileURLsForOutgoing(_ urls: [URL]) -> (urls: [URL], cleanupDir: URL?) {
        EdgeDropTargetView.stageDroppedURLsIfNeeded(urls)
    }
}

private final class EdgeDropTargetView: NSView {
    var onDropURLs: (([URL], URL?) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onDragSessionEnded: (() -> Void)?
    var isStealthMode: Bool = false

    private let promiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.magickvm.filepromise"
        q.maxConcurrentOperationCount = 1
        return q
    }()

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
        var types: [NSPasteboard.PasteboardType] = [.fileURL]
        types.append(contentsOf: NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        registerForDraggedTypes(types)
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
        guard hasSupportedDragContent(in: sender.draggingPasteboard) else {
            onHoverChanged?(false)
            return []
        }
        if !isStealthMode {
            configure(edge: edge, targetDeviceName: targetName, isHovered: true)
        }
        onHoverChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        return hasSupportedDragContent(in: sender.draggingPasteboard) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if !isStealthMode {
            configure(edge: edge, targetDeviceName: targetName, isHovered: false)
        }
        onHoverChanged?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        if !isStealthMode {
            configure(edge: edge, targetDeviceName: targetName, isHovered: false)
        }
        onHoverChanged?(false)

        if let promises = pb.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
           !promises.isEmpty
        {
            let stagingDir = Self.makeStagingDirectory()
            do {
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            } catch {
                return false
            }

            let lock = NSLock()
            var receivedURLs: [URL] = []
            let group = DispatchGroup()
            for promise in promises {
                group.enter()
                promise.receivePromisedFiles(atDestination: stagingDir, options: [:], operationQueue: promiseQueue) { fileURL, err in
                    defer { group.leave() }
                    if err == nil {
                        lock.lock()
                        receivedURLs.append(fileURL)
                        lock.unlock()
                    }
                }
            }
            group.notify(queue: .main) { [weak self] in
                if receivedURLs.isEmpty {
                    try? FileManager.default.removeItem(at: stagingDir)
                } else {
                    self?.onDropURLs?(receivedURLs, stagingDir)
                }
            }
            return true
        }

        let urls = extractFileURLs(from: pb)
        guard !urls.isEmpty else { return false }
        let staged = Self.stageDroppedURLsIfNeeded(urls)
        onDropURLs?(staged.urls, staged.cleanupDir)
        return true
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        configure(edge: edge, targetDeviceName: targetName, isHovered: false)
        onHoverChanged?(false)
        onDragSessionEnded?()
    }

    private func hasSupportedDragContent(in pb: NSPasteboard) -> Bool {
        if !extractFileURLs(from: pb).isEmpty {
            return true
        }
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        return pb.availableType(from: promiseTypes) != nil
    }

    private func extractFileURLs(from pb: NSPasteboard) -> [URL] {
        (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    private static func makeStagingDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("MagicKVM/OutgoingStaging", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// 在 performDragOperation 同步回调窗口内把沙盒临时拖拽文件（如微信 `.../drag/`）复制/克隆到应用缓存目录，
    /// 避免系统在拖拽会话结束后立即回收临时沙盒授权或清理临时文件导致后续读取报无权限错误。
    static func stageDroppedURLsIfNeeded(_ urls: [URL]) -> (urls: [URL], cleanupDir: URL?) {
        let stageDir = Self.makeStagingDirectory()
        let base = stageDir.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let baseVolumeID = (try? base.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject

        var didCreateStageDir = false
        var didStageAny = false
        var usedNames = Set<String>()
        var resultURLs: [URL] = []

        for rawURL in urls {
            let accessed = rawURL.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    rawURL.stopAccessingSecurityScopedResource()
                }
            }
            let resolved = (rawURL as NSURL).filePathURL ?? rawURL.standardizedFileURL
            let isTransientPath = FileTransferEngine.needsImmediateStaging(url: resolved)

            let vals = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .volumeIdentifierKey])
            let isDir = vals?.isDirectory ?? false
            let isSmallFile = !isDir && (vals?.fileSize ?? Int.max) <= 64 * 1024 * 1024
            let sameVolume: Bool = {
                guard let baseVol = baseVolumeID,
                      let itemVol = vals?.volumeIdentifier as? NSObject else {
                    return false
                }
                return baseVol == itemVol
            }()

            if isTransientPath || sameVolume || isSmallFile {
                if !didCreateStageDir {
                    try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
                    didCreateStageDir = true
                }
                var candidateName = resolved.lastPathComponent
                if candidateName.isEmpty {
                    candidateName = "file"
                }
                if usedNames.contains(candidateName) {
                    let ext = resolved.pathExtension
                    let stem = ext.isEmpty ? candidateName : resolved.deletingPathExtension().lastPathComponent
                    var counter = 2
                    while usedNames.contains(candidateName) {
                        candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
                        counter += 1
                    }
                }
                usedNames.insert(candidateName)
                let dst = stageDir.appendingPathComponent(candidateName, isDirectory: isDir)

                var stagedOK = false
                if (try? FileManager.default.copyItem(at: resolved, to: dst)) != nil {
                    stagedOK = true
                } else if !isDir && isSmallFile,
                          let data = try? Data(contentsOf: resolved),
                          (try? data.write(to: dst, options: .atomic)) != nil {
                    stagedOK = true
                }

                if stagedOK {
                    didStageAny = true
                    resultURLs.append(dst)
                } else {
                    resultURLs.append(resolved)
                }
            } else {
                resultURLs.append(resolved)
            }
        }

        if !didStageAny && didCreateStageDir {
            try? FileManager.default.removeItem(at: stageDir)
        }
        return (resultURLs, didStageAny ? stageDir : nil)
    }
}
