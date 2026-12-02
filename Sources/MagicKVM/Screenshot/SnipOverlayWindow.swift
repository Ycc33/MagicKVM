import AppKit
import CoreGraphics
import Foundation

public enum SnipActionResult {
    case copy(image: NSImage, pngData: Data)
    case pin(image: NSImage, pngData: Data, screenRect: NSRect)
    case shareToPeer(image: NSImage, pngData: Data)
    case save(image: NSImage, pngData: Data)
    case copiedColorHex(String)
    case cancelled
}

/// Snipaste 风格全屏冻屏框选与标注覆盖窗口
@MainActor
public final class SnipOverlayWindow: NSPanel {
    private let canvasView: SnipCanvasView
    private var completion: ((SnipActionResult) -> Void)?

    public init(captured: CapturedScreen, canShareToPeer: Bool, onComplete: @escaping (SnipActionResult) -> Void) {
        self.completion = onComplete
        self.canvasView = SnipCanvasView(captured: captured, canShareToPeer: canShareToPeer)

        super.init(
            contentRect: captured.screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        isOpaque = true
        backgroundColor = .black
        level = .screenSaver
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false

        contentView = canvasView
        canvasView.onFinish = { [weak self] result in
            guard let self else { return }
            let cb = self.completion
            self.completion = nil
            self.orderOut(nil)
            cb?(result)
        }
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { true }

    public func present() {
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        makeFirstResponder(canvasView)
    }
}

private enum DragMode {
    case none
    case creatingSelection(anchor: CGPoint)
    case movingSelection(lastPoint: CGPoint)
    case resizingHandle(index: Int) // 0..7 顺时针：TL, T, TR, R, BR, B, BL, L
    case drawingAnnotation
}

private final class SnipCanvasView: NSView, NSTextFieldDelegate {
    var onFinish: ((SnipActionResult) -> Void)?

    private let captured: CapturedScreen
    private let canShareToPeer: Bool
    private var trackingArea: NSTrackingArea?

    // 选区与标注状态
    private var selectionRect: CGRect?
    private var dragMode: DragMode = .none
    private var annotations: [AnnotationItem] = []
    private var draftAnnotation: AnnotationItem?
    private var draftOrigin: CGPoint = .zero
    private var draftPoints: [CGPoint] = []

    // 当前选中的工具、颜色与线宽
    private var activeTool: AnnotationTool = .select
    private var activeColor: AnnotationColorPreset = AnnotationColorPreset.presets[0]
    private var activeLineWidth: CGFloat = 4.0

    // 光标放大镜位置
    private var hoverPoint: CGPoint?
    private var activeTextField: NSTextField?
    private var activeTextPosition: CGPoint = .zero

    // 浮动工具条视图
    private let toolbarView = NSVisualEffectView()
    private var toolButtons: [AnnotationTool: NSButton] = [:]
    private var colorButtons: [NSButton] = []
    private var widthButtons: [NSButton] = []
    private var shareButton: NSButton?
    private var undoButton: NSButton?

    init(captured: CapturedScreen, canShareToPeer: Bool) {
        self.captured = captured
        self.canShareToPeer = canShareToPeer
        super.init(frame: NSRect(origin: .zero, size: captured.screenFrame.size))
        setupToolbar()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override var acceptsFirstResponder: Bool { true }

    // MARK: - 键盘快捷键

    override func keyDown(with event: NSEvent) {
        if activeTextField != nil {
            super.keyDown(with: event)
            return
        }

        let cmd = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case 53: // Esc
            onFinish?(.cancelled)
        case 36, 76: // Enter / Return
            if cmd {
                commitAction(.shareToPeer)
            } else {
                commitAction(.copy)
            }
        case 17: // T
            commitAction(.pin)
        case 6 where cmd: // Cmd+Z
            undoLastAnnotation()
        case 8 where cmd: // Cmd+C
            commitAction(.copy)
        case 8 where !cmd: // C (取色复制)
            copyHoveredColorHex()
        case 1 where cmd: // Cmd+S
            commitAction(.save)
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: - 鼠标交互

    override func mouseMoved(with event: NSEvent) {
        hoverPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        onFinish?(.cancelled)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        hoverPoint = pt

        // 提交正在编辑的文字框
        if activeTextField != nil {
            commitActiveTextField()
        }

        // 双击选区内部直接复制
        if event.clickCount == 2, let sel = selectionRect, sel.contains(pt), activeTool == .select {
            commitAction(.copy)
            return
        }

        guard let sel = selectionRect else {
            toolbarView.isHidden = true
            dragMode = .creatingSelection(anchor: pt)
            selectionRect = CGRect(origin: pt, size: .zero)
            needsDisplay = true
            return
        }

        // 检查 8 个手柄
        if let handleIdx = hitTestHandle(at: pt, selection: sel) {
            toolbarView.isHidden = true
            dragMode = .resizingHandle(index: handleIdx)
            return
        }

        // 选区外拖拽重新框选（当尚未有标注且为 select 工具时）
        if !sel.contains(pt) && annotations.isEmpty && activeTool == .select {
            toolbarView.isHidden = true
            dragMode = .creatingSelection(anchor: pt)
            selectionRect = CGRect(origin: pt, size: .zero)
            needsDisplay = true
            return
        }

        guard sel.contains(pt) else { return }

        if activeTool == .select {
            toolbarView.isHidden = true
            dragMode = .movingSelection(lastPoint: pt)
            return
        }

        if activeTool == .text {
            beginTextInput(at: pt)
            return
        }

        dragMode = .drawingAnnotation
        draftOrigin = pt
        draftPoints = [pt]
        updateDraftAnnotation(currentPoint: pt)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampToBounds(convert(event.locationInWindow, from: nil))
        hoverPoint = pt

        switch dragMode {
        case .none:
            break
        case .creatingSelection(let anchor):
            selectionRect = AnnotationRenderer.normalizedRect(from: anchor, to: pt)
            needsDisplay = true
        case .movingSelection(let last):
            guard var sel = selectionRect else { return }
            let dx = pt.x - last.x
            let dy = pt.y - last.y
            sel.origin.x = min(max(0, sel.origin.x + dx), bounds.width - sel.width)
            sel.origin.y = min(max(0, sel.origin.y + dy), bounds.height - sel.height)
            selectionRect = sel
            dragMode = .movingSelection(lastPoint: pt)
            needsDisplay = true
        case .resizingHandle(let idx):
            guard let sel = selectionRect else { return }
            selectionRect = resizedRect(sel, handleIndex: idx, to: pt)
            needsDisplay = true
        case .drawingAnnotation:
            draftPoints.append(pt)
            updateDraftAnnotation(currentPoint: pt)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch dragMode {
        case .creatingSelection, .movingSelection, .resizingHandle:
            if let sel = selectionRect, sel.width >= 6, sel.height >= 6 {
                layoutToolbar(around: sel)
            } else {
                selectionRect = nil
                toolbarView.isHidden = true
            }
        case .drawingAnnotation:
            if let item = draftAnnotation {
                annotations.append(item)
                draftAnnotation = nil
                refreshToolbarState()
            }
        case .none:
            break
        }
        dragMode = .none
        needsDisplay = true
    }

    // MARK: - 绘制画面

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. 底层高清截图
        ctx.draw(captured.cgImage, in: bounds)

        // 2. 暗色遮罩（选区内部镂空，保持原亮）
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.48).cgColor)
        if let sel = selectionRect, sel.width > 0, sel.height > 0 {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(sel)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        guard let sel = selectionRect, sel.width > 0, sel.height > 0 else {
            // 未形成选区时绘制光标十字线与放大镜
            if let hp = hoverPoint {
                drawCrosshair(at: hp, in: ctx)
                drawMagnifier(at: hp, in: ctx)
            }
            return
        }

        // 3. 选区内裁剪绘制已有标注及草稿标注
        ctx.saveGState()
        ctx.clip(to: sel)
        for item in annotations {
            AnnotationRenderer.drawPreviewAnnotation(
                item,
                in: ctx,
                sourceCGImage: captured.cgImage,
                viewSize: bounds.size
            )
        }
        if let draft = draftAnnotation {
            AnnotationRenderer.drawPreviewAnnotation(
                draft,
                in: ctx,
                sourceCGImage: captured.cgImage,
                viewSize: bounds.size
            )
        }
        ctx.restoreGState()

        // 4. 选区亮青色边框与 8 手柄
        ctx.saveGState()
        ctx.setStrokeColor(NSColor(srgbRed: 0.22, green: 0.80, blue: 0.98, alpha: 1.0).cgColor)
        ctx.setLineWidth(2.0)
        ctx.stroke(sel)

        for handleRect in handleRects(for: sel) {
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: handleRect)
            ctx.setStrokeColor(NSColor(srgbRed: 0.14, green: 0.54, blue: 0.96, alpha: 1.0).cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: handleRect)
        }
        ctx.restoreGState()

        // 5. 左上角像素尺寸胶囊
        let pxW = Int((sel.width * captured.backingScaleFactor).rounded())
        let pxH = Int((sel.height * captured.backingScaleFactor).rounded())
        drawSizeBadge(text: "\(pxW) × \(pxH)", near: sel, in: ctx)

        // 拖拽框选或调整手柄期间同步展示放大镜精确定位
        if case .creatingSelection = dragMode, let hp = hoverPoint {
            drawMagnifier(at: hp, in: ctx)
        } else if case .resizingHandle = dragMode, let hp = hoverPoint {
            drawMagnifier(at: hp, in: ctx)
        }
    }

    private func drawCrosshair(at pt: CGPoint, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(NSColor(srgbRed: 0.25, green: 0.86, blue: 0.98, alpha: 0.6).cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: 0, y: pt.y))
        ctx.addLine(to: CGPoint(x: bounds.width, y: pt.y))
        ctx.move(to: CGPoint(x: pt.x, y: 0))
        ctx.addLine(to: CGPoint(x: pt.x, y: bounds.height))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawSizeBadge(text: String, near sel: CGRect, in ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()
        let badgeSize = CGSize(width: textSize.width + 14, height: 22)
        let badgeY = sel.maxY + 6 + badgeSize.height <= bounds.height ? sel.maxY + 6 : sel.maxY - badgeSize.height - 6
        let badgeOrigin = CGPoint(x: min(sel.minX, bounds.width - badgeSize.width - 8), y: max(6, badgeY))
        let badgeRect = CGRect(origin: badgeOrigin, size: badgeSize)

        let path = CGPath(roundedRect: badgeRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.76).cgColor)
        ctx.addPath(path)
        ctx.fillPath()

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        attrStr.draw(at: CGPoint(x: badgeRect.minX + 7, y: badgeRect.minY + 3))
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawMagnifier(at pt: CGPoint, in ctx: CGContext) {
        let magSize: CGFloat = 116
        let infoHeight: CGFloat = 42
        let offset: CGFloat = 20

        var mx = pt.x + offset
        var my = pt.y - offset - magSize - infoHeight
        if mx + magSize > bounds.width - 8 {
            mx = pt.x - offset - magSize
        }
        if my < 8 {
            my = pt.y + offset
        }

        let boxRect = CGRect(x: mx, y: my, width: magSize, height: magSize + infoHeight)
        let imgRect = CGRect(x: mx, y: my + infoHeight, width: magSize, height: magSize)

        ctx.saveGState()
        let bgPath = CGPath(roundedRect: boxRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.setFillColor(NSColor(white: 0.1, alpha: 0.92).cgColor)
        ctx.addPath(bgPath)
        ctx.fillPath()

        // 截取以光标为中心的 15x15 逻辑像素放大绘制
        let scaleX = CGFloat(captured.cgImage.width) / bounds.width
        let scaleY = CGFloat(captured.cgImage.height) / bounds.height
        let pxX = Int((pt.x * scaleX).rounded())
        let pxY = Int(((bounds.height - pt.y) * scaleY).rounded())
        let patchRadius = 10
        let cropRect = CGRect(
            x: pxX - patchRadius,
            y: pxY - patchRadius,
            width: patchRadius * 2 + 1,
            height: patchRadius * 2 + 1
        )

        if let sub = captured.cgImage.cropping(to: cropRect) {
            ctx.saveGState()
            let imgPath = CGPath(roundedRect: imgRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            ctx.addPath(imgPath)
            ctx.clip()
            ctx.interpolationQuality = .none
            ctx.draw(sub, in: imgRect)

            // 中心像素高亮方框
            let cell = magSize / CGFloat(patchRadius * 2 + 1)
            let centerBox = CGRect(
                x: imgRect.midX - cell * 0.5,
                y: imgRect.midY - cell * 0.5,
                width: cell,
                height: cell
            )
            ctx.setStrokeColor(NSColor(srgbRed: 0.22, green: 0.85, blue: 0.98, alpha: 1).cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(centerBox)
            ctx.restoreGState()
        }

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(bgPath)
        ctx.strokePath()

        let hex = sampledHexColor(atPixelX: pxX, pixelY: pxY) ?? "#000000"
        let text = "\(pxX),\(pxY)  \(hex)\n按 C 复制色值"
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: para
        ]
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSAttributedString(string: text, attributes: attrs).draw(in: CGRect(x: mx + 4, y: my + 5, width: magSize - 8, height: infoHeight - 8))
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }

    // MARK: - 浮动标注与操作工具栏

    private func setupToolbar() {
        toolbarView.material = .hudWindow
        toolbarView.blendingMode = .withinWindow
        toolbarView.state = .active
        toolbarView.wantsLayer = true
        toolbarView.layer?.cornerRadius = 10
        toolbarView.layer?.masksToBounds = true
        toolbarView.layer?.borderWidth = 1
        toolbarView.layer?.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
        toolbarView.isHidden = true

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false

        // 1. 标注工具按钮
        let tools: [AnnotationTool] = [.rect, .ellipse, .arrow, .pen, .mosaic, .text]
        for tool in tools {
            let btn = NSButton()
            btn.bezelStyle = .rounded
            btn.isBordered = true
            btn.image = NSImage(systemSymbolName: tool.symbolName, accessibilityDescription: tool.title)
            btn.toolTip = tool.title
            btn.tag = tools.firstIndex(of: tool) ?? 0
            btn.target = self
            btn.action = #selector(onSelectTool(_:))
            btn.widthAnchor.constraint(equalToConstant: 30).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
            toolButtons[tool] = btn
            row.addArrangedSubview(btn)
        }

        row.addArrangedSubview(makeSeparator())

        // 2. 6 色圆点
        for (idx, preset) in AnnotationColorPreset.presets.enumerated() {
            let btn = NSButton()
            btn.title = ""
            btn.isBordered = false
            btn.wantsLayer = true
            btn.layer?.backgroundColor = preset.cgColor
            btn.layer?.cornerRadius = 8
            btn.tag = idx
            btn.toolTip = preset.name
            btn.target = self
            btn.action = #selector(onSelectColor(_:))
            btn.widthAnchor.constraint(equalToConstant: 16).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 16).isActive = true
            colorButtons.append(btn)
            row.addArrangedSubview(btn)
        }

        row.addArrangedSubview(makeSeparator())

        // 3. 线宽（细/中/粗）
        let widths: [(String, CGFloat)] = [("细", 2.0), ("中", 4.0), ("粗", 7.5)]
        for (idx, item) in widths.enumerated() {
            let btn = NSButton(title: item.0, target: self, action: #selector(onSelectWidth(_:)))
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.tag = idx
            widthButtons.append(btn)
            row.addArrangedSubview(btn)
        }

        row.addArrangedSubview(makeSeparator())

        // 4. 操作按钮
        let undoBtn = NSButton(title: "撤销", target: self, action: #selector(onUndo))
        undoBtn.bezelStyle = .rounded
        undoBtn.controlSize = .small
        undoBtn.toolTip = "撤销上一条标注 (⌘Z)"
        self.undoButton = undoBtn
        row.addArrangedSubview(undoBtn)

        let saveBtn = NSButton(title: "保存", target: self, action: #selector(onSave))
        saveBtn.bezelStyle = .rounded
        saveBtn.controlSize = .small
        saveBtn.toolTip = "保存为 PNG (⌘S)"
        row.addArrangedSubview(saveBtn)

        let pinBtn = NSButton(title: "贴图", target: self, action: #selector(onPin))
        pinBtn.bezelStyle = .rounded
        pinBtn.controlSize = .small
        pinBtn.toolTip = "在桌面置顶贴图 (T)"
        row.addArrangedSubview(pinBtn)

        let shareBtn = NSButton(title: "发对端", target: self, action: #selector(onShare))
        shareBtn.bezelStyle = .rounded
        shareBtn.controlSize = .small
        shareBtn.isEnabled = canShareToPeer
        shareBtn.toolTip = canShareToPeer ? "发送给局域网对端并弹出贴图 (⌘Enter)" : "需先连接局域网对端设备"
        self.shareButton = shareBtn
        row.addArrangedSubview(shareBtn)

        let cancelBtn = NSButton(title: "取消", target: self, action: #selector(onCancel))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.controlSize = .small
        row.addArrangedSubview(cancelBtn)

        let copyBtn = NSButton(title: "完成复制 ✓", target: self, action: #selector(onCopy))
        copyBtn.bezelStyle = .rounded
        copyBtn.controlSize = .small
        copyBtn.contentTintColor = .controlAccentColor
        copyBtn.toolTip = "复制截图到剪贴板 (Enter)"
        row.addArrangedSubview(copyBtn)

        toolbarView.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: toolbarView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: toolbarView.trailingAnchor),
            row.topAnchor.constraint(equalTo: toolbarView.topAnchor),
            row.bottomAnchor.constraint(equalTo: toolbarView.bottomAnchor)
        ])

        addSubview(toolbarView)
        refreshToolbarState()
    }

    private func makeSeparator() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.25).cgColor
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return v
    }

    private func layoutToolbar(around sel: CGRect) {
        let fitting = toolbarView.fittingSize
        let margin: CGFloat = 8
        var x = sel.maxX - fitting.width
        x = max(margin, min(x, bounds.width - fitting.width - margin))

        var y = sel.minY - fitting.height - margin
        if y < margin {
            y = sel.maxY + margin
        }
        if y + fitting.height > bounds.height - margin {
            y = max(margin, sel.minY + margin)
        }

        toolbarView.frame = CGRect(x: x, y: y, width: fitting.width, height: fitting.height)
        toolbarView.isHidden = false
    }

    private func refreshToolbarState() {
        for (tool, btn) in toolButtons {
            btn.contentTintColor = (tool == activeTool) ? .controlAccentColor : .white
        }
        for (idx, btn) in colorButtons.enumerated() {
            let selected = AnnotationColorPreset.presets[idx] == activeColor
            btn.layer?.borderWidth = selected ? 2.5 : 1.0
            btn.layer?.borderColor = (selected ? NSColor.white : NSColor.black.withAlphaComponent(0.4)).cgColor
        }
        let widths: [CGFloat] = [2.0, 4.0, 7.5]
        for (idx, btn) in widthButtons.enumerated() {
            btn.contentTintColor = abs(widths[idx] - activeLineWidth) < 0.5 ? .controlAccentColor : .white
        }
        undoButton?.isEnabled = !annotations.isEmpty
    }

    @objc private func onSelectTool(_ sender: NSButton) {
        let tools: [AnnotationTool] = [.rect, .ellipse, .arrow, .pen, .mosaic, .text]
        guard sender.tag >= 0, sender.tag < tools.count else { return }
        let tapped = tools[sender.tag]
        activeTool = (activeTool == tapped) ? .select : tapped
        refreshToolbarState()
    }

    @objc private func onSelectColor(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < AnnotationColorPreset.presets.count else { return }
        activeColor = AnnotationColorPreset.presets[sender.tag]
        refreshToolbarState()
    }

    @objc private func onSelectWidth(_ sender: NSButton) {
        let widths: [CGFloat] = [2.0, 4.0, 7.5]
        guard sender.tag >= 0, sender.tag < widths.count else { return }
        activeLineWidth = widths[sender.tag]
        refreshToolbarState()
    }

    @objc private func onUndo() { undoLastAnnotation() }
    @objc private func onSave() { commitAction(.save) }
    @objc private func onPin() { commitAction(.pin) }
    @objc private func onShare() { commitAction(.shareToPeer) }
    @objc private func onCancel() { onFinish?(.cancelled) }
    @objc private func onCopy() { commitAction(.copy) }

    private func undoLastAnnotation() {
        guard !annotations.isEmpty else { return }
        annotations.removeLast()
        refreshToolbarState()
        needsDisplay = true
    }

    // MARK: - 文字批注输入

    private func beginTextInput(at point: CGPoint) {
        commitActiveTextField()
        let fontSize = max(14, activeLineWidth * 3.8)
        let field = NSTextField(frame: NSRect(x: point.x, y: point.y - 12, width: 220, height: 28))
        field.isBordered = true
        field.bezelStyle = .roundedBezel
        field.backgroundColor = NSColor.black.withAlphaComponent(0.7)
        field.textColor = activeColor.nsColor
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        field.placeholderString = "输入文字，回车确认"
        field.delegate = self
        addSubview(field)
        window?.makeFirstResponder(field)
        activeTextField = field
        activeTextPosition = CGPoint(x: point.x, y: point.y - 8)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(insertNewline(_:)) {
            commitActiveTextField()
            return true
        }
        if commandSelector == #selector(cancelOperation(_:)) {
            activeTextField?.removeFromSuperview()
            activeTextField = nil
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    private func commitActiveTextField() {
        guard let field = activeTextField else { return }
        let text = field.stringValue.trimmingCharacters(in: .newlines)
        let fontSize = field.font?.pointSize ?? 16
        field.removeFromSuperview()
        activeTextField = nil
        window?.makeFirstResponder(self)
        if !text.isEmpty {
            annotations.append(.text(content: text, position: activeTextPosition, color: activeColor, fontSize: fontSize))
            refreshToolbarState()
            needsDisplay = true
        }
    }

    // MARK: - 导出并回调结果

    private enum PendingAction {
        case copy, pin, shareToPeer, save
    }

    private func commitAction(_ action: PendingAction) {
        commitActiveTextField()
        guard let sel = selectionRect, sel.width >= 4, sel.height >= 4 else {
            return
        }
        guard let rendered = AnnotationRenderer.renderCroppedPNG(
            sourceCGImage: captured.cgImage,
            viewSize: bounds.size,
            selectionRect: sel,
            annotations: annotations
        ) else {
            return
        }

        switch action {
        case .copy:
            onFinish?(.copy(image: rendered.image, pngData: rendered.pngData))
        case .pin:
            let screenRect = NSRect(
                x: captured.screenFrame.origin.x + sel.origin.x,
                y: captured.screenFrame.origin.y + sel.origin.y,
                width: sel.width,
                height: sel.height
            )
            onFinish?(.pin(image: rendered.image, pngData: rendered.pngData, screenRect: screenRect))
        case .shareToPeer:
            onFinish?(.shareToPeer(image: rendered.image, pngData: rendered.pngData))
        case .save:
            onFinish?(.save(image: rendered.image, pngData: rendered.pngData))
        }
    }

    private func copyHoveredColorHex() {
        guard let hp = hoverPoint else { return }
        let scaleX = CGFloat(captured.cgImage.width) / bounds.width
        let scaleY = CGFloat(captured.cgImage.height) / bounds.height
        let pxX = Int((hp.x * scaleX).rounded())
        let pxY = Int(((bounds.height - hp.y) * scaleY).rounded())
        if let hex = sampledHexColor(atPixelX: pxX, pixelY: pxY) {
            onFinish?(.copiedColorHex(hex))
        }
    }

    // MARK: - 几何辅助

    private func updateDraftAnnotation(currentPoint: CGPoint) {
        switch activeTool {
        case .rect:
            draftAnnotation = .rect(origin: draftOrigin, end: currentPoint, color: activeColor, lineWidth: activeLineWidth)
        case .ellipse:
            draftAnnotation = .ellipse(origin: draftOrigin, end: currentPoint, color: activeColor, lineWidth: activeLineWidth)
        case .arrow:
            draftAnnotation = .arrow(start: draftOrigin, end: currentPoint, color: activeColor, lineWidth: activeLineWidth)
        case .pen:
            draftAnnotation = .pen(points: draftPoints, color: activeColor, lineWidth: activeLineWidth)
        case .mosaic:
            draftAnnotation = .mosaic(points: draftPoints, brushRadius: max(10, activeLineWidth * 3.0))
        case .select, .text:
            draftAnnotation = nil
        }
    }

    private func handleRects(for sel: CGRect) -> [CGRect] {
        let pts = [
            CGPoint(x: sel.minX, y: sel.maxY),
            CGPoint(x: sel.midX, y: sel.maxY),
            CGPoint(x: sel.maxX, y: sel.maxY),
            CGPoint(x: sel.maxX, y: sel.midY),
            CGPoint(x: sel.maxX, y: sel.minY),
            CGPoint(x: sel.midX, y: sel.minY),
            CGPoint(x: sel.minX, y: sel.minY),
            CGPoint(x: sel.minX, y: sel.midY)
        ]
        return pts.map { CGRect(x: $0.x - 4.5, y: $0.y - 4.5, width: 9, height: 9) }
    }

    private func hitTestHandle(at pt: CGPoint, selection: CGRect) -> Int? {
        for (idx, rect) in handleRects(for: selection).enumerated() {
            if rect.insetBy(dx: -4, dy: -4).contains(pt) {
                return idx
            }
        }
        return nil
    }

    private func resizedRect(_ sel: CGRect, handleIndex: Int, to pt: CGPoint) -> CGRect {
        var minX = sel.minX, maxX = sel.maxX, minY = sel.minY, maxY = sel.maxY
        switch handleIndex {
        case 0: minX = pt.x; maxY = pt.y
        case 1: maxY = pt.y
        case 2: maxX = pt.x; maxY = pt.y
        case 3: maxX = pt.x
        case 4: maxX = pt.x; minY = pt.y
        case 5: minY = pt.y
        case 6: minX = pt.x; minY = pt.y
        case 7: minX = pt.x
        default: break
        }
        return CGRect(x: min(minX, maxX), y: min(minY, maxY), width: max(8, abs(maxX - minX)), height: max(8, abs(maxY - minY)))
    }

    private func clampToBounds(_ pt: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, pt.x), bounds.width), y: min(max(0, pt.y), bounds.height))
    }

    private func sampledHexColor(atPixelX x: Int, pixelY y: Int) -> String? {
        let img = captured.cgImage
        let cx = min(max(0, x), img.width - 1)
        let cy = min(max(0, y), img.height - 1)
        guard let data = img.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return nil }
        let bpp = img.bitsPerPixel / 8
        let offset = cy * img.bytesPerRow + cx * bpp
        guard bpp >= 4, offset + 4 <= CFDataGetLength(data) else { return nil }
        let isLittle = img.bitmapInfo.contains(.byteOrder32Little)
        let r = isLittle ? ptr[offset + 2] : ptr[offset]
        let g = ptr[offset + 1]
        let b = isLittle ? ptr[offset] : ptr[offset + 2]
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
