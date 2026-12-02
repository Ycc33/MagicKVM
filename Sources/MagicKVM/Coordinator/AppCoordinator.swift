import AppKit
import Combine
import Foundation
import MagicKVMCore
import Network

public enum KVMControlRole: Equatable {
    case idle
    case controllingPeer(peerName: String)
    case controlledByPeer(peerName: String)
}

/// 全局应用协调器：串联网络、安全配对、KVM 键鼠切换、边缘拖拽热区、剪贴板与文件传输
@MainActor
public final class AppCoordinator: ObservableObject {
    // 权限与网络状态
    @Published public private(set) var hasAccessibilityPermission: Bool = false
    @Published public private(set) var hasScreenCapturePermission: Bool = false
    @Published public private(set) var isEventTapActive: Bool = false
    @Published public private(set) var pinnedScreenshotCount: Int = 0
    @Published public private(set) var localDeviceName: String = ""
    @Published public private(set) var localIPAddresses: [String] = []
    @Published public private(set) var listeningPort: UInt16?
    @Published public private(set) var discoveredPeers: [DiscoveredPeer] = []
    @Published public private(set) var trustedPeers: [TrustedPeer] = []
    @Published public private(set) var sessionState: NetworkSessionState = .idle
    @Published public private(set) var kvmRole: KVMControlRole = .idle
    @Published public private(set) var lastStatusNotice: String?

    // 用户偏好设置
    @Published public var edgeTowardsPeer: ScreenEdge {
        didSet {
            defaults.set(edgeTowardsPeer.rawValue, forKey: Keys.edgeTowardsPeer)
            inputCapture.edgeTowardsPeer = edgeTowardsPeer
            if case .connected = sessionState, !isApplyingRemoteEdgeSync {
                networkManager.send(.peerEdgeConfig(edgeTowardsPeer: edgeTowardsPeer))
            }
        }
    }
    @Published public var isEdgeDropEnabled: Bool {
        didSet {
            defaults.set(isEdgeDropEnabled, forKey: Keys.edgeDropEnabled)
            inputCapture.isEdgeDropEnabled = isEdgeDropEnabled
            if !isEdgeDropEnabled {
                edgeDropPanel.hidePanel()
            }
        }
    }
    @Published public var isClipboardSyncEnabled: Bool {
        didSet {
            defaults.set(isClipboardSyncEnabled, forKey: Keys.clipboardSyncEnabled)
        }
    }
    @Published public var isSmartModifierMappingEnabled: Bool {
        didSet {
            defaults.set(isSmartModifierMappingEnabled, forKey: Keys.smartModifierMappingEnabled)
            inputInjector.isSmartModifierMappingEnabled = isSmartModifierMappingEnabled
        }
    }
    @Published public var isF1ScreenshotEnabled: Bool {
        didSet {
            defaults.set(isF1ScreenshotEnabled, forKey: Keys.f1ScreenshotEnabled)
            inputCapture.isF1ScreenshotEnabled = isF1ScreenshotEnabled
        }
    }
    @Published public var isAutoPinRemoteScreenshotEnabled: Bool {
        didSet {
            defaults.set(isAutoPinRemoteScreenshotEnabled, forKey: Keys.autoPinRemoteScreenshotEnabled)
        }
    }
    @Published public private(set) var dropDirectoryURL: URL

    // 传输记录
    @Published public private(set) var transferRecords: [TransferProgressRecord] = []

    // 核心子系统
    public let displayGeometry = DisplayGeometry()
    private let defaults = UserDefaults.standard
    private let networkManager: NetworkManager
    private let fileTransferEngine: FileTransferEngine
    private let inputCapture: InputCapture
    private let inputInjector: InputInjector
    private let clipboardBridge = ClipboardBridge()
    private let edgeDropPanel = EdgeDropPanel()
    private let screenshotManager = ScreenshotManager()
    public var excludedCaptureWindowNumbersProvider: (() -> Set<Int>)?

    private var activeObserver: NSObjectProtocol?
    private var didInitiateCurrentConnection = false
    private var isApplyingRemoteEdgeSync = false
    private var hasPromptedAccessibilityOnRemoteRequest = false
    private var connectedPeerName: String = "对端 Mac"

    private enum Keys {
        static let edgeTowardsPeer = "MagicKVM.edgeTowardsPeer"
        static let edgeDropEnabled = "MagicKVM.edgeDropEnabled"
        static let clipboardSyncEnabled = "MagicKVM.clipboardSyncEnabled"
        static let smartModifierMappingEnabled = "MagicKVM.smartModifierMappingEnabled"
        static let f1ScreenshotEnabled = "MagicKVM.f1ScreenshotEnabled"
        static let autoPinRemoteScreenshotEnabled = "MagicKVM.autoPinRemoteScreenshotEnabled"
        static let dropDirectoryPath = "MagicKVM.dropDirectoryPath"
    }

    public init() {
        let appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MagicKVM", isDirectory: true)

        let identity: LocalIdentity
        let store: TrustedPeerStore
        do {
            identity = try LocalIdentity.loadOrCreate(in: appSupportDir)
            store = try TrustedPeerStore(directoryURL: appSupportDir)
        } catch {
            fatalError("无法初始化 MagicKVM 本地身份与信任库: \(error)")
        }

        let initialEdge = ScreenEdge(rawValue: defaults.string(forKey: Keys.edgeTowardsPeer) ?? "") ?? .right
        let initialDropEnabled = defaults.object(forKey: Keys.edgeDropEnabled) as? Bool ?? true
        let initialClipboardEnabled = defaults.object(forKey: Keys.clipboardSyncEnabled) as? Bool ?? true
        let initialSmartModifier = defaults.object(forKey: Keys.smartModifierMappingEnabled) as? Bool ?? true
        let initialF1Screenshot = defaults.object(forKey: Keys.f1ScreenshotEnabled) as? Bool ?? false
        let initialAutoPinRemote = defaults.object(forKey: Keys.autoPinRemoteScreenshotEnabled) as? Bool ?? true

        let defaultDownloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let savedDropDir: URL
        if let savedPath = defaults.string(forKey: Keys.dropDirectoryPath), !savedPath.isEmpty {
            savedDropDir = URL(fileURLWithPath: savedPath, isDirectory: true)
        } else {
            savedDropDir = defaultDownloads
        }

        self.edgeTowardsPeer = initialEdge
        self.isEdgeDropEnabled = initialDropEnabled
        self.isClipboardSyncEnabled = initialClipboardEnabled
        self.isSmartModifierMappingEnabled = initialSmartModifier
        self.isF1ScreenshotEnabled = initialF1Screenshot
        self.isAutoPinRemoteScreenshotEnabled = initialAutoPinRemote
        self.dropDirectoryURL = savedDropDir
        self.localDeviceName = identity.deviceName
        self.trustedPeers = store.allPeers()

        self.networkManager = NetworkManager(localIdentity: identity, trustedStore: store)
        self.fileTransferEngine = FileTransferEngine(dropDirectoryURL: savedDropDir)
        self.inputCapture = InputCapture(displayGeometry: displayGeometry)
        self.inputInjector = InputInjector(displayGeometry: displayGeometry)

        self.inputCapture.edgeTowardsPeer = initialEdge
        self.inputCapture.isEdgeDropEnabled = initialDropEnabled
        self.inputCapture.isF1ScreenshotEnabled = initialF1Screenshot
        self.inputInjector.isSmartModifierMappingEnabled = initialSmartModifier

        self.networkManager.delegate = self
        self.inputCapture.delegate = self
        self.inputInjector.delegate = self
        self.edgeDropPanel.dropDelegate = self
        self.screenshotManager.delegate = self

        let fastNetwork = self.networkManager
        self.inputCapture.onDirectHIDSend = { message in
            fastNetwork.send(message)
        }
        let fastInjector = self.inputInjector
        self.networkManager.onFastHIDMessage = { message in
            fastInjector.handle(message)
        }

        self.fileTransferEngine.attach(transport: self)
        self.fileTransferEngine.onProgressUpdate = { [weak self] record in
            Task { @MainActor in
                self?.upsertTransferRecord(record)
            }
        }
        self.fileTransferEngine.onReceiveCompleted = { [weak self] purpose, urls in
            Task { @MainActor in
                self?.handleReceiveCompleted(purpose: purpose, urls: urls)
            }
        }

        self.activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissionsAndNetworkInfo()
            }
        }
    }

    deinit {
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func startServices() {
        refreshPermissionsAndNetworkInfo()
        networkManager.start(preferredPort: NetworkManager.defaultPort)
    }

    public func stopServices() {
        inputCapture.stop()
        inputInjector.endRemoteSession()
        edgeDropPanel.hidePanel()
        screenshotManager.closeAllPinnedScreenshots()
        networkManager.stop()
    }

    public func refreshPermissionsAndNetworkInfo() {
        localIPAddresses = NetworkManager.localIPv4Addresses()
        hasScreenCapturePermission = ScreenCapturer.hasScreenCapturePermission()
        let trusted = InputCapture.hasAccessibilityPermission()
        hasAccessibilityPermission = trusted
        if trusted {
            isEventTapActive = inputCapture.startIfPermitted()
        } else {
            inputCapture.stop()
            isEventTapActive = false
        }
    }

    public func requestAccessibilityPermission() {
        InputCapture.requestAccessibilityPermission()
    }

    public func requestScreenCapturePermission() {
        ScreenCapturer.requestScreenCapturePermission()
    }

    public func beginScreenshotCapture() {
        let excluded = excludedCaptureWindowNumbersProvider?() ?? []
        screenshotManager.beginCapture(excludingWindowNumbers: excluded)
    }

    public func closeAllPinnedScreenshots() {
        screenshotManager.closeAllPinnedScreenshots()
    }

    public func connect(to peer: DiscoveredPeer) {
        didInitiateCurrentConnection = true
        lastStatusNotice = nil
        networkManager.connect(to: peer)
    }

    public func connectManual(host: String, portString: String) {
        let port = UInt16(portString.trimmingCharacters(in: .whitespacesAndNewlines)) ?? NetworkManager.defaultPort
        didInitiateCurrentConnection = true
        lastStatusNotice = nil
        networkManager.connect(host: host, port: port)
    }

    public func disconnect() {
        didInitiateCurrentConnection = false
        resetKVMAndTransfers(reason: "连接已手动断开")
        networkManager.disconnect()
    }

    public func respondToPairing(accepted: Bool) {
        networkManager.respondToPairing(accepted: accepted)
    }

    public func removeTrustedPeer(_ peer: TrustedPeer) {
        do {
            try networkManager.trustedStore.remove(deviceID: peer.deviceID)
            trustedPeers = networkManager.trustedStore.allPeers()
        } catch {
            lastStatusNotice = "移除信任设备失败: \(error.localizedDescription)"
        }
    }

    public func chooseDropDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "设为接收目录"
        panel.directoryURL = dropDirectoryURL
        if panel.runModal() == .OK, let url = panel.url {
            dropDirectoryURL = url
            defaults.set(url.path, forKey: Keys.dropDirectoryPath)
            fileTransferEngine.updateDropDirectory(url)
        }
    }

    public func openDropDirectoryInFinder() {
        NSWorkspace.shared.open(dropDirectoryURL)
    }

    public func pickAndSendFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "局域网发送"
        if panel.runModal() == .OK {
            sendDroppedFiles(panel.urls)
        }
    }

    public func sendDroppedFiles(_ urls: [URL]) {
        guard case .connected = sessionState else {
            lastStatusNotice = "尚未连接另一台 Mac，无法发送文件"
            return
        }
        do {
            _ = try fileTransferEngine.enqueueSend(urls: urls, purpose: .dropZone)
            lastStatusNotice = nil
        } catch {
            lastStatusNotice = "发起传输失败: \(error.localizedDescription)"
        }
    }

    public func syncClipboardNow() {
        guard case .connected = sessionState else {
            lastStatusNotice = "尚未连接对端设备"
            return
        }
        pushClipboardIfChanged()
    }

    public func clearCompletedTransfers() {
        transferRecords.removeAll {
            if case .inProgress = $0.status { return false }
            return true
        }
    }

    public func forceReturnLocalControl() {
        guard kvmRole != .idle else { return }
        if case .controllingPeer = kvmRole {
            inputCapture.setControllingRemote(false)
            networkManager.send(.leaveRemote(normalizedPos: 0.5))
        }
        if case .controlledByPeer = kvmRole {
            inputCapture.setBeingControlledByRemote(false)
            inputInjector.endRemoteSession()
        }
        kvmRole = .idle
    }

    // MARK: - 内部联动

    private func pushClipboardIfChanged() {
        guard isClipboardSyncEnabled else { return }
        clipboardBridge.syncChangesToPeerIfNeeded(
            sendText: { [weak self] text in
                self?.networkManager.send(.clipboardText(text))
            },
            sendImagePNG: { [weak self] pngData in
                self?.networkManager.send(.clipboardImagePNG(pngData))
            },
            sendFiles: { [weak self] fileURLs in
                _ = try? self?.fileTransferEngine.enqueueSend(urls: fileURLs, purpose: .clipboardSync)
            }
        )
    }

    private func handleReceiveCompleted(purpose: TransferPurpose, urls: [URL]) {
        switch purpose {
        case .dropZone:
            if isClipboardSyncEnabled {
                clipboardBridge.applyRemoteFileURLs(urls)
            }
            let names = urls.map(\.lastPathComponent).joined(separator: "、")
            lastStatusNotice = "已接收并写入剪贴板（可直接 ⌘V 粘贴）：\(names)"
        case .clipboardSync:
            clipboardBridge.applyRemoteFileURLs(urls)
            lastStatusNotice = "已同步剪贴板文件（可直接 ⌘V 粘贴）"
        }
    }

    private func upsertTransferRecord(_ record: TransferProgressRecord) {
        if let idx = transferRecords.firstIndex(where: { $0.id == record.id }) {
            transferRecords[idx] = record
        } else {
            transferRecords.insert(record, at: 0)
        }
    }

    private func resetKVMAndTransfers(reason: String) {
        inputCapture.isConnected = false
        inputCapture.setControllingRemote(false)
        inputCapture.setBeingControlledByRemote(false)
        inputInjector.endRemoteSession()
        edgeDropPanel.hidePanel()
        screenshotManager.isConnectedToPeer = false
        kvmRole = .idle
        fileTransferEngine.cancelAllActiveTransfers(reason: reason)
    }
}

// MARK: - NetworkManagerDelegate

extension AppCoordinator: NetworkManagerDelegate {
    nonisolated public func networkManager(_ manager: NetworkManager, didUpdateListeningPort port: UInt16?) {
        Task { @MainActor in
            self.listeningPort = port
            self.localIPAddresses = NetworkManager.localIPv4Addresses()
        }
    }

    nonisolated public func networkManager(_ manager: NetworkManager, didUpdateDiscoveredPeers peers: [DiscoveredPeer]) {
        Task { @MainActor in
            self.discoveredPeers = peers
        }
    }

    nonisolated public func networkManager(_ manager: NetworkManager, didChangeSessionState state: NetworkSessionState) {
        Task { @MainActor in
            self.sessionState = state
            switch state {
            case .connected(_, let remoteName, let remotePlatform, _):
                self.connectedPeerName = remoteName
                self.inputInjector.remotePlatform = remotePlatform
                self.trustedPeers = self.networkManager.trustedStore.allPeers()
                self.inputCapture.isConnected = true
                self.screenshotManager.isConnectedToPeer = true
                self.clipboardBridge.markCurrentAsHandled()
                self.lastStatusNotice = nil
                if self.didInitiateCurrentConnection {
                    self.networkManager.send(.peerEdgeConfig(edgeTowardsPeer: self.edgeTowardsPeer))
                }
                self.didInitiateCurrentConnection = false

            case .idle:
                self.didInitiateCurrentConnection = false
                self.resetKVMAndTransfers(reason: "对端已断开连接")

            case .error(let message):
                self.didInitiateCurrentConnection = false
                self.resetKVMAndTransfers(reason: message)

            case .connecting, .awaitingPairing:
                break
            }
        }
    }

    nonisolated public func networkManager(_ manager: NetworkManager, didReceiveMessage message: WireMessage) {
        Task { @MainActor in
            self.handleIncomingWireMessage(message)
        }
    }

    private func handleIncomingWireMessage(_ message: WireMessage) {
        switch message {
        case .peerEdgeConfig(let peerEdge):
            isApplyingRemoteEdgeSync = true
            edgeTowardsPeer = peerEdge.opposite
            isApplyingRemoteEdgeSync = false

        case .enterRemote(let returnEdge, let normalizedPos):
            let trusted = InputCapture.hasAccessibilityPermission()
            hasAccessibilityPermission = trusted
            guard trusted else {
                // 本机未开启辅助功能权限时立即把光标弹回对端，避免出现控制端隐藏光标且被控端无光标的“黑洞”状态
                networkManager.send(.leaveRemote(normalizedPos: normalizedPos))
                lastStatusNotice = "收到对端跨屏请求，但本机尚未开启「辅助功能」权限！请点击顶部「前往授权」开启"
                if !hasPromptedAccessibilityOnRemoteRequest {
                    hasPromptedAccessibilityOnRemoteRequest = true
                    InputCapture.requestAccessibilityPermission()
                }
                return
            }
            // 防止对端同时进入控制产生死锁：让出控制状态转为被控端
            inputCapture.setControllingRemote(false)
            inputCapture.setBeingControlledByRemote(true)
            edgeDropPanel.hidePanel()
            inputInjector.beginRemoteSession(returnEdge: returnEdge, normalizedOffset: normalizedPos)
            kvmRole = .controlledByPeer(peerName: connectedPeerName)

        case .leaveRemote(let normalizedPos):
            // 本机此前处于 controllingPeer，或对方强制结束被控
            if case .controllingPeer = kvmRole {
                let bounds = displayGeometry.unionDisplayBounds
                let returnPoint = ScreenGeometry.entryPoint(
                    on: edgeTowardsPeer,
                    normalizedOffset: normalizedPos,
                    bounds: bounds,
                    inset: 16.0
                )
                inputCapture.setControllingRemote(false, returnPoint: returnPoint)
            } else if case .controlledByPeer = kvmRole {
                inputCapture.setBeingControlledByRemote(false)
                inputInjector.endRemoteSession()
            }
            kvmRole = .idle

        case .hidMouseMove, .hidMouseButton, .hidScroll, .hidKey, .hidFlagsChanged:
            inputInjector.handle(message)

        case .clipboardText(let text):
            if isClipboardSyncEnabled {
                clipboardBridge.applyRemoteText(text)
            }

        case .clipboardImagePNG(let pngData):
            if isClipboardSyncEnabled {
                clipboardBridge.applyRemoteImagePNG(pngData)
            }

        case .sharedScreenshot(let pngData, let autoPin):
            clipboardBridge.applyRemoteImagePNG(pngData)
            screenshotManager.handleIncomingSharedScreenshot(
                pngData: pngData,
                autoPin: autoPin && isAutoPinRemoteScreenshotEnabled,
                dropDirectory: dropDirectoryURL
            )

        case .transferManifest, .transferChunk, .transferItemFinish, .transferBatchComplete, .transferError:
            fileTransferEngine.handleIncomingMessage(message)

        case .handshakeHello, .pairingDecision:
            break
        }
    }
}

// MARK: - FileTransferTransport

extension AppCoordinator: FileTransferTransport {
    nonisolated public func sendControlMessage(_ message: WireMessage) {
        networkManager.send(message)
    }

    nonisolated public func registerBulkProducer(_ producer: (() -> WireMessage?)?) {
        networkManager.setBulkProducer(producer)
    }

    nonisolated public func notifyBulkChunkReady() {
        networkManager.notifyBulkAvailable()
    }
}

// MARK: - InputCaptureDelegate

extension AppCoordinator: InputCaptureDelegate {
    public func inputCaptureDidCrossToRemote(normalizedOffset: Double) {
        guard case .connected = sessionState else { return }
        inputCapture.setControllingRemote(true)
        kvmRole = .controllingPeer(peerName: connectedPeerName)
        networkManager.send(.enterRemote(returnEdge: edgeTowardsPeer.opposite, normalizedPos: normalizedOffset))
        pushClipboardIfChanged()
    }

    public func inputCaptureDidTriggerEmergencyReturn() {
        forceReturnLocalControl()
        lastStatusNotice = "已通过紧急热键 ⌃⌥Esc 切回本机控制"
    }

    public func inputCaptureDidTriggerScreenshot() {
        beginScreenshotCapture()
    }

    public func inputCapture(_ capture: InputCapture, didSendRemoteHID message: WireMessage) {
        networkManager.send(message)
    }

    public func inputCapture(_ capture: InputCapture, didUpdateEdgeDragHover isNearEdge: Bool) {
        if isNearEdge, case .connected(_, let remoteName, _, _) = sessionState {
            edgeDropPanel.showPanel(
                on: edgeTowardsPeer,
                displayGeometry: displayGeometry,
                targetDeviceName: remoteName
            )
        } else {
            edgeDropPanel.hidePanel()
        }
    }

    public func inputCaptureDidEndFileDrag(_ capture: InputCapture) {
        edgeDropPanel.hidePanel()
    }
}

// MARK: - InputInjectorDelegate

extension AppCoordinator: InputInjectorDelegate {
    public func inputInjector(_ injector: InputInjector, didCrossReturnEdge normalizedOffset: Double) {
        inputCapture.setBeingControlledByRemote(false)
        kvmRole = .idle
        networkManager.send(.leaveRemote(normalizedPos: normalizedOffset))
        pushClipboardIfChanged()
    }
}

// MARK: - EdgeDropPanelDelegate

extension AppCoordinator: EdgeDropPanelDelegate {
    public func edgeDropPanel(_ panel: EdgeDropPanel, didReceiveDroppedURLs urls: [URL]) {
        sendDroppedFiles(urls)
    }
}

// MARK: - ScreenshotManagerDelegate

extension AppCoordinator: ScreenshotManagerDelegate {
    public func screenshotManager(_ manager: ScreenshotManager, didCopyImagePNG pngData: Data) {
        clipboardBridge.applyRemoteImagePNG(pngData)
        if case .connected = sessionState, isClipboardSyncEnabled {
            networkManager.send(.clipboardImagePNG(pngData))
            lastStatusNotice = "已复制截图到本机与对端剪贴板（可直接 ⌘V / Ctrl+V 粘贴）"
        } else {
            lastStatusNotice = "已复制标注截图到剪贴板"
        }
    }

    public func screenshotManager(_ manager: ScreenshotManager, didCopyColorHex hex: String) {
        clipboardBridge.applyRemoteText(hex)
        lastStatusNotice = "已复制像素色值 \(hex) 到剪贴板"
    }

    public func screenshotManager(_ manager: ScreenshotManager, didSharePNGToPeer pngData: Data) {
        clipboardBridge.applyRemoteImagePNG(pngData)
        guard case .connected(_, let peerName, _, _) = sessionState else {
            lastStatusNotice = "尚未连接对端设备，已先将截图复制到本机剪贴板"
            return
        }
        networkManager.send(.sharedScreenshot(pngData: pngData, autoPin: true))
        lastStatusNotice = "已将标注截图共享到 \(peerName) 桌面并写入其剪贴板"
    }

    public func screenshotManager(_ manager: ScreenshotManager, didSaveArchivedRemoteScreenshot url: URL) {
        lastStatusNotice = "收到对端共享截图，已写入剪贴板并保存至 \(url.lastPathComponent)"
    }

    public func screenshotManager(_ manager: ScreenshotManager, didFailWithMessage message: String) {
        lastStatusNotice = message
    }

    public func screenshotManagerDidUpdatePinCount(_ manager: ScreenshotManager, count: Int) {
        pinnedScreenshotCount = count
    }
}
