import AppKit
import Combine
import MagicKVMCore
import SwiftUI

@main
struct MagicKVMMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = MagicKVMAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

@MainActor
final class MagicKVMAppDelegate: NSObject, NSApplicationDelegate {
    private let coordinator = AppCoordinator()
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var mainWindow: NSWindow?
    private var diagToggleMenuItem: NSMenuItem?
    private var cancellables: Set<AnyCancellable> = []
    private var localKeyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = iconImage
        }
        coordinator.excludedCaptureWindowNumbersProvider = { [weak self] in
            var ids = Set<Int>()
            if let num = self?.mainWindow?.windowNumber, num > 0 { ids.insert(num) }
            if let popNum = self?.popover?.contentViewController?.view.window?.windowNumber, popNum > 0 {
                ids.insert(popNum)
            }
            return ids
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.keyCode == 0 && flags == [.control, .option] {
                self.coordinator.beginScreenshotCapture()
                return nil
            }
            if self.coordinator.isCmdShiftAScreenshotEnabled && event.keyCode == 0 && flags == [.command, .shift] {
                self.coordinator.beginScreenshotCapture()
                return nil
            }
            if self.coordinator.isF1ScreenshotEnabled && event.keyCode == 122 && flags.isEmpty {
                self.coordinator.beginScreenshotCapture()
                return nil
            }
            return event
        }
        setupStatusBar()
        setupMainMenu()
        showMainWindow()
        bindStatusIcon()
        coordinator.startServices()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let mon = localKeyMonitor {
            NSEvent.removeMonitor(mon)
            localKeyMonitor = nil
        }
        coordinator.stopServices()
    }

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = StatusBarIconRenderer.image(state: .idle, role: .idle)
            button.imageScaling = .scaleNone
            button.action = #selector(togglePopover(_:))
            button.target = self
        }
        self.statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = NSHostingController(
            rootView: StatusMenuView(
                coordinator: coordinator,
                onOpenMainWindow: { [weak self] in
                    self?.popover?.performClose(nil)
                    self?.showMainWindow()
                },
                onDismissPopover: { [weak self] in
                    self?.popover?.performClose(nil)
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
        )
        self.popover = pop
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "打开主控制台",
            action: #selector(openConsoleFromMenu),
            keyEquivalent: "0"
        )
        appMenu.addItem(
            withTitle: "区域截图标注",
            action: #selector(triggerScreenshotFromMenu),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        let diagItem = appMenu.addItem(
            withTitle: "启用诊断日志",
            action: #selector(toggleDiagnosticLoggingFromMenu),
            keyEquivalent: ""
        )
        diagItem.state = coordinator.isDiagnosticLoggingEnabled ? .on : .off
        self.diagToggleMenuItem = diagItem
        appMenu.addItem(
            withTitle: "导出诊断日志…",
            action: #selector(exportDiagnosticLogsFromMenu),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "退出 MagicKVM",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu

        // 支持标准 Edit 菜单（使 Cmd+C / Cmd+V 在 IP 输入框内可用）
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    private func bindStatusIcon() {
        Publishers.CombineLatest(coordinator.$sessionState, coordinator.$kvmRole)
            .receive(on: RunLoop.main)
            .sink { [weak self] state, role in
                self?.updateStatusBarIcon(state: state, role: role)
            }
            .store(in: &cancellables)
        coordinator.$isDiagnosticLoggingEnabled
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                self?.diagToggleMenuItem?.state = enabled ? .on : .off
            }
            .store(in: &cancellables)
    }

    private func updateStatusBarIcon(state: NetworkSessionState, role: KVMControlRole) {
        let icon = StatusBarIconRenderer.image(state: state, role: role)
        icon.accessibilityDescription = "MagicKVM"
        statusItem?.button?.image = icon
    }

    @objc private func openConsoleFromMenu() {
        showMainWindow()
    }

    @objc private func triggerScreenshotFromMenu() {
        coordinator.beginScreenshotCapture(excludeAppWindows: true)
    }

    @objc private func toggleDiagnosticLoggingFromMenu() {
        coordinator.isDiagnosticLoggingEnabled.toggle()
    }

    @objc private func exportDiagnosticLogsFromMenu() {
        coordinator.exportDiagnosticLogs()
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button, let popover else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showMainWindow() {
        if mainWindow == nil {
            let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            let targetW = min(980, max(880, visible.width - 40))
            let targetH = min(800, max(640, visible.height - 48))
            let targetSize = NSSize(width: targetW, height: targetH)

            let contentView = MainView(coordinator: coordinator)
            let hosting = NSHostingController(rootView: contentView)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: targetSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.minSize = NSSize(width: 880, height: 620)
            window.title = "MagicKVM — 多设备跨屏控制 · 截图标注 · 文件直传"
            window.contentViewController = hosting
            window.setContentSize(targetSize)
            window.isReleasedWhenClosed = false
            window.center()
            self.mainWindow = window
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
