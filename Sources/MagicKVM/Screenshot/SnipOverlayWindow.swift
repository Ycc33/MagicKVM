import AppKit
import CoreGraphics
import Foundation
import MagicKVMCore

public enum SnipActionResult {
    case copy(image: NSImage, pngData: Data)
    case pin(image: NSImage, pngData: Data, screenRect: NSRect)
    case shareToPeer(image: NSImage, pngData: Data)
    case save(image: NSImage, pngData: Data)
    case copiedColorHex(String)
    case cancelled
}

/// 全屏冻屏框选与标注覆盖面板（.nonactivatingPanel 确保结束截图绝不唤起后台主窗口，GPU 静态底图 + .none 动画彻底消除闪屏抖动）
@MainActor
public final class SnipOverlayWindow: NSPanel {
    private let captured: CapturedScreen
    private let backdropView: NSView
    private let canvasView: SnipCanvasView
    private var completion: ((SnipActionResult) -> Void)?

    public init(captured: CapturedScreen, canShareToPeer: Bool, onComplete: @escaping (SnipActionResult) -> Void) {
        self.captured = captured
        self.completion = onComplete

        let localBounds = NSRect(origin: .zero, size: captured.screenFrame.size)
        let rootView = NSView(frame: localBounds)
        rootView.wantsLayer = true

        let backdrop = NSView(frame: localBounds)
        backdrop.wantsLayer = true
        backdrop.layer = CALayer()
        backdrop.layer?.contents = captured.cgImage
        backdrop.layer?.contentsScale = captured.backingScaleFactor
        backdrop.layer?.contentsGravity = .resize
        backdrop.layer?.magnificationFilter = .nearest
        backdrop.layer?.minificationFilter = .nearest
        backdrop.layer?.isOpaque = true
        backdrop.autoresizingMask = [.width, .height]
        self.backdropView = backdrop

        let canvas = SnipCanvasView(captured: captured, canShareToPeer: canShareToPeer)
        canvas.frame = localBounds
        canvas.autoresizingMask = [.width, .height]
        self.canvasView = canvas

        rootView.addSubview(backdrop)
        rootView.addSubview(canvas)

        super.init(
            contentRect: captured.screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = false
        animationBehavior = .none
        becomesKeyOnlyIfNeeded = false
        isOpaque = false
        backgroundColor = .clear
        level = .screenSaver
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false

        contentView = rootView
        canvasView.onFinish = { [weak self] result in
            guard let self else { return }
            let cb = self.completion
            self.completion = nil
            self.orderOut(nil)
            cb?(result)
        }
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public override func sendEvent(_ event: NSEvent) {
        // 输入文字或处于文字工具时，拦截全局滚轮事件优先调节字号，避免被 NSTextField / NSTextView 吞掉
        if event.type == .scrollWheel, canvasView.handleScrollWheelIfNeeded(event) {
            return
        }
        super.sendEvent(event)
    }

    public func present() {
        setFrame(captured.screenFrame, display: true)
        contentView?.layoutSubtreeIfNeeded()
        display()
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(canvasView)
    }
}

private enum DragMode {
    case none
    case creatingSelection(anchor: CGPoint)
    case movingSelection(lastPoint: CGPoint)
    case resizingHandle(index: Int) // 0..7 顺时针：TL, T, TR, R, BR, B, BL, L
    case drawingAnnotation
    case erasing
}

private extension RGBAColor {
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
    var cgColor: CGColor {
        nsColor.cgColor
    }
}

/// 带悬停亮底、显式浅/深色自适应与禁用态清晰渲染的紧凑图标按钮
private final class SnipToolbarIconButton: NSButton {
    var isActiveTool: Bool = false {
        didSet { updateVisualState() }
    }
    var isPrimaryAction: Bool = false {
        didSet { updateVisualState() }
    }
    private var isHovered: Bool = false {
        didSet { updateVisualState() }
    }
    private var isDarkPalette: Bool = true
    private var symbolSpec: (name: String, pointSize: CGFloat, weight: NSFont.Weight, description: String?)?
    private var textBadgeSpec: (title: String, fontSize: CGFloat, weight: NSFont.Weight)?
    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        imagePosition = .imageOnly
        setButtonType(.momentaryChange)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        imageScaling = .scaleProportionallyDown
        if let btnCell = cell as? NSButtonCell {
            // 禁用原生禁用态二次调暗，改为使用调色板指定的精确禁用色，避免深色模式下糊成暗灰
            btnCell.imageDimsWhenDisabled = false
            btnCell.highlightsBy = []
        }
        refreshAppearance(isDark: Self.detectDarkAppearance(self))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearance(isDark: Self.detectDarkAppearance(self))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance(isDark: Self.detectDarkAppearance(self))
    }

    func refreshAppearance(isDark: Bool) {
        isDarkPalette = isDark
        updateVisualState()
    }

    func setSymbol(
        _ name: String,
        pointSize: CGFloat = 13.5,
        weight: NSFont.Weight = .medium,
        accessibilityDescription: String? = nil
    ) {
        symbolSpec = (name, pointSize, weight, accessibilityDescription)
        textBadgeSpec = nil
        updateVisualState()
    }

    func setTextBadge(
        _ text: String,
        fontSize: CGFloat = 12,
        weight: NSFont.Weight = .semibold
    ) {
        textBadgeSpec = (text, fontSize, weight)
        symbolSpec = nil
        updateVisualState()
    }

    private static func detectDarkAppearance(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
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
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    private func updateVisualState() {
        let palette = SnipToolbarPalette.palette(isDark: isDarkPalette)
        let bgColor: NSColor
        let iconColor: NSColor

        if isActiveTool {
            bgColor = palette.buttonActiveBg.nsColor
            iconColor = palette.iconActive.nsColor
        } else if isPrimaryAction && isEnabled {
            bgColor = isHovered ? palette.buttonPrimaryHoverBg.nsColor : palette.buttonPrimaryBg.nsColor
            iconColor = palette.iconPrimaryAction.nsColor
        } else if !isEnabled {
            bgColor = .clear
            iconColor = palette.iconDisabled.nsColor
        } else if isHovered {
            bgColor = palette.buttonHoverBg.nsColor
            iconColor = palette.iconHover.nsColor
        } else {
            bgColor = .clear
            iconColor = palette.iconNormal.nsColor
        }

        layer?.backgroundColor = bgColor.cgColor
        contentTintColor = nil

        if let sym = symbolSpec {
            let config = NSImage.SymbolConfiguration(pointSize: sym.pointSize, weight: sym.weight)
                .applying(NSImage.SymbolConfiguration(paletteColors: [iconColor]))
            if let rendered = NSImage(systemSymbolName: sym.name, accessibilityDescription: sym.description)?
                .withSymbolConfiguration(config) {
                rendered.isTemplate = false
                self.image = rendered
            }
        } else if let badge = textBadgeSpec {
            let imgSize = NSSize(width: 30, height: 18)
            let img = NSImage(size: imgSize, flipped: false) { rect in
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: badge.fontSize, weight: badge.weight),
                    .foregroundColor: iconColor
                ]
                let attr = NSAttributedString(string: badge.title, attributes: attrs)
                let sz = attr.size()
                let drawPt = NSPoint(
                    x: ((rect.width - sz.width) * 0.5).rounded(),
                    y: ((rect.height - sz.height) * 0.5).rounded()
                )
                attr.draw(at: drawPt)
                return true
            }
            img.isTemplate = false
            self.image = img
        }
    }

    override var isEnabled: Bool {
        didSet { updateVisualState() }
    }
}

private final class SnipCanvasView: NSView, NSTextFieldDelegate {
    var onFinish: ((SnipActionResult) -> Void)?

    private let captured: CapturedScreen
    private let canShareToPeer: Bool
    private var trackingArea: NSTrackingArea?

    // 一次性缓存像素数据与样式属性，避免每帧放大镜取色拷贝整屏图像与重建字体对象
    private let cachedPixelData: CFData?
    private let cachedPixelPtr: UnsafePointer<UInt8>?
    private let cachedPixelLength: Int
    private let cachedBytesPerRow: Int
    private let cachedBytesPerPixel: Int
    private let cachedIsLittleEndian: Bool

    private static let sizeBadgeAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.white
    ]

    private static let magnifierTextAttributes: [NSAttributedString.Key: Any] = {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        return [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: para
        ]
    }()

    // 选区与标注历史状态
    private var selectionRect: CGRect?
    private var dragMode: DragMode = .none
    private var annotations: [AnnotationItem] = []
    private var undoHistory: [[AnnotationItem]] = []
    private var redoHistory: [[AnnotationItem]] = []
    private var draftAnnotation: AnnotationItem?
    private var draftOrigin: CGPoint = .zero
    private var draftPoints: [CGPoint] = []
    private var erasedDuringCurrentStroke = false

    // 当前选中的工具、形状变体、颜色与线宽
    private var activeTool: AnnotationTool = .select
    private var lastShapeTool: AnnotationTool = .rect
    private var activeShapeFilled: Bool = false
    private var activeArrowHasHead: Bool = true
    private var activeColor: AnnotationColorPreset = AnnotationColorPreset.presets[0]
    private var activeLineWidth: CGFloat = 4.0
    private var activeTextFontSize: CGFloat = 18.0
    private var pendingScrollDeltaY: CGFloat = 0
    private var lastDraftRawPoint: CGPoint = .zero

    // 光标放大镜位置与智能窗口自动捕获状态
    private var hoverPoint: CGPoint?
    private var hoveredWindow: DetectedWindowRect?
    private var pendingWindowCandidate: CGRect?
    private var pendingClickAnchor: CGPoint = .zero
    private var activeTextField: NSTextField?
    private var activeTextPosition: CGPoint = .zero
    private var activeTextClickPoint: CGPoint = .zero

    // 主图标栏 + 二级属性栏
    private let toolbarContainer = NSView()
    private let secondaryContainer = NSView()

    private var shapeBtn: SnipToolbarIconButton?
    private var toolButtons: [AnnotationTool: SnipToolbarIconButton] = [:]
    private var undoButton: SnipToolbarIconButton?
    private var redoButton: SnipToolbarIconButton?
    private var shareButton: SnipToolbarIconButton?

    private var shapeModeButtons: [SnipToolbarIconButton] = []
    private var shapeDividerView: NSView?
    private var arrowModeButtons: [SnipToolbarIconButton] = []
    private var arrowDividerView: NSView?
    private var textSizeLabel: NSTextField?
    private var textSizeDividerView: NSView?
    private var colorButtons: [NSButton] = []
    private var widthButtons: [SnipToolbarIconButton] = []
    private var separatorViews: [NSView] = []
    private var allToolbarButtons: [SnipToolbarIconButton] = []

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    init(captured: CapturedScreen, canShareToPeer: Bool) {
        self.captured = captured
        self.canShareToPeer = canShareToPeer
        let img = captured.cgImage
        let data = img.dataProvider?.data
        self.cachedPixelData = data
        self.cachedPixelPtr = data.flatMap { CFDataGetBytePtr($0) }
        self.cachedPixelLength = data.map { CFDataGetLength($0) } ?? 0
        self.cachedBytesPerRow = img.bytesPerRow
        self.cachedBytesPerPixel = img.bitsPerPixel / 8
        self.cachedIsLittleEndian = img.bitmapInfo.contains(.byteOrder32Little)

        let mouseLoc = NSEvent.mouseLocation
        let initialPt = CGPoint(
            x: mouseLoc.x - captured.screenFrame.origin.x,
            y: mouseLoc.y - captured.screenFrame.origin.y
        )
        if CGRect(origin: .zero, size: captured.screenFrame.size).contains(initialPt) {
            self.hoverPoint = initialPt
        }
        super.init(frame: NSRect(origin: .zero, size: captured.screenFrame.size))
        if let hp = self.hoverPoint {
            self.hoveredWindow = hitWindow(at: hp)
        }
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        setupToolbars()
    }

    private func hitWindow(at point: CGPoint) -> DetectedWindowRect? {
        guard bounds.contains(point) else { return nil }
        if let matched = captured.detectedWindows.first(where: { $0.rect.contains(point) }) {
            return matched
        }
        return DetectedWindowRect(rect: bounds, ownerName: "全屏桌面", title: "")
    }

    override var isOpaque: Bool { false }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.contentsScale = window?.backingScaleFactor ?? captured.backingScaleFactor
        applyToolbarAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyToolbarAppearance()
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
        let shift = event.modifierFlags.contains(.shift)
        let opt = event.modifierFlags.contains(.option)

        switch event.keyCode {
        case 53: // Esc
            onFinish?(.cancelled)
        case 36, 76: // Enter / Return
            if cmd {
                commitAction(.shareToPeer)
            } else {
                commitAction(.copy)
            }
        case 17, 99: // T 或 F3 贴图
            commitAction(.pin)
        case 6 where cmd && shift: // Cmd+Shift+Z 重做
            redoLastAnnotation()
        case 6 where cmd: // Cmd+Z 撤销
            undoLastAnnotation()
        case 16 where cmd: // Cmd+Y 重做
            redoLastAnnotation()
        case 8 where cmd: // Cmd+C 复制
            commitAction(.copy)
        case 8 where !cmd: // C 取色复制
            copyHoveredColorHex()
        case 1 where cmd: // Cmd+S 保存
            commitAction(.save)
        case 123, 124, 125, 126: // 方向键精确微调选区
            nudgeSelection(keyCode: event.keyCode, step: shift ? 10.0 : 1.0, resize: opt)
        default:
            super.keyDown(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if case .drawingAnnotation = dragMode {
            updateDraftAnnotation(
                currentPoint: lastDraftRawPoint,
                shiftPressed: event.modifierFlags.contains(.shift)
            )
            needsDisplay = true
        }
        super.flagsChanged(with: event)
    }

    private func nudgeSelection(keyCode: UInt16, step: CGFloat, resize: Bool) {
        guard var sel = selectionRect else { return }
        let dx: CGFloat = keyCode == 123 ? -step : (keyCode == 124 ? step : 0)
        let dy: CGFloat = keyCode == 125 ? -step : (keyCode == 126 ? step : 0)
        if resize {
            sel.size.width = max(8, min(bounds.width - sel.origin.x, sel.size.width + dx))
            sel.size.height = max(8, min(bounds.height - sel.origin.y, sel.size.height + dy))
        } else {
            sel.origin.x = min(max(0, sel.origin.x + dx), bounds.width - sel.width)
            sel.origin.y = min(max(0, sel.origin.y + dy), bounds.height - sel.height)
        }
        selectionRect = AnnotationRenderer.alignRectToPixelGrid(sel, scale: captured.backingScaleFactor)
        layoutToolbars(around: selectionRect!)
        needsDisplay = true
    }

    // MARK: - 鼠标交互

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        hoverPoint = pt
        if selectionRect == nil {
            hoveredWindow = hitWindow(at: pt)
        }
        updateCursorForHover()
        needsDisplay = true
    }

    private func updateCursorForHover() {
        guard let hp = hoverPoint else {
            NSCursor.crosshair.set()
            return
        }
        if !toolbarContainer.isHidden && toolbarContainer.frame.contains(hp) {
            NSCursor.arrow.set()
            return
        }
        if !secondaryContainer.isHidden && secondaryContainer.frame.contains(hp) {
            NSCursor.arrow.set()
            return
        }
        if let sel = selectionRect {
            if let handleIdx = hitTestHandle(at: hp, selection: sel) {
                switch handleIdx {
                case 1, 5: NSCursor.resizeUpDown.set()
                case 3, 7: NSCursor.resizeLeftRight.set()
                default: NSCursor.crosshair.set()
                }
                return
            }
            if activeTool == .select && sel.contains(hp) {
                NSCursor.openHand.set()
                return
            }
        }
        NSCursor.crosshair.set()
    }

    override func rightMouseDown(with event: NSEvent) {
        if activeTextField != nil {
            activeTextField?.removeFromSuperview()
            activeTextField = nil
            window?.makeFirstResponder(self)
            return
        }
        // 右键逐级返回：标注工具 -> 清除当前选区恢复自动窗口捕获 -> 取消退出截图
        if activeTool != .select {
            activeTool = .select
            refreshToolbarState()
            if let sel = selectionRect {
                layoutToolbars(around: sel)
            }
            updateCursorForHover()
            needsDisplay = true
        } else if selectionRect != nil {
            selectionRect = nil
            annotations.removeAll()
            undoHistory.removeAll()
            redoHistory.removeAll()
            draftAnnotation = nil
            pendingWindowCandidate = nil
            hideToolbars()
            hoveredWindow = hoverPoint.flatMap { hitWindow(at: $0) }
            updateCursorForHover()
            needsDisplay = true
        } else {
            onFinish?(.cancelled)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let rawPt = convert(event.locationInWindow, from: nil)
        let pt = alignPoint(rawPt)
        hoverPoint = pt

        if activeTextField != nil {
            commitActiveTextField()
        }

        if event.clickCount == 2, let sel = selectionRect, sel.contains(pt), activeTool == .select {
            commitAction(.copy)
            return
        }

        guard let sel = selectionRect else {
            hideToolbars()
            pendingWindowCandidate = hitWindow(at: rawPt)?.rect
            pendingClickAnchor = rawPt
            dragMode = .creatingSelection(anchor: pt)
            needsDisplay = true
            return
        }

        if let handleIdx = hitTestHandle(at: rawPt, selection: sel) {
            hideToolbars()
            pendingWindowCandidate = nil
            dragMode = .resizingHandle(index: handleIdx)
            return
        }

        if !sel.contains(rawPt) && annotations.isEmpty && activeTool == .select {
            hideToolbars()
            selectionRect = nil
            pendingWindowCandidate = hitWindow(at: rawPt)?.rect
            pendingClickAnchor = rawPt
            dragMode = .creatingSelection(anchor: pt)
            needsDisplay = true
            return
        }

        guard sel.contains(rawPt) else { return }

        if activeTool == .select {
            hideToolbars()
            dragMode = .movingSelection(lastPoint: pt)
            NSCursor.closedHand.set()
            return
        }

        if activeTool == .eraser {
            dragMode = .erasing
            erasedDuringCurrentStroke = false
            eraseAnnotations(at: rawPt)
            return
        }

        if activeTool == .text {
            beginTextInput(at: rawPt)
            return
        }

        dragMode = .drawingAnnotation
        draftOrigin = pt
        lastDraftRawPoint = pt
        draftPoints = [pt]
        updateDraftAnnotation(currentPoint: pt, shiftPressed: event.modifierFlags.contains(.shift))
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let rawPt = clampToBounds(convert(event.locationInWindow, from: nil))
        let pt = alignPoint(rawPt)
        hoverPoint = pt
        let shiftPressed = event.modifierFlags.contains(.shift)

        switch dragMode {
        case .none:
            break
        case .creatingSelection(let anchor):
            if pendingWindowCandidate != nil {
                if hypot(rawPt.x - pendingClickAnchor.x, rawPt.y - pendingClickAnchor.y) < 4.0 {
                    return
                }
                pendingWindowCandidate = nil
            }
            let rawSel = AnnotationRenderer.normalizedRect(from: anchor, to: pt)
            selectionRect = AnnotationRenderer.alignRectToPixelGrid(rawSel, scale: captured.backingScaleFactor)
            needsDisplay = true
        case .movingSelection(let last):
            guard var sel = selectionRect else { return }
            let dx = pt.x - last.x
            let dy = pt.y - last.y
            sel.origin.x = min(max(0, sel.origin.x + dx), bounds.width - sel.width)
            sel.origin.y = min(max(0, sel.origin.y + dy), bounds.height - sel.height)
            selectionRect = AnnotationRenderer.alignRectToPixelGrid(sel, scale: captured.backingScaleFactor)
            dragMode = .movingSelection(lastPoint: pt)
            needsDisplay = true
        case .resizingHandle(let idx):
            guard let sel = selectionRect else { return }
            let rawResized = resizedRect(sel, handleIndex: idx, to: pt)
            selectionRect = AnnotationRenderer.alignRectToPixelGrid(rawResized, scale: captured.backingScaleFactor)
            needsDisplay = true
        case .drawingAnnotation:
            lastDraftRawPoint = pt
            draftPoints.append(pt)
            updateDraftAnnotation(currentPoint: pt, shiftPressed: shiftPressed)
            needsDisplay = true
        case .erasing:
            eraseAnnotations(at: rawPt)
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch dragMode {
        case .creatingSelection:
            if let cand = pendingWindowCandidate {
                pendingWindowCandidate = nil
                let aligned = AnnotationRenderer.alignRectToPixelGrid(cand, scale: captured.backingScaleFactor)
                if aligned.width >= 6, aligned.height >= 6 {
                    selectionRect = aligned
                    hoveredWindow = nil
                    layoutToolbars(around: aligned)
                }
            } else if let sel = selectionRect, sel.width >= 6, sel.height >= 6 {
                layoutToolbars(around: sel)
            } else {
                selectionRect = nil
                hideToolbars()
            }
        case .movingSelection, .resizingHandle:
            if let sel = selectionRect, sel.width >= 6, sel.height >= 6 {
                layoutToolbars(around: sel)
            } else {
                selectionRect = nil
                hideToolbars()
            }
        case .drawingAnnotation:
            if let item = draftAnnotation {
                pushAnnotationMutation {
                    annotations.append(item)
                }
                draftAnnotation = nil
                refreshToolbarState()
            }
        case .erasing:
            erasedDuringCurrentStroke = false
        case .none:
            break
        }
        dragMode = .none
        updateCursorForHover()
        needsDisplay = true
    }

    private func eraseAnnotations(at point: CGPoint) {
        guard let hitIdx = annotations.lastIndex(where: { AnnotationRenderer.hitTest($0, point: point) }) else {
            return
        }
        if !erasedDuringCurrentStroke {
            undoHistory.append(annotations)
            redoHistory.removeAll()
            erasedDuringCurrentStroke = true
        }
        annotations.remove(at: hitIdx)
        refreshToolbarState()
        needsDisplay = true
    }

    private func pushAnnotationMutation(_ mutate: () -> Void) {
        undoHistory.append(annotations)
        redoHistory.removeAll()
        mutate()
    }

    // MARK: - 绘制画面（静态冻结图由底层 GPU CALayer 承载，此处仅重绘透明遮罩、选区、标注与放大镜）

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. 暗色遮罩（选区或悬停自动捕获窗口内部保持完全透明，直接透出底层 GPU 1:1 冻结画面）
        let punchRect: CGRect? = {
            if let sel = selectionRect, sel.width > 0, sel.height > 0 {
                return sel
            }
            if let hw = hoveredWindow, hw.rect.width > 0, hw.rect.height > 0 {
                return hw.rect
            }
            return nil
        }()

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.48).cgColor)
        if let hole = punchRect {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(hole)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        guard let sel = selectionRect, sel.width > 0, sel.height > 0 else {
            if let hw = hoveredWindow, hw.rect.width > 0, hw.rect.height > 0 {
                let snipBlue = NSColor(srgbRed: 0.125, green: 0.502, blue: 0.969, alpha: 1.0).cgColor
                ctx.saveGState()
                ctx.setStrokeColor(snipBlue)
                ctx.setLineWidth(2.0)
                ctx.stroke(hw.rect)
                ctx.restoreGState()
                let ptW = Int(hw.rect.width.rounded())
                let ptH = Int(hw.rect.height.rounded())
                drawSizeBadge(text: "\(hw.ownerName) · \(ptW) × \(ptH) pt", near: hw.rect, in: ctx)
            }
            if let hp = hoverPoint {
                drawCrosshair(at: hp, in: ctx)
                drawMagnifier(at: hp, in: ctx)
            }
            return
        }

        // 3. 选区内绘制所有标注与当前草稿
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

        // 4. Snipaste 同款亮蓝选区边框（#2080F7）与 8 个蓝底白圈圆形手柄
        let snipBlue = NSColor(srgbRed: 0.125, green: 0.502, blue: 0.969, alpha: 1.0).cgColor
        ctx.saveGState()
        ctx.setStrokeColor(snipBlue)
        ctx.setLineWidth(1.5)
        ctx.stroke(sel)

        for handleRect in handleRects(for: sel) {
            ctx.setFillColor(snipBlue)
            ctx.fillEllipse(in: handleRect)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: handleRect)
        }
        ctx.restoreGState()

        // 5. Snipaste 同款左上角尺寸胶囊（W × H pt）
        let ptW = Int(sel.width.rounded())
        let ptH = Int(sel.height.rounded())
        drawSizeBadge(text: "\(ptW) × \(ptH) pt", near: sel, in: ctx)

        if case .creatingSelection = dragMode, let hp = hoverPoint {
            drawMagnifier(at: hp, in: ctx)
        } else if case .resizingHandle = dragMode, let hp = hoverPoint {
            drawMagnifier(at: hp, in: ctx)
        }
    }

    private func drawCrosshair(at pt: CGPoint, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(NSColor(srgbRed: 0.125, green: 0.502, blue: 0.969, alpha: 0.72).cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: 0, y: pt.y))
        ctx.addLine(to: CGPoint(x: bounds.width, y: pt.y))
        ctx.move(to: CGPoint(x: pt.x, y: 0))
        ctx.addLine(to: CGPoint(x: pt.x, y: bounds.height))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawSizeBadge(text: String, near sel: CGRect, in ctx: CGContext) {
        let attrStr = NSAttributedString(string: text, attributes: Self.sizeBadgeAttributes)
        let textSize = attrStr.size()
        let badgeSize = CGSize(width: textSize.width + 16, height: 24)
        let badgeY = sel.maxY + 6 + badgeSize.height <= bounds.height ? sel.maxY + 6 : sel.maxY - badgeSize.height - 6
        let badgeOrigin = CGPoint(x: min(sel.minX, bounds.width - badgeSize.width - 8), y: max(6, badgeY))
        let badgeRect = CGRect(origin: badgeOrigin, size: badgeSize)

        let path = CGPath(roundedRect: badgeRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setFillColor(NSColor(white: 0.12, alpha: 0.90).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.26).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(path)
        ctx.strokePath()

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        attrStr.draw(at: CGPoint(x: badgeRect.minX + 8, y: badgeRect.minY + 4))
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawMagnifier(at pt: CGPoint, in ctx: CGContext) {
        let magSize: CGFloat = 120
        let infoHeight: CGFloat = 44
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
        let bgPath = CGPath(roundedRect: boxRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.setFillColor(NSColor(white: 0.11, alpha: 0.94).cgColor)
        ctx.addPath(bgPath)
        ctx.fillPath()

        let scaleX = CGFloat(captured.cgImage.width) / bounds.width
        let scaleY = CGFloat(captured.cgImage.height) / bounds.height
        let pxX = Int((pt.x * scaleX).rounded())
        let pxY = Int(((bounds.height - pt.y) * scaleY).rounded())
        let patchRadius = 9
        let cropRect = CGRect(
            x: pxX - patchRadius,
            y: pxY - patchRadius,
            width: patchRadius * 2 + 1,
            height: patchRadius * 2 + 1
        )

        if let sub = captured.cgImage.cropping(to: cropRect) {
            ctx.saveGState()
            let imgPath = CGPath(roundedRect: imgRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            ctx.addPath(imgPath)
            ctx.clip()
            ctx.interpolationQuality = .none
            ctx.draw(sub, in: imgRect)

            let cell = magSize / CGFloat(patchRadius * 2 + 1)
            let centerBox = CGRect(
                x: imgRect.midX - cell * 0.5,
                y: imgRect.midY - cell * 0.5,
                width: cell,
                height: cell
            )
            ctx.setStrokeColor(NSColor(srgbRed: 0.125, green: 0.502, blue: 0.969, alpha: 1.0).cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(centerBox)
            ctx.restoreGState()
        }

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(bgPath)
        ctx.strokePath()

        let hex = sampledHexColor(atPixelX: pxX, pixelY: pxY) ?? "#000000"
        let text = "\(pxX), \(pxY)  \(hex)\n按 C 复制色值"
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSAttributedString(string: text, attributes: Self.magnifierTextAttributes).draw(in: CGRect(x: mx + 4, y: my + 6, width: magSize - 8, height: infoHeight - 10))
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }

    // MARK: - Snipaste 同款双层紧凑图标浮动栏

    private func setupToolbars() {
        setupPrimaryToolbar()
        setupSecondaryBar()
        applyToolbarAppearance()
        refreshToolbarState()
    }

    private func setupPrimaryToolbar() {
        toolbarContainer.wantsLayer = true
        toolbarContainer.layer?.cornerRadius = 8
        toolbarContainer.layer?.borderWidth = 1
        toolbarContainer.isHidden = true

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 2
        row.edgeInsets = NSEdgeInsets(top: 5, left: 7, bottom: 5, right: 7)
        row.translatesAutoresizingMaskIntoConstraints = false

        // 1. 形状按钮（点击选中矩形/椭圆，可点二级栏切换矩形/椭圆/实心）
        let shBtn = makeIconButton(symbol: "square.on.circle", tip: "图形标注（矩形 / 椭圆）", action: #selector(onTapShapeGroup))
        self.shapeBtn = shBtn
        row.addArrangedSubview(shBtn)

        let drawTools: [(AnnotationTool, String)] = [
            (.arrow, "箭头 / 直线（按住 Shift 锁定水平/垂直/45°）"),
            (.pen, "画笔（按住 Shift 画直线）"),
            (.highlighter, "荧光记号笔（按住 Shift 画直线）"),
            (.mosaic, "像素马赛克"),
            (.text, "文字"),
            (.eraser, "橡皮擦（点击或擦除已有标注）")
        ]
        for (idx, pair) in drawTools.enumerated() {
            let btn: SnipToolbarIconButton
            if pair.0 == .text {
                btn = makeTextTemplateButton(title: "文字", tip: "文字标注", action: #selector(onSelectDrawTool(_:)))
            } else {
                btn = makeIconButton(symbol: pair.0.symbolName, tip: pair.1, action: #selector(onSelectDrawTool(_:)))
            }
            btn.tag = idx
            toolButtons[pair.0] = btn
            row.addArrangedSubview(btn)
        }

        row.addArrangedSubview(makeSeparator())

        // 2. 撤销 / 重做
        let uBtn = makeIconButton(symbol: "arrow.uturn.backward", tip: "撤销 (⌘Z)", action: #selector(onUndo))
        self.undoButton = uBtn
        row.addArrangedSubview(uBtn)

        let rBtn = makeIconButton(symbol: "arrow.uturn.forward", tip: "重做 (⌘⇧Z / ⌘Y)", action: #selector(onRedo))
        self.redoButton = rBtn
        row.addArrangedSubview(rBtn)

        row.addArrangedSubview(makeSeparator())

        // 3. 取消 / 贴图 / 发对端 / 保存 / 完成复制
        row.addArrangedSubview(makeIconButton(symbol: "xmark", tip: "取消截图 (Esc)", action: #selector(onCancel)))
        row.addArrangedSubview(makeIconButton(symbol: "pin", tip: "贴到桌面置顶 (T / F3)", action: #selector(onPin)))

        let sBtn = makeIconButton(
            symbol: "paperplane",
            tip: canShareToPeer ? "发送到局域网对端屏幕 (⌘Enter)" : "发送到局域网对端（需先连接设备）",
            action: #selector(onShare)
        )
        sBtn.isEnabled = canShareToPeer
        self.shareButton = sBtn
        row.addArrangedSubview(sBtn)

        row.addArrangedSubview(makeIconButton(symbol: "square.and.arrow.down", tip: "保存为 PNG (⌘S)", action: #selector(onSave)))
        let copyBtn = makeIconButton(symbol: "doc.on.doc", tip: "复制到剪贴板并完成 (Enter / 双击)", action: #selector(onCopy))
        copyBtn.isPrimaryAction = true
        row.addArrangedSubview(copyBtn)

        toolbarContainer.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: toolbarContainer.trailingAnchor),
            row.topAnchor.constraint(equalTo: toolbarContainer.topAnchor),
            row.bottomAnchor.constraint(equalTo: toolbarContainer.bottomAnchor)
        ])
        addSubview(toolbarContainer)
    }

    private func setupSecondaryBar() {
        secondaryContainer.wantsLayer = true
        secondaryContainer.layer?.cornerRadius = 8
        secondaryContainer.layer?.borderWidth = 1
        secondaryContainer.isHidden = true

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        row.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false

        // 图形模式子开关（空心矩形 / 空心椭圆 / 实心矩形 / 实心椭圆）
        let shapeVariants: [(String, String, Int)] = [
            ("rectangle", "空心矩形", 0),
            ("circle", "空心椭圆", 1),
            ("rectangle.fill", "实心矩形", 2),
            ("circle.fill", "实心椭圆", 3)
        ]
        for (sym, tip, tag) in shapeVariants {
            let btn = makeIconButton(symbol: sym, tip: tip, action: #selector(onSelectShapeVariant(_:)), width: 24, height: 22)
            btn.tag = tag
            shapeModeButtons.append(btn)
            row.addArrangedSubview(btn)
        }
        let sDiv = makeSeparator()
        self.shapeDividerView = sDiv
        row.addArrangedSubview(sDiv)

        // 箭头 / 无箭头直线子开关
        let arrowVariants: [(String, String, Int)] = [
            ("arrow.up.right", "带箭头", 0),
            ("line.diagonal", "无箭头直线", 1)
        ]
        for (sym, tip, tag) in arrowVariants {
            let btn = makeIconButton(symbol: sym, tip: tip, action: #selector(onSelectArrowVariant(_:)), width: 24, height: 22)
            btn.tag = tag
            arrowModeButtons.append(btn)
            row.addArrangedSubview(btn)
        }
        let aDiv = makeSeparator()
        self.arrowDividerView = aDiv
        row.addArrangedSubview(aDiv)

        // 文字字号指示标签（仅选中文字工具时显示，提示滚轮实时缩放字号）
        let sizeBadge = NSTextField(labelWithString: "18 pt")
        sizeBadge.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        sizeBadge.alignment = .center
        sizeBadge.wantsLayer = true
        sizeBadge.layer?.cornerRadius = 4
        sizeBadge.toolTip = "滚动鼠标滚轮实时调节文字大小（12–96 pt）"
        sizeBadge.widthAnchor.constraint(equalToConstant: 46).isActive = true
        self.textSizeLabel = sizeBadge
        row.addArrangedSubview(sizeBadge)

        let tDiv = makeSeparator()
        self.textSizeDividerView = tDiv
        row.addArrangedSubview(tDiv)

        // 3 档粗细圆点
        let dotSizes: [(CGFloat, String)] = [(6, "细"), (10, "中"), (15, "粗")]
        for (idx, pair) in dotSizes.enumerated() {
            let btn = makeIconButton(symbol: "circle.fill", tip: "线宽：\(pair.1)", action: #selector(onSelectWidth(_:)), width: 24, height: 22)
            btn.setSymbol("circle.fill", pointSize: pair.0, weight: .regular, accessibilityDescription: pair.1)
            btn.tag = idx
            widthButtons.append(btn)
            row.addArrangedSubview(btn)
        }

        row.addArrangedSubview(makeSeparator())

        // 8 色调色盘
        for (idx, preset) in AnnotationColorPreset.presets.enumerated() {
            let btn = NSButton()
            btn.title = ""
            btn.isBordered = false
            btn.wantsLayer = true
            btn.layer?.backgroundColor = preset.cgColor
            btn.layer?.cornerRadius = 7
            btn.tag = idx
            btn.toolTip = preset.name
            btn.target = self
            btn.action = #selector(onSelectColor(_:))
            btn.widthAnchor.constraint(equalToConstant: 14).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 14).isActive = true
            colorButtons.append(btn)
            row.addArrangedSubview(btn)
        }

        secondaryContainer.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: secondaryContainer.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: secondaryContainer.trailingAnchor),
            row.topAnchor.constraint(equalTo: secondaryContainer.topAnchor),
            row.bottomAnchor.constraint(equalTo: secondaryContainer.bottomAnchor)
        ])
        addSubview(secondaryContainer)
    }

    private func makeIconButton(
        symbol: String,
        tip: String,
        action: Selector,
        width: CGFloat = 28,
        height: CGFloat = 26
    ) -> SnipToolbarIconButton {
        let btn = SnipToolbarIconButton(frame: NSRect(x: 0, y: 0, width: width, height: height))
        btn.setSymbol(symbol, pointSize: 13.5, weight: .medium, accessibilityDescription: tip)
        btn.toolTip = tip
        btn.target = self
        btn.action = action
        btn.widthAnchor.constraint(equalToConstant: width).isActive = true
        btn.heightAnchor.constraint(equalToConstant: height).isActive = true
        allToolbarButtons.append(btn)
        return btn
    }

    /// 按需使用精确前景色渲染文字徽章，确保浅色/深色模式下均清晰锐利
    private func makeTextTemplateButton(
        title: String,
        tip: String,
        action: Selector,
        width: CGFloat = 38,
        height: CGFloat = 26
    ) -> SnipToolbarIconButton {
        let btn = SnipToolbarIconButton(frame: NSRect(x: 0, y: 0, width: width, height: height))
        btn.setTextBadge(title, fontSize: 12, weight: .semibold)
        btn.toolTip = tip
        btn.target = self
        btn.action = action
        btn.widthAnchor.constraint(equalToConstant: width).isActive = true
        btn.heightAnchor.constraint(equalToConstant: height).isActive = true
        allToolbarButtons.append(btn)
        return btn
    }

    private func makeSeparator() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 16).isActive = true
        separatorViews.append(v)
        return v
    }

    private func applyToolbarAppearance() {
        let dark = isDarkAppearance
        let palette = SnipToolbarPalette.palette(isDark: dark)

        for container in [toolbarContainer, secondaryContainer] {
            container.layer?.backgroundColor = palette.barBackground.cgColor
            container.layer?.borderColor = palette.barBorder.cgColor
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 10
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.shadowColor = palette.shadowColor.nsColor
            container.shadow = shadow
        }

        for div in separatorViews {
            div.layer?.backgroundColor = palette.separator.cgColor
        }

        textSizeLabel?.textColor = palette.badgeText.nsColor
        textSizeLabel?.layer?.backgroundColor = palette.badgeBg.cgColor

        for btn in allToolbarButtons {
            btn.refreshAppearance(isDark: dark)
        }

        for (idx, btn) in colorButtons.enumerated() {
            let selected = AnnotationColorPreset.presets[idx] == activeColor
            btn.layer?.borderWidth = selected ? 2.0 : 1.0
            btn.layer?.borderColor = (selected ? palette.colorSwatchSelectedBorder : palette.colorSwatchBorder).cgColor
        }
    }

    private func hideToolbars() {
        toolbarContainer.isHidden = true
        secondaryContainer.isHidden = true
    }

    private var shouldShowSecondaryBar: Bool {
        switch activeTool {
        case .rect, .ellipse, .arrow, .pen, .highlighter, .mosaic, .text:
            return true
        case .select, .eraser:
            return false
        }
    }

    private func layoutToolbars(around sel: CGRect) {
        let mainSize = toolbarContainer.fittingSize
        let margin: CGFloat = 8
        let gap: CGFloat = 5
        var x = sel.maxX - mainSize.width
        x = max(margin, min(x, bounds.width - mainSize.width - margin))

        var y = sel.minY - mainSize.height - margin
        var placeAbove = false
        if y < margin {
            y = sel.maxY + margin
            placeAbove = true
        }
        if y + mainSize.height > bounds.height - margin {
            y = max(margin, sel.minY + margin)
            placeAbove = false
        }

        toolbarContainer.frame = CGRect(x: x, y: y, width: mainSize.width, height: mainSize.height)
        toolbarContainer.isHidden = false

        guard shouldShowSecondaryBar else {
            secondaryContainer.isHidden = true
            return
        }

        let secSize = secondaryContainer.fittingSize
        let secX = max(margin, min(x, bounds.width - secSize.width - margin))
        var secY = placeAbove ? (y + mainSize.height + gap) : (y - secSize.height - gap)
        if secY < margin {
            secY = y + mainSize.height + gap
        }
        if secY + secSize.height > bounds.height - margin {
            secY = y - secSize.height - gap
        }
        secondaryContainer.frame = CGRect(x: secX, y: secY, width: secSize.width, height: secSize.height)
        secondaryContainer.isHidden = false
    }

    private func refreshToolbarState() {
        let isShapeActive = (activeTool == .rect || activeTool == .ellipse)
        shapeBtn?.isActiveTool = isShapeActive
        let shapeSymbol = isShapeActive
            ? (activeShapeFilled ? (activeTool == .rect ? "rectangle.fill" : "circle.fill") : activeTool.symbolName)
            : "square.on.circle"
        shapeBtn?.setSymbol(shapeSymbol, pointSize: 13.5, weight: .medium, accessibilityDescription: "图形标注")

        for (tool, btn) in toolButtons {
            btn.isActiveTool = (tool == activeTool)
        }
        if let arrowBtn = toolButtons[.arrow] {
            let arrowSymbol = activeArrowHasHead ? "arrow.up.right" : "line.diagonal"
            let arrowTip = activeArrowHasHead
                ? "带箭头（可在下方切换无箭头直线，按住 Shift 锁定水平/垂直/45°）"
                : "无箭头直线（可在下方切换带箭头，按住 Shift 锁定水平/垂直/45°）"
            arrowBtn.setSymbol(arrowSymbol, pointSize: 13.5, weight: .medium, accessibilityDescription: arrowTip)
            arrowBtn.toolTip = arrowTip
        }

        for (idx, btn) in shapeModeButtons.enumerated() {
            btn.isHidden = !isShapeActive
            let matchRect = (idx == 0 && activeTool == .rect && !activeShapeFilled)
            let matchEllipse = (idx == 1 && activeTool == .ellipse && !activeShapeFilled)
            let matchRectFill = (idx == 2 && activeTool == .rect && activeShapeFilled)
            let matchEllipseFill = (idx == 3 && activeTool == .ellipse && activeShapeFilled)
            btn.isActiveTool = matchRect || matchEllipse || matchRectFill || matchEllipseFill
        }
        shapeDividerView?.isHidden = !isShapeActive

        let isArrowActive = (activeTool == .arrow)
        for (idx, btn) in arrowModeButtons.enumerated() {
            btn.isHidden = !isArrowActive
            btn.isActiveTool = (idx == 0 ? activeArrowHasHead : !activeArrowHasHead)
        }
        arrowDividerView?.isHidden = !isArrowActive

        let isTextActive = (activeTool == .text)
        textSizeLabel?.isHidden = !isTextActive
        textSizeDividerView?.isHidden = !isTextActive
        textSizeLabel?.stringValue = "\(Int(activeTextFontSize.rounded())) pt"

        let palette = SnipToolbarPalette.palette(isDark: isDarkAppearance)
        for (idx, btn) in colorButtons.enumerated() {
            let selected = AnnotationColorPreset.presets[idx] == activeColor
            btn.layer?.borderWidth = selected ? 2.0 : 1.0
            btn.layer?.borderColor = (selected ? palette.colorSwatchSelectedBorder : palette.colorSwatchBorder).cgColor
        }

        let widths: [CGFloat] = [2.0, 4.0, 7.5]
        for (idx, btn) in widthButtons.enumerated() {
            btn.isActiveTool = abs(widths[idx] - activeLineWidth) < 0.5
        }

        undoButton?.isEnabled = !undoHistory.isEmpty
        redoButton?.isEnabled = !redoHistory.isEmpty
        applyToolbarAppearance()
    }

    @objc private func onTapShapeGroup() {
        if activeTool == .rect || activeTool == .ellipse {
            activeTool = .select
        } else {
            activeTool = lastShapeTool
        }
        refreshToolbarState()
        if let sel = selectionRect {
            layoutToolbars(around: sel)
        }
    }

    @objc private func onSelectShapeVariant(_ sender: NSButton) {
        switch sender.tag {
        case 0:
            activeTool = .rect
            lastShapeTool = .rect
            activeShapeFilled = false
        case 1:
            activeTool = .ellipse
            lastShapeTool = .ellipse
            activeShapeFilled = false
        case 2:
            activeTool = .rect
            lastShapeTool = .rect
            activeShapeFilled = true
        case 3:
            activeTool = .ellipse
            lastShapeTool = .ellipse
            activeShapeFilled = true
        default:
            break
        }
        refreshToolbarState()
        if let sel = selectionRect {
            layoutToolbars(around: sel)
        }
    }

    @objc private func onSelectArrowVariant(_ sender: NSButton) {
        activeTool = .arrow
        activeArrowHasHead = (sender.tag == 0)
        refreshToolbarState()
        if let sel = selectionRect {
            layoutToolbars(around: sel)
        }
    }

    @objc private func onSelectDrawTool(_ sender: NSButton) {
        let drawTools: [AnnotationTool] = [.arrow, .pen, .highlighter, .mosaic, .text, .eraser]
        guard sender.tag >= 0, sender.tag < drawTools.count else { return }
        let tapped = drawTools[sender.tag]
        activeTool = (activeTool == tapped) ? .select : tapped
        refreshToolbarState()
        if let sel = selectionRect {
            layoutToolbars(around: sel)
        }
    }

    @objc private func onSelectColor(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < AnnotationColorPreset.presets.count else { return }
        activeColor = AnnotationColorPreset.presets[sender.tag]
        if let field = activeTextField {
            field.textColor = activeColor.nsColor
            if let tv = window?.fieldEditor(false, for: field) as? NSTextView {
                tv.textColor = activeColor.nsColor
                tv.insertionPointColor = activeColor.nsColor
                var typing = tv.typingAttributes
                typing[.foregroundColor] = activeColor.nsColor
                tv.typingAttributes = typing
            }
        }
        refreshToolbarState()
    }

    @objc private func onSelectWidth(_ sender: NSButton) {
        let widths: [CGFloat] = [2.0, 4.0, 7.5]
        guard sender.tag >= 0, sender.tag < widths.count else { return }
        activeLineWidth = widths[sender.tag]
        if activeTool == .text || activeTextField != nil {
            let textPresets: [CGFloat] = [16.0, 22.0, 32.0]
            applyTextFontSize(textPresets[sender.tag])
            return
        }
        refreshToolbarState()
    }

    @objc private func onUndo() { undoLastAnnotation() }
    @objc private func onRedo() { redoLastAnnotation() }
    @objc private func onSave() { commitAction(.save) }
    @objc private func onPin() { commitAction(.pin) }
    @objc private func onShare() { commitAction(.shareToPeer) }
    @objc private func onCancel() { onFinish?(.cancelled) }
    @objc private func onCopy() { commitAction(.copy) }

    private func undoLastAnnotation() {
        guard let prev = undoHistory.popLast() else { return }
        redoHistory.append(annotations)
        annotations = prev
        refreshToolbarState()
        needsDisplay = true
    }

    private func redoLastAnnotation() {
        guard let next = redoHistory.popLast() else { return }
        undoHistory.append(annotations)
        annotations = next
        refreshToolbarState()
        needsDisplay = true
    }

    // MARK: - 文字批注输入与滚轮字号调节

    func handleScrollWheelIfNeeded(_ event: NSEvent) -> Bool {
        guard activeTool == .text || activeTextField != nil else {
            return false
        }
        var steps = 0
        if event.hasPreciseScrollingDeltas {
            pendingScrollDeltaY += event.scrollingDeltaY
            let threshold: CGFloat = 12.0
            while pendingScrollDeltaY >= threshold {
                steps += 1
                pendingScrollDeltaY -= threshold
            }
            while pendingScrollDeltaY <= -threshold {
                steps -= 1
                pendingScrollDeltaY += threshold
            }
        } else {
            let dy = event.scrollingDeltaY
            if dy > 0 {
                steps = max(1, Int(dy.rounded()))
            } else if dy < 0 {
                steps = min(-1, Int(dy.rounded()))
            }
        }
        if steps != 0 {
            let nextSize = ScreenshotGeometry.adjustedTextFontSize(current: activeTextFontSize, steps: steps)
            applyTextFontSize(nextSize)
        }
        return true
    }

    private func applyTextFontSize(_ newSize: CGFloat) {
        activeTextFontSize = newSize
        if let field = activeTextField {
            let font = NSFont.systemFont(ofSize: newSize, weight: .semibold)
            field.font = font
            if let tv = window?.fieldEditor(false, for: field) as? NSTextView {
                tv.font = font
                var typing = tv.typingAttributes
                typing[.font] = font
                typing[.foregroundColor] = activeColor.nsColor
                tv.typingAttributes = typing
            }
            updateActiveTextFieldFrame()
        }
        refreshToolbarState()
        if let sel = selectionRect {
            layoutToolbars(around: sel)
        }
    }

    private func updateActiveTextFieldFrame() {
        guard let field = activeTextField else { return }
        let fontSize = activeTextFontSize
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let sample = field.stringValue.isEmpty ? (field.placeholderString ?? "输入文字") : field.stringValue
        let textW = (sample as NSString).size(withAttributes: [.font: font]).width
        let h = max(30, ceil(fontSize * 1.45) + 10)
        let x = min(max(4, activeTextClickPoint.x), max(4, bounds.width - 140))
        let maxAvailW = max(140, bounds.width - x - 8)
        let w = min(maxAvailW, max(240, ceil(textW + fontSize * 1.6 + 36)))
        var y = activeTextClickPoint.y - h * 0.5
        y = min(max(4, y), max(4, bounds.height - h - 4))
        field.frame = NSRect(x: x, y: y, width: w, height: h)
        activeTextPosition = CGPoint(x: x + 4, y: y + 4)
    }

    private func beginTextInput(at point: CGPoint) {
        commitActiveTextField()
        activeTextClickPoint = point
        let font = NSFont.systemFont(ofSize: activeTextFontSize, weight: .semibold)
        let field = NSTextField(frame: NSRect(x: point.x, y: point.y - 16, width: 260, height: 32))
        field.appearance = NSAppearance(named: .darkAqua)
        field.isBordered = true
        field.bezelStyle = .roundedBezel
        field.backgroundColor = NSColor.black.withAlphaComponent(0.78)
        field.textColor = activeColor.nsColor
        field.font = font
        field.placeholderString = "输入文字（滚轮调字号，回车确认）"
        field.delegate = self
        addSubview(field)
        activeTextField = field
        updateActiveTextFieldFrame()
        window?.makeFirstResponder(field)
    }

    func controlTextDidChange(_ obj: Notification) {
        updateActiveTextFieldFrame()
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
        let fontSize = activeTextFontSize
        field.removeFromSuperview()
        activeTextField = nil
        window?.makeFirstResponder(self)
        if !text.isEmpty {
            pushAnnotationMutation {
                annotations.append(.text(content: text, position: activeTextPosition, color: activeColor, fontSize: fontSize))
            }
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

    private func alignPoint(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: AnnotationRenderer.alignToPixelGrid(pt.x, scale: captured.backingScaleFactor),
            y: AnnotationRenderer.alignToPixelGrid(pt.y, scale: captured.backingScaleFactor)
        )
    }

    private func updateDraftAnnotation(currentPoint: CGPoint, shiftPressed: Bool) {
        switch activeTool {
        case .rect:
            let endPt = shiftPressed
                ? alignPoint(ScreenshotGeometry.constrainSquareEnd(from: draftOrigin, to: currentPoint))
                : currentPoint
            draftAnnotation = .rect(
                origin: draftOrigin,
                end: endPt,
                color: activeColor,
                lineWidth: activeLineWidth,
                isFilled: activeShapeFilled
            )
        case .ellipse:
            let endPt = shiftPressed
                ? alignPoint(ScreenshotGeometry.constrainSquareEnd(from: draftOrigin, to: currentPoint))
                : currentPoint
            draftAnnotation = .ellipse(
                origin: draftOrigin,
                end: endPt,
                color: activeColor,
                lineWidth: activeLineWidth,
                isFilled: activeShapeFilled
            )
        case .arrow:
            let endPt = shiftPressed
                ? alignPoint(ScreenshotGeometry.snapLineEnd(from: draftOrigin, to: currentPoint))
                : currentPoint
            draftAnnotation = .arrow(
                start: draftOrigin,
                end: endPt,
                color: activeColor,
                lineWidth: activeLineWidth,
                hasArrowhead: activeArrowHasHead
            )
        case .pen:
            let pts: [CGPoint] = shiftPressed
                ? [draftOrigin, alignPoint(ScreenshotGeometry.snapLineEnd(from: draftOrigin, to: currentPoint))]
                : draftPoints
            draftAnnotation = .pen(points: pts, color: activeColor, lineWidth: activeLineWidth)
        case .highlighter:
            let pts: [CGPoint] = shiftPressed
                ? [draftOrigin, alignPoint(ScreenshotGeometry.snapLineEnd(from: draftOrigin, to: currentPoint))]
                : draftPoints
            draftAnnotation = .highlighter(points: pts, color: activeColor, lineWidth: activeLineWidth)
        case .mosaic:
            draftAnnotation = .mosaic(points: draftPoints, brushRadius: max(10, activeLineWidth * 3.0))
        case .select, .text, .eraser:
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
        guard let ptr = cachedPixelPtr, cachedBytesPerPixel >= 4 else { return nil }
        let img = captured.cgImage
        let cx = min(max(0, x), img.width - 1)
        let cy = min(max(0, y), img.height - 1)
        let offset = cy * cachedBytesPerRow + cx * cachedBytesPerPixel
        guard offset + 4 <= cachedPixelLength else { return nil }
        let r = cachedIsLittleEndian ? ptr[offset + 2] : ptr[offset]
        let g = ptr[offset + 1]
        let b = cachedIsLittleEndian ? ptr[offset] : ptr[offset + 2]
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
