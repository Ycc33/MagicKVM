import AppKit
import Foundation

@MainActor
public protocol PinnedScreenshotDelegate: AnyObject {
    func pinnedScreenshotDidRequestCopy(_ window: PinnedScreenshotWindow, image: NSImage, pngData: Data)
    func pinnedScreenshotDidRequestShare(_ window: PinnedScreenshotWindow, pngData: Data)
    func pinnedScreenshotDidRequestSave(_ window: PinnedScreenshotWindow, pngData: Data)
    func pinnedScreenshotDidClose(_ window: PinnedScreenshotWindow)
    func pinnedScreenshotDidRequestCloseAll(_ window: PinnedScreenshotWindow)
}

/// Snipaste 风格桌面悬浮置顶贴图窗（不激活应用主窗口，支持拖拽、滚轮 25%–300% 缩放、透明度与右键菜单）
@MainActor
public final class PinnedScreenshotWindow: NSPanel {
    public weak var pinDelegate: PinnedScreenshotDelegate?

    public let pngData: Data
    public let baseImageSize: NSSize
    private let image: NSImage
    private var zoomScale: CGFloat = 1.0
    private let contentViewBox: PinnedImageView

    public init(image: NSImage, pngData: Data, screenRect: NSRect, canShareToPeer: Bool) {
        self.image = image
        self.pngData = pngData
        self.baseImageSize = screenRect.size
        self.contentViewBox = PinnedImageView(image: image, canShareToPeer: canShareToPeer)

        super.init(
            contentRect: screenRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        isOpaque = false
        backgroundColor = .clear
        level = .floating
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false

        contentView = contentViewBox
        bindActions()
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    private func bindActions() {
        contentViewBox.onZoomDelta = { [weak self] delta in
            self?.applyZoom(delta: delta)
        }
        contentViewBox.onClose = { [weak self] in
            self?.closePin()
        }
        contentViewBox.onCloseAll = { [weak self] in
            guard let self else { return }
            self.pinDelegate?.pinnedScreenshotDidRequestCloseAll(self)
        }
        contentViewBox.onCopy = { [weak self] in
            guard let self else { return }
            self.pinDelegate?.pinnedScreenshotDidRequestCopy(self, image: self.image, pngData: self.pngData)
        }
        contentViewBox.onShare = { [weak self] in
            guard let self else { return }
            self.pinDelegate?.pinnedScreenshotDidRequestShare(self, pngData: self.pngData)
        }
        contentViewBox.onSave = { [weak self] in
            guard let self else { return }
            self.pinDelegate?.pinnedScreenshotDidRequestSave(self, pngData: self.pngData)
        }
        contentViewBox.onResetScale = { [weak self] in
            self?.setZoomScale(1.0)
        }
        contentViewBox.onSetOpacity = { [weak self] alpha in
            self?.alphaValue = alpha
        }
    }

    public func setShareEnabled(_ enabled: Bool) {
        contentViewBox.canShareToPeer = enabled
    }

    private func applyZoom(delta: CGFloat) {
        let factor: CGFloat = delta > 0 ? 1.08 : 0.92
        setZoomScale(zoomScale * factor)
    }

    private func setZoomScale(_ nextScale: CGFloat) {
        let clamped = min(max(nextScale, 0.25), 3.0)
        zoomScale = clamped
        contentViewBox.isAtNativeScale = abs(clamped - 1.0) < 0.001
        let oldFrame = frame
        let newSize = NSSize(
            width: max(40, (baseImageSize.width * clamped).rounded()),
            height: max(40, (baseImageSize.height * clamped).rounded())
        )
        let newOrigin = NSPoint(
            x: oldFrame.midX - newSize.width * 0.5,
            y: oldFrame.midY - newSize.height * 0.5
        )
        setFrame(NSRect(origin: newOrigin, size: newSize), display: true)
        contentViewBox.needsDisplay = true
    }

    public func closePin() {
        orderOut(nil)
        pinDelegate?.pinnedScreenshotDidClose(self)
    }
}

private final class PinnedImageView: NSView {
    var canShareToPeer: Bool
    var isAtNativeScale: Bool = true
    var onZoomDelta: ((CGFloat) -> Void)?
    var onClose: (() -> Void)?
    var onCloseAll: (() -> Void)?
    var onCopy: (() -> Void)?
    var onShare: (() -> Void)?
    var onSave: (() -> Void)?
    var onResetScale: (() -> Void)?
    var onSetOpacity: ((CGFloat) -> Void)?

    private let image: NSImage

    init(image: NSImage, canShareToPeer: Bool) {
        self.image = image
        self.canShareToPeer = canShareToPeer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.5
        layer?.borderColor = NSColor(srgbRed: 0.125, green: 0.502, blue: 0.969, alpha: 0.92).cgColor
        layer?.cornerRadius = 3
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.interpolationQuality = isAtNativeScale ? .none : .high
        }
        image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        if event.clickCount == 2 {
            onClose?()
            return
        }
        window?.performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        if abs(delta) > 0.1 {
            onZoomDelta?(delta)
        }
    }

    override func keyDown(with event: NSEvent) {
        let cmd = event.modifierFlags.contains(.command)
        if event.keyCode == 53 { // Esc
            onClose?()
        } else if event.keyCode == 8 && cmd { // Cmd+C
            onCopy?()
        } else if event.keyCode == 1 && cmd { // Cmd+S
            onSave?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "复制图片 (⌘C)", action: #selector(actCopy), keyEquivalent: "")
        let shareItem = NSMenuItem(title: "发送到对端设备贴图", action: #selector(actShare), keyEquivalent: "")
        shareItem.isEnabled = canShareToPeer
        menu.addItem(shareItem)
        menu.addItem(withTitle: "另存为 PNG… (⌘S)", action: #selector(actSave), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "还原 100% 大小", action: #selector(actResetScale), keyEquivalent: "")
        menu.addItem(withTitle: "透明度 100%", action: #selector(actAlpha100), keyEquivalent: "")
        menu.addItem(withTitle: "透明度 80%", action: #selector(actAlpha80), keyEquivalent: "")
        menu.addItem(withTitle: "透明度 50%", action: #selector(actAlpha50), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "关闭此贴图 (Esc / 双击)", action: #selector(actClose), keyEquivalent: "")
        menu.addItem(withTitle: "关闭全部贴图", action: #selector(actCloseAll), keyEquivalent: "")
        for item in menu.items {
            item.target = self
        }
        return menu
    }

    @objc private func actCopy() { onCopy?() }
    @objc private func actShare() { onShare?() }
    @objc private func actSave() { onSave?() }
    @objc private func actResetScale() { onResetScale?() }
    @objc private func actAlpha100() { onSetOpacity?(1.0) }
    @objc private func actAlpha80() { onSetOpacity?(0.8) }
    @objc private func actAlpha50() { onSetOpacity?(0.5) }
    @objc private func actClose() { onClose?() }
    @objc private func actCloseAll() { onCloseAll?() }
}
