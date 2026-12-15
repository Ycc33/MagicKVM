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

private struct FastPeerTarget: Sendable {
    let peerID: String
    let protocolVersion: Int
    let exitEdgesMask: UInt8
}

private final class RuntimeDiagState: @unchecked Sendable {
    private let lock = NSLock()
    private var roleText: String = "idle"
    private var connectedCount: Int = 0
    private var discoveredCount: Int = 0
    private var transferCount: Int = 0
    private var displayCount: Int = 1
    private var listeningPort: UInt16?

    func update(
        roleText: String,
        connectedCount: Int,
        discoveredCount: Int,
        transferCount: Int,
        displayCount: Int,
        listeningPort: UInt16?
    ) {
        lock.withLock {
            self.roleText = roleText
            self.connectedCount = connectedCount
            self.discoveredCount = discoveredCount
            self.transferCount = transferCount
            self.displayCount = displayCount
            self.listeningPort = listeningPort
        }
    }

    func readSummary() -> String {
        lock.withLock {
            let portStr = listeningPort.map(String.init) ?? "nil"
            return "role=\(roleText) peers=\(connectedCount) disc=\(discoveredCount) tx=\(transferCount) disp=\(displayCount) port=\(portStr)"
        }
    }
}

private final class FastRoutingState: @unchecked Sendable {
    private let lock = NSLock()
    private var edgeTargets: [ScreenEdge: FastPeerTarget] = [:]
    private var peerPlatforms: [String: PeerPlatform] = [:]
    private var relayNeighbors: [String: [ScreenEdge: FastPeerTarget]] = [:]
    private var hasAccessibility: Bool = false
    private var activeControllerPeerID: String?
    private var activeControlledPeerID: String?
    private var fastCrossedPeerID: String?
    private var fastRelayPair: (fromPeerID: String, exitEdge: ScreenEdge, toPeerID: String)?
    private var sessionTracker = IncomingSessionTracker()

    func setAccessibility(_ trusted: Bool) {
        lock.withLock { hasAccessibility = trusted }
    }

    func updateSnapshot(
        edgeTargets: [ScreenEdge: FastPeerTarget],
        peerPlatforms: [String: PeerPlatform],
        relayNeighbors: [String: [ScreenEdge: FastPeerTarget]]
    ) {
        lock.withLock {
            self.edgeTargets = edgeTargets
            self.peerPlatforms = peerPlatforms
            self.relayNeighbors = relayNeighbors
        }
    }

    func getActiveControllerPeerID() -> String? {
        lock.withLock { activeControllerPeerID }
    }

    func setActiveControllerPeerID(_ peerID: String?) {
        lock.withLock {
            if peerID == nil, let prev = activeControllerPeerID {
                sessionTracker.recordExit(peerID: prev)
            }
            activeControllerPeerID = peerID
        }
    }

    func setActiveControlledPeerID(_ peerID: String?) {
        lock.withLock {
            activeControlledPeerID = peerID
            if peerID == nil {
                fastCrossedPeerID = nil
                fastRelayPair = nil
            }
        }
    }

    func resetAllControlState() {
        lock.withLock {
            activeControllerPeerID = nil
            activeControlledPeerID = nil
            fastCrossedPeerID = nil
            fastRelayPair = nil
            sessionTracker.reset()
        }
    }

    func target(for edge: ScreenEdge) -> FastPeerTarget? {
        lock.withLock { edgeTargets[edge] }
    }

    func markFastCross(to peerID: String) {
        lock.withLock {
            activeControlledPeerID = peerID
            fastCrossedPeerID = peerID
        }
    }

    func clearFastCross() {
        lock.withLock {
            fastCrossedPeerID = nil
        }
    }

    func consumeFastCross(peerID: String) -> Bool {
        lock.withLock {
            if fastCrossedPeerID == peerID {
                fastCrossedPeerID = nil
                return true
            }
            return false
        }
    }

    func prepareFastIncoming(fromPeer peerID: String) -> PeerPlatform? {
        lock.withLock {
            guard hasAccessibility else { return nil }
            activeControllerPeerID = peerID
            activeControlledPeerID = nil
            fastCrossedPeerID = nil
            sessionTracker.recordFastEnter(peerID: peerID)
            return peerPlatforms[peerID] ?? .macos
        }
    }

    func consumeFastIncoming(peerID: String) -> IncomingSessionTracker.MainActorActivationDecision {
        lock.withLock {
            sessionTracker.consumeForMainActorActivation(peerID: peerID)
        }
    }

    func isActiveController(_ peerID: String) -> Bool {
        lock.withLock { activeControllerPeerID == peerID }
    }

    func clearFastIncomingIfMatches(_ peerID: String) {
        lock.withLock {
            if activeControllerPeerID == peerID {
                activeControllerPeerID = nil
                sessionTracker.recordExit(peerID: peerID)
            }
        }
    }

    func prepareFastRelay(fromPeer peerID: String, exitEdge: ScreenEdge) -> FastPeerTarget? {
        lock.withLock {
            guard activeControlledPeerID == peerID,
                  let nextTarget = relayNeighbors[peerID]?[exitEdge],
                  nextTarget.peerID != peerID
            else {
                return nil
            }
            activeControlledPeerID = nextTarget.peerID
            fastRelayPair = (peerID, exitEdge, nextTarget.peerID)
            return nextTarget
        }
    }

    func consumeFastRelay(fromPeer peerID: String, exitEdge: ScreenEdge) -> String? {
        lock.withLock {
            if let pair = fastRelayPair, pair.fromPeerID == peerID && pair.exitEdge == exitEdge {
                fastRelayPair = nil
                return pair.toPeerID
            }
            return nil
        }
    }
}

/// 全局应用协调器：统筹多设备 5×3 拓扑组网、KVM 接力控制、边缘拖拽传文件、剪贴板互通与 Snipaste 高清截图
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
    @Published public private(set) var connectedPeers: [ConnectedPeerInfo] = []
    @Published public private(set) var trustedPeers: [TrustedPeer] = []
    @Published public private(set) var sessionState: NetworkSessionState = .idle
    @Published public private(set) var kvmRole: KVMControlRole = .idle {
        didSet {
            syncRuntimeDiagSnapshot()
        }
    }
    @Published public private(set) var lastStatusNotice: String?

    @Published public var isDiagnosticLoggingEnabled: Bool {
        didSet {
            defaults.set(isDiagnosticLoggingEnabled, forKey: Keys.diagnosticLoggingEnabled)
            applyDiagnosticLoggingState(userToggled: true)
        }
    }

    // 5×3 Deskflow 拓扑布局与多机控制状态
    @Published public var layoutGrid: LayoutGridConfiguration {
        didSet {
            persistLayoutGrid()
            syncInputCaptureLocalEdges()
            syncPeerEdgeConfigsToConnectedPeers()
        }
    }
    @Published public var selectedTransferTargetPeerID: String?

    // 兼容单设备快捷方位的辅助绑定
    @Published public var edgeTowardsPeer: ScreenEdge {
        didSet {
            defaults.set(edgeTowardsPeer.rawValue, forKey: Keys.edgeTowardsPeer)
            inputCapture.edgeTowardsPeer = edgeTowardsPeer
            syncInputCaptureLocalEdges()
            if !isApplyingRemoteEdgeSync, let primary = connectedPeers.first {
                networkManager.send(.peerEdgeConfig(edgeTowardsPeer: edgeTowardsPeer), to: primary.deviceID)
            }
        }
    }

    // 功能与存储偏好设置
    @Published public var isEdgeDropEnabled: Bool {
        didSet {
            defaults.set(isEdgeDropEnabled, forKey: Keys.edgeDropEnabled)
            inputCapture.isEdgeDropEnabled = isEdgeDropEnabled
            if !isEdgeDropEnabled {
                edgeDropPanel.hidePanel()
            }
        }
    }
    @Published public var isSeamlessDragRelayEnabled: Bool {
        didSet {
            defaults.set(isSeamlessDragRelayEnabled, forKey: Keys.seamlessDragRelayEnabled)
            inputCapture.isSeamlessDragRelayEnabled = isSeamlessDragRelayEnabled
            inputInjector.isSeamlessDragRelayEnabled = isSeamlessDragRelayEnabled
            if !isSeamlessDragRelayEnabled {
                edgeDropPanel.hideStealthCapture()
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
    @Published public var isAutoReconnectEnabled: Bool {
        didSet {
            defaults.set(isAutoReconnectEnabled, forKey: Keys.autoReconnectEnabled)
            networkManager.isAutoReconnectEnabled = isAutoReconnectEnabled
        }
    }
    @Published public var isF1ScreenshotEnabled: Bool {
        didSet {
            defaults.set(isF1ScreenshotEnabled, forKey: Keys.f1ScreenshotEnabled)
            inputCapture.isF1ScreenshotEnabled = isF1ScreenshotEnabled
            inputInjector.isF1ScreenshotEnabled = isF1ScreenshotEnabled
        }
    }
    @Published public var isCmdShiftAScreenshotEnabled: Bool {
        didSet {
            defaults.set(isCmdShiftAScreenshotEnabled, forKey: Keys.cmdShiftAScreenshotEnabled)
            inputCapture.isCmdShiftAScreenshotEnabled = isCmdShiftAScreenshotEnabled
            inputInjector.isCmdShiftAScreenshotEnabled = isCmdShiftAScreenshotEnabled
        }
    }
    @Published public var isAutoPinRemoteScreenshotEnabled: Bool {
        didSet {
            defaults.set(isAutoPinRemoteScreenshotEnabled, forKey: Keys.autoPinRemoteScreenshotEnabled)
        }
    }
    @Published public var isArchiveIncomingScreenshotEnabled: Bool {
        didSet {
            defaults.set(isArchiveIncomingScreenshotEnabled, forKey: Keys.archiveIncomingScreenshotEnabled)
        }
    }
    @Published public var isAutoSaveScreenshotEnabled: Bool {
        didSet {
            defaults.set(isAutoSaveScreenshotEnabled, forKey: Keys.autoSaveScreenshotEnabled)
            screenshotManager.autoSaveDirectlyToDirectory = isAutoSaveScreenshotEnabled
        }
    }
    @Published public var isSubfolderPerPeerEnabled: Bool {
        didSet {
            defaults.set(isSubfolderPerPeerEnabled, forKey: Keys.subfolderPerPeerEnabled)
        }
    }
    @Published public var edgeTolerance: Double {
        didSet {
            defaults.set(edgeTolerance, forKey: Keys.edgeTolerance)
            inputCapture.edgeTolerance = CGFloat(edgeTolerance)
        }
    }
    @Published public private(set) var dropDirectoryURL: URL
    @Published public private(set) var screenshotSaveDirectoryURL: URL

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
    private let dragRelayController: DragRelayController
    private let screenshotManager = ScreenshotManager()
    public var excludedCaptureWindowNumbersProvider: (() -> Set<Int>)?

    private var activeObserver: NSObjectProtocol?
    private var workspaceAppObserver: NSObjectProtocol?
    private var knownConnectedPeerIDs: Set<String> = []
    private var isApplyingRemoteEdgeSync = false
    private var hasPromptedAccessibilityOnRemoteRequest = false
    private var activeControlledPeerID: String?
    private var activeControllerPeerID: String?
    private var activeIncomingReturnEdge: ScreenEdge?
    private var lastIncomingPeerByEdge: [ScreenEdge: String] = [:]
    private var lastSentEdgeConfigByPeer: [String: ScreenEdge] = [:]
    private var edgeDropTargetPeerID: String?
    private var remoteDragLastChangeCount: Int = -1
    private var isRemoteDraggingFiles: Bool = false
    private var cachedRemoteDragURLs: [URL] = []
    private var activeRemoteDropEdge: ScreenEdge?
    private var lastLocalReturnPoint: CGPoint?

    private let runtimeDiagState = RuntimeDiagState()

    private enum Keys {
        static let edgeTowardsPeer = "MagicKVM.edgeTowardsPeer"
        static let edgeDropEnabled = "MagicKVM.edgeDropEnabled"
        static let seamlessDragRelayEnabled = "MagicKVM.seamlessDragRelayEnabled"
        static let clipboardSyncEnabled = "MagicKVM.clipboardSyncEnabled"
        static let smartModifierMappingEnabled = "MagicKVM.smartModifierMappingEnabled"
        static let autoReconnectEnabled = "MagicKVM.autoReconnectEnabled"
        static let f1ScreenshotEnabled = "MagicKVM.f1ScreenshotEnabled"
        static let cmdShiftAScreenshotEnabled = "MagicKVM.cmdShiftAScreenshotEnabled"
        static let autoPinRemoteScreenshotEnabled = "MagicKVM.autoPinRemoteScreenshotEnabled"
        static let archiveIncomingScreenshotEnabled = "MagicKVM.archiveIncomingScreenshotEnabled"
        static let autoSaveScreenshotEnabled = "MagicKVM.autoSaveScreenshotEnabled"
        static let subfolderPerPeerEnabled = "MagicKVM.subfolderPerPeerEnabled"
        static let diagnosticLoggingEnabled = "MagicKVM.diagnosticLoggingEnabled"
        static let edgeTolerance = "MagicKVM.edgeTolerance"
        static let dropDirectoryPath = "MagicKVM.dropDirectoryPath"
        static let screenshotSaveDirectoryPath = "MagicKVM.screenshotSaveDirectoryPath"
        static let layoutGridJSON = "MagicKVM.layoutGridJSON"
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
        let initialSeamlessDragRelay = defaults.object(forKey: Keys.seamlessDragRelayEnabled) as? Bool ?? true
        let initialClipboardEnabled = defaults.object(forKey: Keys.clipboardSyncEnabled) as? Bool ?? true
        let initialSmartModifier = defaults.object(forKey: Keys.smartModifierMappingEnabled) as? Bool ?? true
        let initialAutoReconnect = defaults.object(forKey: Keys.autoReconnectEnabled) as? Bool ?? true
        let initialF1Screenshot = defaults.object(forKey: Keys.f1ScreenshotEnabled) as? Bool ?? false
        let initialCmdShiftAScreenshot = defaults.object(forKey: Keys.cmdShiftAScreenshotEnabled) as? Bool ?? false
        let initialAutoPinRemote = defaults.object(forKey: Keys.autoPinRemoteScreenshotEnabled) as? Bool ?? true
        let initialArchiveScreenshot = defaults.object(forKey: Keys.archiveIncomingScreenshotEnabled) as? Bool ?? true
        let initialAutoSaveScreenshot = defaults.object(forKey: Keys.autoSaveScreenshotEnabled) as? Bool ?? false
        let initialSubfolderPerPeer = defaults.object(forKey: Keys.subfolderPerPeerEnabled) as? Bool ?? false
        let initialDiagnosticLogging = defaults.object(forKey: Keys.diagnosticLoggingEnabled) as? Bool ?? false
        let initialEdgeTol = defaults.object(forKey: Keys.edgeTolerance) as? Double ?? 1.5

        let defaultDownloads = Self.defaultDropDirectory()
        let savedDropDir: URL
        if let savedPath = defaults.string(forKey: Keys.dropDirectoryPath), !savedPath.isEmpty {
            savedDropDir = URL(fileURLWithPath: savedPath, isDirectory: true)
        } else {
            savedDropDir = defaultDownloads
        }

        let defaultShotsDir = ScreenshotManager.defaultScreenshotDirectory()
        let savedShotsDir: URL
        if let savedShotPath = defaults.string(forKey: Keys.screenshotSaveDirectoryPath), !savedShotPath.isEmpty {
            savedShotsDir = URL(fileURLWithPath: savedShotPath, isDirectory: true)
        } else {
            savedShotsDir = defaultShotsDir
        }

        var loadedGrid = LayoutGridConfiguration.defaultConfig(localName: identity.deviceName, localPlatform: .macos)
        if let gridData = defaults.data(forKey: Keys.layoutGridJSON),
           let decoded = try? JSONDecoder().decode(LayoutGridConfiguration.self, from: gridData),
           decoded.node(withID: LayoutGridConfiguration.localNodeID) != nil {
            loadedGrid = decoded
            if let idx = loadedGrid.nodes.firstIndex(where: { $0.id == LayoutGridConfiguration.localNodeID }) {
                loadedGrid.nodes[idx].displayName = identity.deviceName
            }
        }

        self.layoutGrid = loadedGrid
        self.edgeTowardsPeer = initialEdge
        self.isEdgeDropEnabled = initialDropEnabled
        self.isSeamlessDragRelayEnabled = initialSeamlessDragRelay
        self.isClipboardSyncEnabled = initialClipboardEnabled
        self.isSmartModifierMappingEnabled = initialSmartModifier
        self.isAutoReconnectEnabled = initialAutoReconnect
        self.isF1ScreenshotEnabled = initialF1Screenshot
        self.isCmdShiftAScreenshotEnabled = initialCmdShiftAScreenshot
        self.isAutoPinRemoteScreenshotEnabled = initialAutoPinRemote
        self.isArchiveIncomingScreenshotEnabled = initialArchiveScreenshot
        self.isAutoSaveScreenshotEnabled = initialAutoSaveScreenshot
        self.isSubfolderPerPeerEnabled = initialSubfolderPerPeer
        self.isDiagnosticLoggingEnabled = initialDiagnosticLogging
        self.edgeTolerance = initialEdgeTol
        self.dropDirectoryURL = savedDropDir
        self.screenshotSaveDirectoryURL = savedShotsDir
        self.localDeviceName = identity.deviceName
        self.trustedPeers = store.allPeers()

        self.networkManager = NetworkManager(localIdentity: identity, trustedStore: store)
        self.networkManager.isAutoReconnectEnabled = initialAutoReconnect
        self.fileTransferEngine = FileTransferEngine(dropDirectoryURL: savedDropDir)
        self.inputCapture = InputCapture(displayGeometry: displayGeometry)
        self.inputInjector = InputInjector(displayGeometry: displayGeometry)
        self.dragRelayController = DragRelayController(displayGeometry: displayGeometry)

        self.inputCapture.edgeTowardsPeer = initialEdge
        self.inputCapture.isEdgeDropEnabled = initialDropEnabled
        self.inputCapture.isSeamlessDragRelayEnabled = initialSeamlessDragRelay
        self.inputCapture.isF1ScreenshotEnabled = initialF1Screenshot
        self.inputCapture.isCmdShiftAScreenshotEnabled = initialCmdShiftAScreenshot
        self.inputCapture.edgeTolerance = CGFloat(initialEdgeTol)
        self.inputInjector.isSmartModifierMappingEnabled = initialSmartModifier
        self.inputInjector.isSeamlessDragRelayEnabled = initialSeamlessDragRelay
        self.inputInjector.isF1ScreenshotEnabled = initialF1Screenshot
        self.inputInjector.isCmdShiftAScreenshotEnabled = initialCmdShiftAScreenshot

        self.screenshotManager.defaultSaveDirectoryURL = savedShotsDir
        self.screenshotManager.autoSaveDirectlyToDirectory = initialAutoSaveScreenshot

        self.networkManager.delegate = self
        self.inputCapture.delegate = self
        self.inputInjector.delegate = self
        self.edgeDropPanel.dropDelegate = self
        self.remoteDragLastChangeCount = NSPasteboard(name: .drag).changeCount
        self.dragRelayController.onPrepareNativeDrag = { [weak self] isLocalPhysicalHold in
            guard let self else { return nil }
            if isLocalPhysicalHold {
                self.inputCapture.isDestinationDragRelayWaitingLocalRelease = false
                let evNum = self.inputCapture.currentPhysicalLeftEventNumber
                self.inputCapture.setLocalDestinationNativeDragActive(true, eventNumber: Int64(evNum))
                return (NSEvent.mouseLocation, evNum)
            }
            guard let evNum = self.inputInjector.activateDragRelayNativeSession() else {
                return nil
            }
            let quartzPt = self.inputInjector.currentCursorPoint
            let appKitPt = self.displayGeometry.quartzToAppKitRect(CGRect(origin: quartzPt, size: .zero)).origin
            return (appKitPt, evNum)
        }
        self.dragRelayController.onNativeDragStarted = { [weak self] isLocalPhysicalHold, _ in
            guard let self else { return }
            self.inputCapture.syncDragPasteboardChangeCount()
            self.remoteDragLastChangeCount = NSPasteboard(name: .drag).changeCount
            if isLocalPhysicalHold {
                let currentQuartz = CGEvent(source: nil)?.location ?? self.displayGeometry.mainDisplayBounds.origin
                let evNum = Int64(self.inputCapture.currentPhysicalLeftEventNumber)
                InputCapture.postSyntheticLocalDragNudge(at: currentQuartz, eventNumber: evNum)
            } else {
                self.inputInjector.nudgeDragRelayNativeMoved()
            }
        }
        self.dragRelayController.onFallbackToClipboard = { [weak self] urls in
            guard let self else { return }
            self.inputCapture.isDestinationDragRelayWaitingLocalRelease = false
            self.inputCapture.setLocalDestinationNativeDragActive(false)
            self.inputInjector.isDragRelayReceiving = false
            DiagnosticLogger.shared.info("drag.relay", "接力未完成提前松手，转后台保存并写入剪贴板: count=\(urls.count)")
            if self.isClipboardSyncEnabled {
                self.clipboardBridge.applyRemoteFileURLs(urls)
            }
            let names = urls.map(\.lastPathComponent).joined(separator: "、")
            self.lastStatusNotice = "接力文件已保存至接收目录并写入剪贴板：\(names)"
        }
        self.dragRelayController.onNativeDragEnded = { [weak self] urls, op in
            guard let self else { return }
            self.inputCapture.isDestinationDragRelayWaitingLocalRelease = false
            self.inputCapture.setLocalDestinationNativeDragActive(false)
            self.inputCapture.syncDragPasteboardChangeCount()
            self.remoteDragLastChangeCount = NSPasteboard(name: .drag).changeCount
            DiagnosticLogger.shared.info("drag.relay", "原生系统拖拽结束: count=\(urls.count) op=\(op.rawValue)")
            let names = urls.map(\.lastPathComponent).joined(separator: "、")
            self.lastStatusNotice = "已完成跨屏接力拖拽（同时已保留副本至接收目录）：\(names)"
        }
        self.screenshotManager.delegate = self
        self.screenshotManager.onOverlayActiveChanged = { [weak self] active in
            self?.inputCapture.isScreenshotOverlayActive = active
            self?.inputInjector.isScreenshotOverlayActive = active
        }

        let fastNetwork = self.networkManager
        let fastCapture = self.inputCapture
        let fastInjector = self.inputInjector
        let fastRouting = self.fastRoutingState
        fastRouting.setAccessibility(InputCapture.hasAccessibilityPermission())

        self.inputCapture.onDirectHIDSend = { message in
            fastNetwork.sendActiveHID(message)
        }
        self.inputInjector.onDidEndSessionParkCursor = { previousPoint, hidePoint in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    fastCapture.showSlaveExitCursorShield(from: previousPoint, at: hidePoint)
                }
            }
        }
        self.inputCapture.onDirectCrossToRemote = { edge, normalizedOffset in
            guard let target = fastRouting.target(for: edge) else { return false }
            if target.protocolVersion >= 2 {
                fastNetwork.send(
                    .enterRemoteMulti(returnEdge: edge.opposite, exitEdgesMask: target.exitEdgesMask, normalizedPos: normalizedOffset),
                    to: target.peerID
                )
            } else {
                fastNetwork.send(
                    .enterRemote(returnEdge: edge.opposite, normalizedPos: normalizedOffset),
                    to: target.peerID
                )
            }
            fastNetwork.setActiveHIDTargetPeerID(target.peerID)
            fastRouting.markFastCross(to: target.peerID)
            return true
        }
        self.networkManager.onFastHIDMessage = { message, senderPeerID in
            if let expected = fastRouting.getActiveControllerPeerID(), expected != senderPeerID {
                return
            }
            fastInjector.handle(message)
        }
        self.networkManager.onFastSessionControl = { message, senderPeerID in
            switch message {
            case .enterRemote(let returnEdge, let normalizedPos):
                guard let plat = fastRouting.prepareFastIncoming(fromPeer: senderPeerID) else { return }
                fastInjector.remotePlatform = plat
                fastCapture.setBeingControlledByRemote(true)
                fastInjector.beginRemoteSession(
                    returnEdge: returnEdge,
                    exitEdgesMask: returnEdge.bitMask,
                    isMultiProtocol: false,
                    normalizedOffset: normalizedPos
                )

            case .enterRemoteMulti(let returnEdge, let exitEdgesMask, let normalizedPos):
                guard let plat = fastRouting.prepareFastIncoming(fromPeer: senderPeerID) else { return }
                fastInjector.remotePlatform = plat
                fastCapture.setBeingControlledByRemote(true)
                fastInjector.beginRemoteSession(
                    returnEdge: returnEdge,
                    exitEdgesMask: exitEdgesMask,
                    isMultiProtocol: true,
                    normalizedOffset: normalizedPos
                )

            case .leaveRemote:
                if fastRouting.isActiveController(senderPeerID) {
                    fastRouting.clearFastIncomingIfMatches(senderPeerID)
                    fastCapture.setBeingControlledByRemote(false)
                    fastInjector.endRemoteSession()
                }

            case .leaveRemoteEdge(let exitEdge, let normalizedPos):
                if fastRouting.isActiveController(senderPeerID) {
                    fastRouting.clearFastIncomingIfMatches(senderPeerID)
                    fastCapture.setBeingControlledByRemote(false)
                    fastInjector.endRemoteSession()
                } else if let nextTarget = fastRouting.prepareFastRelay(fromPeer: senderPeerID, exitEdge: exitEdge) {
                    if nextTarget.protocolVersion >= 2 {
                        fastNetwork.send(
                            .enterRemoteMulti(returnEdge: exitEdge.opposite, exitEdgesMask: nextTarget.exitEdgesMask, normalizedPos: normalizedPos),
                            to: nextTarget.peerID
                        )
                    } else {
                        fastNetwork.send(
                            .enterRemote(returnEdge: exitEdge.opposite, normalizedPos: normalizedPos),
                            to: nextTarget.peerID
                        )
                    }
                    fastNetwork.setActiveHIDTargetPeerID(nextTarget.peerID)
                }

            default:
                break
            }
        }

        self.networkManager.setPeerBulkProducer { [weak self] peerID in
            self?.fileTransferEngine.nextOutgoingChunk(forPeer: peerID)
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

        self.workspaceAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.pushClipboardIfChanged()
            }
        }

        syncInputCaptureLocalEdges()
    }

    private let fastRoutingState = FastRoutingState()

    private nonisolated func activeControllerPeerIDForFastPath() -> String? {
        fastRoutingState.getActiveControllerPeerID()
    }

    private nonisolated func setFastControllerPeerID(_ peerID: String?) {
        fastRoutingState.setActiveControllerPeerID(peerID)
    }

    deinit {
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let wsObserver = workspaceAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wsObserver)
        }
    }

    public static func defaultDropDirectory() -> URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    public func startServices() {
        refreshPermissionsAndNetworkInfo()
        syncRuntimeDiagSnapshot()
        applyDiagnosticLoggingState(userToggled: false)
        networkManager.start(preferredPort: NetworkManager.defaultPort)
    }

    public func stopServices() {
        DiagnosticLogger.shared.info("app", "MagicKVM 服务停止")
        DiagnosticLogger.shared.stopPeriodicSampler()
        DiagnosticLogger.shared.flushSync()
        inputCapture.isScreenshotOverlayActive = false
        inputInjector.isScreenshotOverlayActive = false
        inputCapture.stop()
        inputInjector.endRemoteSession(parkCursor: false)
        edgeDropPanel.hidePanel()
        screenshotManager.closeAllPinnedScreenshots()
        networkManager.stop()
    }

    private func applyDiagnosticLoggingState(userToggled: Bool) {
        syncRuntimeDiagSnapshot()
        let infoDict = Bundle.main.infoDictionary ?? [:]
        let shortVer = (infoDict["CFBundleShortVersionString"] as? String) ?? "unknown"
        let buildVer = (infoDict["CFBundleVersion"] as? String) ?? "unknown"
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let displayCount = displayGeometry.activeDisplayBounds.count
        let trusted = hasAccessibilityPermission
        let note = userToggled
            ? (isDiagnosticLoggingEnabled
                ? "用户开启诊断日志: ver=\(shortVer)(\(buildVer)) os=\(osVer) displays=\(displayCount) ax=\(trusted)"
                : "用户关闭诊断日志")
            : "MagicKVM 启动诊断日志: ver=\(shortVer)(\(buildVer)) os=\(osVer) displays=\(displayCount) ax=\(trusted)"

        if isDiagnosticLoggingEnabled {
            DiagnosticLogger.shared.setEnabled(
                true,
                samplerIntervalSeconds: 60,
                samplerContextProvider: { [weak self] in
                    self?.readRuntimeDiagSummary() ?? "role=released"
                },
                onStateNote: note
            )
        } else {
            DiagnosticLogger.shared.setEnabled(false, onStateNote: userToggled ? note : nil)
            if !userToggled {
                DiagnosticLogger.shared.cleanupExpiredLogsSync()
            }
        }
    }

    private func syncRuntimeDiagSnapshot() {
        let roleStr: String
        switch kvmRole {
        case .idle:
            roleStr = "idle"
        case .controllingPeer:
            roleStr = "controlling"
        case .controlledByPeer:
            roleStr = "controlled"
        }
        runtimeDiagState.update(
            roleText: roleStr,
            connectedCount: connectedPeers.count,
            discoveredCount: discoveredPeers.count,
            transferCount: transferRecords.count,
            displayCount: displayGeometry.activeDisplayBounds.count,
            listeningPort: listeningPort
        )
    }

    private nonisolated func readRuntimeDiagSummary() -> String {
        runtimeDiagState.readSummary()
    }

    public func openLogsDirectoryInFinder() {
        let dir = DiagnosticLogger.shared.logDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    public func exportDiagnosticLogs() {
        syncRuntimeDiagSnapshot()
        let infoDict = Bundle.main.infoDictionary ?? [:]
        let shortVer = (infoDict["CFBundleShortVersionString"] as? String) ?? "unknown"
        let buildVer = (infoDict["CFBundleVersion"] as? String) ?? "unknown"
        let peerDesc = connectedPeers.map {
            "\($0.deviceName)(\($0.deviceID.prefix(8)), \($0.platform.rawValue), v\($0.protocolVersion), out=\($0.isOutgoing))"
        }.joined(separator: "; ")
        let displayDesc = displayGeometry.activeDisplayBounds.enumerated().map { idx, r in
            "[\(idx): \(Int(r.origin.x)),\(Int(r.origin.y)) \(Int(r.width))x\(Int(r.height))]"
        }.joined(separator: " ")

        let summary = """
        Version: \(shortVer) (\(buildVer))
        DeviceName: \(localDeviceName)
        ListeningPort: \(listeningPort.map(String.init) ?? "nil")
        LocalIPs: \(localIPAddresses.joined(separator: ", "))
        AccessibilityTrusted: \(hasAccessibilityPermission)
        ScreenCaptureTrusted: \(hasScreenCapturePermission)
        EventTapActive: \(isEventTapActive)
        KVMRole: \(readRuntimeDiagSummary())
        ConnectedPeers(\(connectedPeers.count)): \(peerDesc.isEmpty ? "none" : peerDesc)
        DiscoveredPeers: \(discoveredPeers.count)
        LayoutNodes: \(layoutGrid.nodes.count)
        Displays: \(displayDesc)
        ActiveTransfers: \(transferRecords.count)
        """

        do {
            let zipURL = try DiagnosticLogger.shared.exportDiagnosticArchive(runtimeSummary: summary)
            NSWorkspace.shared.activateFileViewerSelecting([zipURL])
            lastStatusNotice = "已导出诊断日志包至下载目录：\(zipURL.lastPathComponent)"
        } catch {
            lastStatusNotice = "导出诊断日志失败：\(error.localizedDescription)"
        }
    }

    public func refreshPermissionsAndNetworkInfo() {
        localIPAddresses = NetworkManager.localIPv4Addresses()
        hasScreenCapturePermission = ScreenCapturer.hasScreenCapturePermission()
        let trusted = InputCapture.hasAccessibilityPermission()
        hasAccessibilityPermission = trusted
        fastRoutingState.setAccessibility(trusted)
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

    public func beginScreenshotCapture(excludeAppWindows: Bool = false) {
        let excluded = excludeAppWindows ? (excludedCaptureWindowNumbersProvider?() ?? []) : []
        screenshotManager.beginCapture(excludingWindowNumbers: excluded)
    }

    public func closeAllPinnedScreenshots() {
        screenshotManager.closeAllPinnedScreenshots()
    }

    // MARK: - 连接与 5×3 拓扑控制

    public func connect(to peer: DiscoveredPeer) {
        lastStatusNotice = nil
        networkManager.connect(to: peer)
    }

    public func connectManual(host: String, portString: String) {
        let port = UInt16(portString.trimmingCharacters(in: .whitespacesAndNewlines)) ?? NetworkManager.defaultPort
        lastStatusNotice = nil
        networkManager.connect(host: host, port: port)
    }

    public func disconnect() {
        resetKVMAndTransfers(reason: "连接已手动断开")
        networkManager.disconnectAll()
    }

    public func disconnectPeer(id: String) {
        if activeControlledPeerID == id || activeControllerPeerID == id {
            forceReturnLocalControl()
        }
        networkManager.disconnect(peerID: id)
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

    public func isNodeConnected(_ node: GridScreenNode) -> Bool {
        if node.id == LayoutGridConfiguration.localNodeID {
            return true
        }
        return connectedPeers.contains {
            $0.deviceID == node.id || $0.deviceName.caseInsensitiveCompare(node.displayName) == .orderedSame
        }
    }

    public func moveGridNode(id: String, toCol col: Int, row: Int) {
        var next = layoutGrid
        next.moveNode(id: id, toCol: col, row: row)
        layoutGrid = next
    }

    public func removeGridNode(id: String) {
        var next = layoutGrid
        next.removeNode(id: id)
        layoutGrid = next
    }

    public func placeDiscoveredPeer(_ peer: DiscoveredPeer, atCol col: Int, row: Int) {
        var next = layoutGrid
        let nodeID = peer.deviceID ?? peer.id
        if let existing = next.node(withID: nodeID) {
            next.moveNode(id: existing.id, toCol: col, row: row)
        } else {
            if let occupant = next.node(atCol: col, row: row) {
                if occupant.id == LayoutGridConfiguration.localNodeID {
                    return
                }
                next.removeNode(id: occupant.id)
            }
            next.nodes.append(GridScreenNode(
                id: nodeID,
                displayName: peer.deviceName,
                platform: peer.platform,
                col: col,
                row: row
            ))
        }
        layoutGrid = next
    }

    public func addOrUpdateManualGridNode(
        existingID: String?,
        displayName: String,
        platform: PeerPlatform,
        host: String,
        portString: String,
        col: Int,
        row: Int
    ) {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort = UInt16(portString.trimmingCharacters(in: .whitespacesAndNewlines)) ?? NetworkManager.defaultPort

        var next = layoutGrid
        if let existingID, let idx = next.nodes.firstIndex(where: { $0.id == existingID }) {
            if !trimmedName.isEmpty { next.nodes[idx].displayName = trimmedName }
            next.nodes[idx].platform = platform
            next.nodes[idx].manualHost = trimmedHost.isEmpty ? nil : trimmedHost
            next.nodes[idx].manualPort = parsedPort
            layoutGrid = next
            return
        }

        if let occ = next.node(atCol: col, row: row) {
            if occ.id == LayoutGridConfiguration.localNodeID { return }
            next.removeNode(id: occ.id)
        }
        let id = "manual-\(UUID().uuidString.prefix(8))"
        let finalName = trimmedName.isEmpty ? (trimmedHost.isEmpty ? "新设备" : trimmedHost) : trimmedName
        next.nodes.append(GridScreenNode(
            id: id,
            displayName: finalName,
            platform: platform,
            col: col,
            row: row,
            manualHost: trimmedHost.isEmpty ? nil : trimmedHost,
            manualPort: parsedPort
        ))
        layoutGrid = next
    }

    public func connectGridNode(_ node: GridScreenNode) {
        guard node.id != LayoutGridConfiguration.localNodeID else { return }
        if let peer = discoveredPeers.first(where: {
            $0.deviceID == node.id || $0.deviceName.caseInsensitiveCompare(node.displayName) == .orderedSame
        }) {
            connect(to: peer)
            return
        }
        if let host = node.manualHost, !host.isEmpty {
            let portStr = "\(node.manualPort ?? NetworkManager.defaultPort)"
            connectManual(host: host, portString: portStr)
            return
        }
        lastStatusNotice = "未在局域网自动发现「\(node.displayName)」，请双击该屏幕填写对方 IP 后连接"
    }

    public func resetGridLayout() {
        layoutGrid = LayoutGridConfiguration.defaultConfig(localName: localDeviceName, localPlatform: .macos)
    }

    public func restoreDefaultGridLayout() {
        var next = LayoutGridConfiguration.defaultConfig(localName: localDeviceName, localPlatform: .macos)
        for peer in connectedPeers {
            next.upsertPeerNode(deviceID: peer.deviceID, name: peer.deviceName, platform: peer.platform)
        }
        layoutGrid = next
    }

    // MARK: - 目录选择与文件/剪贴板操作

    public func chooseDropDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "设为文件接收目录"
        panel.directoryURL = dropDirectoryURL
        if panel.runModal() == .OK, let url = panel.url {
            dropDirectoryURL = url
            defaults.set(url.path, forKey: Keys.dropDirectoryPath)
            fileTransferEngine.updateDropDirectory(url)
        }
    }

    public func resetDropDirectoryToDefault() {
        let def = Self.defaultDropDirectory()
        dropDirectoryURL = def
        defaults.removeObject(forKey: Keys.dropDirectoryPath)
        fileTransferEngine.updateDropDirectory(def)
    }

    public func openDropDirectoryInFinder() {
        try? FileManager.default.createDirectory(at: dropDirectoryURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dropDirectoryURL)
    }

    public func chooseScreenshotSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "设为截图保存目录"
        panel.directoryURL = screenshotSaveDirectoryURL
        if panel.runModal() == .OK, let url = panel.url {
            screenshotSaveDirectoryURL = url
            defaults.set(url.path, forKey: Keys.screenshotSaveDirectoryPath)
            screenshotManager.defaultSaveDirectoryURL = url
        }
    }

    public func resetScreenshotDirectoryToDefault() {
        let def = ScreenshotManager.defaultScreenshotDirectory()
        screenshotSaveDirectoryURL = def
        defaults.removeObject(forKey: Keys.screenshotSaveDirectoryPath)
        screenshotManager.defaultSaveDirectoryURL = def
    }

    public func openScreenshotSaveDirectoryInFinder() {
        try? FileManager.default.createDirectory(at: screenshotSaveDirectoryURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(screenshotSaveDirectoryURL)
    }

    public func pickAndSendFiles(toPeerID: String? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "局域网发送"
        if panel.runModal() == .OK {
            sendDroppedFiles(panel.urls, toPeerID: toPeerID ?? selectedTransferTargetPeerID)
        }
    }

    public func sendDroppedFiles(_ urls: [URL], toPeerID: String? = nil, cleanupDirectory: URL? = nil) {
        guard !connectedPeers.isEmpty else {
            if let cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
            lastStatusNotice = "尚未连接任何对端设备，无法发送文件"
            return
        }
        let targetID = toPeerID ?? selectedTransferTargetPeerID ?? connectedPeers.first?.deviceID
        do {
            _ = try fileTransferEngine.enqueueSend(
                urls: urls,
                purpose: .dropZone,
                targetPeerID: targetID,
                cleanupDirectory: cleanupDirectory
            )
            lastStatusNotice = nil
        } catch {
            if let cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
            lastStatusNotice = "发起传输失败: \(error.localizedDescription)"
        }
    }

    public func syncClipboardNow() {
        guard !connectedPeers.isEmpty else {
            lastStatusNotice = "尚未连接对端设备"
            return
        }
        if pushClipboardIfChanged(force: true) {
            lastStatusNotice = "已立即同步当前剪贴板到所有已连接设备"
        } else {
            lastStatusNotice = "当前剪贴板无文本、图片或文件可同步"
        }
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
            let target = activeControlledPeerID ?? connectedPeers.first?.deviceID
            activeControlledPeerID = nil
            fastRoutingState.setActiveControlledPeerID(nil)
            networkManager.setActiveHIDTargetPeerID(nil)
            inputCapture.setControllingRemote(false)
            if let target {
                networkManager.send(.leaveRemote(normalizedPos: 0.5), to: target)
            }
        }
        if case .controlledByPeer = kvmRole {
            activeControllerPeerID = nil
            activeIncomingReturnEdge = nil
            setFastControllerPeerID(nil)
            resetRemoteDragState()
            inputCapture.setBeingControlledByRemote(false)
            inputInjector.endRemoteSession()
        }
        kvmRole = .idle
        DiagnosticLogger.shared.info("kvm.cross", "强制切回本机控制")
        pushClipboardIfChanged()
    }

    // MARK: - 拓扑计算与内部联动

    private func connectedIDSet() -> Set<String> {
        Set(connectedPeers.map(\.deviceID))
    }

    private func peerForEdge(_ edge: ScreenEdge) -> ConnectedPeerInfo? {
        if activeIncomingReturnEdge == edge,
           let controllerID = activeControllerPeerID,
           let matched = connectedPeers.first(where: { $0.deviceID == controllerID }) {
            return matched
        }
        if let node = layoutGrid.neighbor(of: LayoutGridConfiguration.localNodeID, towards: edge),
           let matched = connectedPeers.first(where: { $0.deviceID == node.id }) {
            return matched
        }
        if let mappedID = lastIncomingPeerByEdge[edge],
           let matched = connectedPeers.first(where: { $0.deviceID == mappedID }) {
            return matched
        }
        if edge == edgeTowardsPeer, connectedPeers.count == 1 {
            return connectedPeers.first
        }
        return nil
    }

    private func syncPeerEdgeConfigsToConnectedPeers() {
        guard !isApplyingRemoteEdgeSync, !connectedPeers.isEmpty else { return }
        let activeIDs = connectedIDSet()
        lastSentEdgeConfigByPeer = lastSentEdgeConfigByPeer.filter { activeIDs.contains($0.key) }

        for edge in ScreenEdge.allCases {
            if let peer = peerForEdge(edge) {
                if lastSentEdgeConfigByPeer[peer.deviceID] != edge {
                    lastSentEdgeConfigByPeer[peer.deviceID] = edge
                    networkManager.send(.peerEdgeConfig(edgeTowardsPeer: edge), to: peer.deviceID)
                }
            }
        }
    }

    private func resetRemoteDragState() {
        isRemoteDraggingFiles = false
        cachedRemoteDragURLs = []
        activeRemoteDropEdge = nil
        remoteDragLastChangeCount = NSPasteboard(name: .drag).changeCount
    }

    private func syncInputCaptureLocalEdges() {
        let activeIDs = connectedIDSet()
        var mask = layoutGrid.exitEdgesMask(for: LayoutGridConfiguration.localNodeID, activeIDs: activeIDs)
        if mask == 0, !connectedPeers.isEmpty {
            mask = edgeTowardsPeer.bitMask
        }
        inputCapture.activeLocalEdgesMask = mask

        var relayMask: UInt8 = 0
        var edgeTargets: [ScreenEdge: FastPeerTarget] = [:]
        for edge in ScreenEdge.allCases where (mask & edge.bitMask) != 0 {
            if let peer = peerForEdge(edge) {
                if peer.protocolVersion >= 3 {
                    relayMask |= edge.bitMask
                }
                let targetMask = layoutGrid.exitEdgesMask(for: peer.deviceID, activeIDs: activeIDs)
                edgeTargets[edge] = FastPeerTarget(
                    peerID: peer.deviceID,
                    protocolVersion: peer.protocolVersion,
                    exitEdgesMask: targetMask
                )
            }
        }
        inputCapture.seamlessRelayEdgesMask = relayMask
        var peerPlatforms: [String: PeerPlatform] = [:]
        var relayNeighbors: [String: [ScreenEdge: FastPeerTarget]] = [:]
        for peer in connectedPeers {
            peerPlatforms[peer.deviceID] = peer.platform
            var peerRelays: [ScreenEdge: FastPeerTarget] = [:]
            for edge in ScreenEdge.allCases {
                if let nextNode = layoutGrid.neighbor(of: peer.deviceID, towards: edge),
                   nextNode.id != LayoutGridConfiguration.localNodeID,
                   nextNode.id != peer.deviceID,
                   let nextPeer = connectedPeers.first(where: { $0.deviceID == nextNode.id }) {
                    let nextMask = layoutGrid.exitEdgesMask(for: nextPeer.deviceID, activeIDs: activeIDs)
                    peerRelays[edge] = FastPeerTarget(
                        peerID: nextPeer.deviceID,
                        protocolVersion: nextPeer.protocolVersion,
                        exitEdgesMask: nextMask
                    )
                }
            }
            if !peerRelays.isEmpty {
                relayNeighbors[peer.deviceID] = peerRelays
            }
        }
        fastRoutingState.updateSnapshot(
            edgeTargets: edgeTargets,
            peerPlatforms: peerPlatforms,
            relayNeighbors: relayNeighbors
        )
    }

    private func persistLayoutGrid() {
        if let data = try? JSONEncoder().encode(layoutGrid) {
            defaults.set(data, forKey: Keys.layoutGridJSON)
        }
    }

    @discardableResult
    private func pushClipboardIfChanged(force: Bool = false) -> Bool {
        guard !connectedPeers.isEmpty else { return false }
        if !force && !isClipboardSyncEnabled {
            return false
        }
        return clipboardBridge.syncChangesToPeerIfNeeded(
            force: force,
            sendText: { [weak self] text in
                let byteLen = text.utf8.count
                DiagnosticLogger.shared.recordClipboardSync(bytes: byteLen)
                DiagnosticLogger.shared.info("clipboard", "发送剪贴板文本: bytes=\(byteLen)")
                self?.networkManager.broadcast(.clipboardText(text))
            },
            sendImagePNG: { [weak self] pngData in
                DiagnosticLogger.shared.recordClipboardSync(bytes: pngData.count)
                DiagnosticLogger.shared.info("clipboard", "发送剪贴板图片: bytes=\(pngData.count)")
                self?.networkManager.broadcast(.clipboardImagePNG(pngData))
            },
            sendFiles: { [weak self] fileURLs in
                guard let self else { return }
                DiagnosticLogger.shared.info("clipboard", "发送剪贴板文件: count=\(fileURLs.count)")
                for peer in self.connectedPeers {
                    _ = try? self.fileTransferEngine.enqueueSend(
                        urls: fileURLs,
                        purpose: .clipboardSync,
                        targetPeerID: peer.deviceID
                    )
                }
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
        case .dragRelay:
            break
        }
    }

    private func upsertTransferRecord(_ record: TransferProgressRecord) {
        if let idx = transferRecords.firstIndex(where: { $0.id == record.id }) {
            let prevStatus = transferRecords[idx].status
            transferRecords[idx] = record
            if prevStatus != record.status {
                logTransferStatusTransition(record)
            }
        } else {
            transferRecords.insert(record, at: 0)
            logTransferStatusTransition(record)
        }
        if record.direction == .receiving && record.purpose == .dragRelay {
            switch record.status {
            case .inProgress:
                dragRelayController.updateProgress(
                    batchID: record.id,
                    completedBytes: record.completedBytes,
                    totalBytes: record.totalBytes
                )
            case .completed:
                DiagnosticLogger.shared.info("drag.relay", "接力文件接收完成，准备发起系统原生拖拽: id=\(record.id.prefix(8)) count=\(record.savedURLs.count)")
                dragRelayController.completeTransfer(batchID: record.id, urls: record.savedURLs)
            case .failed(let reason):
                dragRelayController.failTransfer(batchID: record.id, reason: reason)
                inputInjector.isDragRelayReceiving = false
                inputCapture.isDestinationDragRelayWaitingLocalRelease = false
            }
        }
        syncRuntimeDiagSnapshot()
    }

    private func logTransferStatusTransition(_ record: TransferProgressRecord) {
        switch record.status {
        case .completed:
            DiagnosticLogger.shared.info(
                "transfer",
                "文件传输完成: dir=\(record.direction.rawValue) saved=\(record.savedURLs.count) bytes=\(record.totalBytes)"
            )
        case .failed(let reason):
            DiagnosticLogger.shared.warn(
                "transfer",
                "文件传输失败: dir=\(record.direction.rawValue) bytes=\(record.totalBytes) err=\(reason)"
            )
        case .inProgress:
            break
        }
    }

    private func resetKVMAndTransfers(reason: String) {
        inputCapture.isConnected = false
        inputCapture.isDestinationDragRelayWaitingLocalRelease = false
        inputCapture.setLocalDestinationNativeDragActive(false)
        inputCapture.setControllingRemote(false)
        inputCapture.setBeingControlledByRemote(false)
        inputInjector.isDragRelayReceiving = false
        inputInjector.endRemoteSession(parkCursor: false)
        edgeDropPanel.hidePanel()
        dragRelayController.cancel(batchID: nil)
        activeControlledPeerID = nil
        activeControllerPeerID = nil
        activeIncomingReturnEdge = nil
        lastIncomingPeerByEdge.removeAll()
        lastSentEdgeConfigByPeer.removeAll()
        resetRemoteDragState()
        fastRoutingState.resetAllControlState()
        networkManager.setActiveHIDTargetPeerID(nil)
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
            self.syncRuntimeDiagSnapshot()
        }
    }

    nonisolated public func networkManager(_ manager: NetworkManager, didUpdateDiscoveredPeers peers: [DiscoveredPeer]) {
        Task { @MainActor in
            self.discoveredPeers = peers
            self.syncRuntimeDiagSnapshot()
        }
    }

    nonisolated public func networkManager(_ manager: NetworkManager, didUpdateConnectedPeers peers: [ConnectedPeerInfo]) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                defer { self.syncRuntimeDiagSnapshot() }
                let currentIDs = Set(peers.map(\.deviceID))
                let newlyConnected = peers.filter { !self.knownConnectedPeerIDs.contains($0.deviceID) }
                let droppedIDs = self.knownConnectedPeerIDs.subtracting(currentIDs)
                self.knownConnectedPeerIDs = currentIDs

                self.connectedPeers = peers
                self.trustedPeers = self.networkManager.trustedStore.allPeers()
                let hasConnected = !peers.isEmpty
                self.inputCapture.isConnected = hasConnected
                self.screenshotManager.isConnectedToPeer = hasConnected

                if hasConnected {
                    for droppedID in droppedIDs {
                        self.fileTransferEngine.cancelTransfers(forPeer: droppedID, reason: "对端设备已断开连接")
                    }
                    var nextGrid = self.layoutGrid
                    var gridChanged = false
                    for peer in peers {
                        if let existing = nextGrid.node(withID: peer.deviceID) {
                            if existing.displayName != peer.deviceName || existing.platform != peer.platform {
                                nextGrid.upsertPeerNode(deviceID: peer.deviceID, name: peer.deviceName, platform: peer.platform)
                                gridChanged = true
                            }
                        } else if let manualMatch = nextGrid.nodes.first(where: {
                            $0.id.hasPrefix("manual-") && $0.displayName.caseInsensitiveCompare(peer.deviceName) == .orderedSame
                        }) {
                            nextGrid.nodes.removeAll { $0.id == manualMatch.id }
                            nextGrid.nodes.append(GridScreenNode(
                                id: peer.deviceID,
                                displayName: peer.deviceName,
                                platform: peer.platform,
                                col: manualMatch.col,
                                row: manualMatch.row,
                                manualHost: manualMatch.manualHost,
                                manualPort: manualMatch.manualPort
                            ))
                            gridChanged = true
                        } else {
                            nextGrid.upsertPeerNode(
                                deviceID: peer.deviceID,
                                name: peer.deviceName,
                                platform: peer.platform,
                                preferredEdge: self.edgeTowardsPeer
                            )
                            gridChanged = true
                        }
                    }
                    if gridChanged {
                        self.layoutGrid = nextGrid
                    } else {
                        self.syncInputCaptureLocalEdges()
                    }
                    for newPeer in newlyConnected {
                        self.lastSentEdgeConfigByPeer.removeValue(forKey: newPeer.deviceID)
                    }
                    self.syncPeerEdgeConfigsToConnectedPeers()
                } else {
                    self.syncInputCaptureLocalEdges()
                }

                if let controllingID = self.activeControlledPeerID,
                   !peers.contains(where: { $0.deviceID == controllingID }) {
                    self.forceReturnLocalControl()
                }
                if let controllerID = self.activeControllerPeerID,
                   !peers.contains(where: { $0.deviceID == controllerID }) {
                    self.forceReturnLocalControl()
                }
            }
        }
    }

    nonisolated public func networkManager(_ manager: NetworkManager, didChangeSessionState state: NetworkSessionState) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.sessionState = state
                switch state {
                case .connected:
                    self.clipboardBridge.markCurrentAsHandled()
                    self.lastStatusNotice = nil

                case .idle:
                    if self.connectedPeers.isEmpty {
                        self.resetKVMAndTransfers(reason: "对端已断开连接")
                    }

                case .error(let message):
                    if self.connectedPeers.isEmpty {
                        self.resetKVMAndTransfers(reason: message)
                    }

                case .connecting, .awaitingPairing:
                    break
                }
            }
        }
    }

    nonisolated public func networkManager(_ manager: NetworkManager, didReceiveMessage message: WireMessage, fromPeer peerID: String) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.handleIncomingWireMessage(message, fromPeer: peerID)
            }
        }
    }

    nonisolated public func networkManager(_ manager: NetworkManager, didEncounterError message: String, forPeer peerID: String?) {
        Task { @MainActor in
            self.lastStatusNotice = message
        }
    }

    private func handleIncomingWireMessage(_ message: WireMessage, fromPeer peerID: String) {
        let senderPeer = connectedPeers.first { $0.deviceID == peerID }
        let senderName = senderPeer?.deviceName ?? "对端设备"

        switch message {
        case .peerEdgeConfig(let peerEdge):
            let localEdge = peerEdge.opposite
            lastIncomingPeerByEdge[localEdge] = peerID
            isApplyingRemoteEdgeSync = true
            var updatedGrid = layoutGrid
            updatedGrid.placePeer(
                peerID,
                name: senderName,
                platform: senderPeer?.platform ?? .macos,
                onEdgeOfLocal: localEdge
            )
            layoutGrid = updatedGrid
            if connectedPeers.count <= 1 {
                edgeTowardsPeer = localEdge
            } else {
                syncInputCaptureLocalEdges()
            }
            isApplyingRemoteEdgeSync = false

        case .enterRemote(let returnEdge, let normalizedPos):
            activateIncomingControlSession(
                fromPeerID: peerID,
                senderPeer: senderPeer,
                senderName: senderName,
                returnEdge: returnEdge,
                exitEdgesMask: returnEdge.bitMask,
                isMultiProtocol: false,
                normalizedPos: normalizedPos
            )

        case .enterRemoteMulti(let returnEdge, let exitEdgesMask, let normalizedPos):
            activateIncomingControlSession(
                fromPeerID: peerID,
                senderPeer: senderPeer,
                senderName: senderName,
                returnEdge: returnEdge,
                exitEdgesMask: exitEdgesMask,
                isMultiProtocol: true,
                normalizedPos: normalizedPos
            )

        case .leaveRemote(let normalizedPos):
            if case .controllingPeer = kvmRole {
                let backEdge = returnLocalEdgeForPeer(peerID)
                let bounds = displayGeometry.edgeBounds(for: backEdge)
                let returnPoint = ScreenGeometry.entryPoint(
                    on: backEdge,
                    normalizedOffset: normalizedPos,
                    bounds: bounds,
                    inset: max(8.0, CGFloat(edgeTolerance) + 4.0)
                )
                activeControlledPeerID = nil
                fastRoutingState.setActiveControlledPeerID(nil)
                networkManager.setActiveHIDTargetPeerID(nil)
                lastLocalReturnPoint = returnPoint
                dragRelayController.cancel(batchID: nil)
                inputCapture.setControllingRemote(false, returnPoint: returnPoint)
                kvmRole = .idle
            } else if case .controlledByPeer = kvmRole {
                activeControllerPeerID = nil
                activeIncomingReturnEdge = nil
                setFastControllerPeerID(nil)
                resetRemoteDragState()
                edgeDropPanel.hidePanelIfNotHovered()
                inputCapture.setBeingControlledByRemote(false)
                inputInjector.endRemoteSession()
                kvmRole = .idle
            }

        case .leaveRemoteEdge(let exitEdge, let normalizedPos):
            if case .controllingPeer = kvmRole {
                if let fastNextID = fastRoutingState.consumeFastRelay(fromPeer: peerID, exitEdge: exitEdge),
                   let nextPeer = connectedPeers.first(where: { $0.deviceID == fastNextID }) {
                    activeControlledPeerID = nextPeer.deviceID
                    kvmRole = .controllingPeer(peerName: nextPeer.deviceName)
                    pushClipboardIfChanged()
                    return
                }

                // 检查 A 在 exitEdge 方向的邻居 B：若是另一台在线设备则无缝接力，否则切回本机
                if let nextNode = layoutGrid.neighbor(of: peerID, towards: exitEdge),
                   nextNode.id != LayoutGridConfiguration.localNodeID,
                   nextNode.id != peerID,
                   let nextPeer = connectedPeers.first(where: { $0.deviceID == nextNode.id }) {
                    activeControlledPeerID = nextPeer.deviceID
                    fastRoutingState.setActiveControlledPeerID(nextPeer.deviceID)
                    networkManager.setActiveHIDTargetPeerID(nextPeer.deviceID)
                    kvmRole = .controllingPeer(peerName: nextPeer.deviceName)
                    let mask = layoutGrid.exitEdgesMask(for: nextPeer.deviceID, activeIDs: connectedIDSet())
                    if nextPeer.protocolVersion >= 2 {
                        networkManager.send(
                            .enterRemoteMulti(returnEdge: exitEdge.opposite, exitEdgesMask: mask, normalizedPos: normalizedPos),
                            to: nextPeer.deviceID
                        )
                    } else {
                        networkManager.send(
                            .enterRemote(returnEdge: exitEdge.opposite, normalizedPos: normalizedPos),
                            to: nextPeer.deviceID
                        )
                    }
                    pushClipboardIfChanged()
                    return
                }

                let backEdge = returnLocalEdgeForPeer(peerID)
                let bounds = displayGeometry.edgeBounds(for: backEdge)
                let returnPoint = ScreenGeometry.entryPoint(
                    on: backEdge,
                    normalizedOffset: normalizedPos,
                    bounds: bounds,
                    inset: max(8.0, CGFloat(edgeTolerance) + 4.0)
                )
                activeControlledPeerID = nil
                fastRoutingState.setActiveControlledPeerID(nil)
                networkManager.setActiveHIDTargetPeerID(nil)
                lastLocalReturnPoint = returnPoint
                dragRelayController.cancel(batchID: nil)
                inputCapture.setControllingRemote(false, returnPoint: returnPoint)
                kvmRole = .idle
            } else if case .controlledByPeer = kvmRole {
                activeControllerPeerID = nil
                activeIncomingReturnEdge = nil
                setFastControllerPeerID(nil)
                resetRemoteDragState()
                edgeDropPanel.hidePanelIfNotHovered()
                inputCapture.setBeingControlledByRemote(false)
                inputInjector.endRemoteSession()
                kvmRole = .idle
            }

        case .hidMouseMove, .hidMouseButton, .hidScroll, .hidKey, .hidFlagsChanged:
            inputInjector.handle(message)

        case .clipboardText(let text):
            if isClipboardSyncEnabled {
                DiagnosticLogger.shared.recordClipboardSync(bytes: text.utf8.count)
                DiagnosticLogger.shared.info("clipboard", "收到远端剪贴板文本: bytes=\(text.utf8.count)")
                if clipboardBridge.applyRemoteText(text), connectedPeers.count > 1 {
                    networkManager.broadcast(.clipboardText(text), excludingPeerID: peerID)
                }
            }

        case .clipboardImagePNG(let pngData):
            if isClipboardSyncEnabled {
                DiagnosticLogger.shared.recordClipboardSync(bytes: pngData.count)
                DiagnosticLogger.shared.info("clipboard", "收到远端剪贴板图片: bytes=\(pngData.count)")
                if clipboardBridge.applyRemoteImagePNG(pngData), connectedPeers.count > 1 {
                    networkManager.broadcast(.clipboardImagePNG(pngData), excludingPeerID: peerID)
                }
            }

        case .sharedScreenshot(let pngData, let autoPin):
            clipboardBridge.applyRemoteImagePNG(pngData)
            screenshotManager.handleIncomingSharedScreenshot(
                pngData: pngData,
                autoPin: autoPin && isAutoPinRemoteScreenshotEnabled,
                shouldArchive: isArchiveIncomingScreenshotEnabled,
                archiveDirectory: screenshotSaveDirectoryURL
            )

        case .transferManifest, .transferChunk, .transferItemFinish, .transferBatchComplete, .transferError:
            fileTransferEngine.handleIncomingMessage(
                message,
                senderPeerID: peerID,
                senderSubfolder: isSubfolderPerPeerEnabled ? senderName : nil
            )

        case .dragRelayStart(let batchID, let topLevelNames, let totalBytes):
            let isControlledNow = (kvmRole == .controlledByPeer(peerName: senderName) || activeControllerPeerID == peerID)
            let isLocalPhysical = !isControlledNow
            let initialPoint: CGPoint
            if isControlledNow {
                inputInjector.isDragRelayReceiving = true
                initialPoint = inputInjector.currentCursorPoint
            } else {
                inputCapture.isDestinationDragRelayWaitingLocalRelease = true
                initialPoint = lastLocalReturnPoint ?? (CGEvent(source: nil)?.location ?? displayGeometry.mainDisplayBounds.origin)
                lastLocalReturnPoint = nil
            }
            DiagnosticLogger.shared.info(
                "drag.relay",
                "收到接力起点: id=\(batchID.prefix(8)) files=\(topLevelNames.count) bytes=\(totalBytes) localHold=\(isLocalPhysical)"
            )
            dragRelayController.beginReceiving(
                batchID: batchID,
                topLevelNames: topLevelNames,
                totalBytes: totalBytes,
                atQuartzPoint: initialPoint,
                isLocalPhysicalHold: isLocalPhysical
            )

        case .dragRelayCancel(let batchID):
            dragRelayController.cancel(batchID: batchID)
            inputInjector.isDragRelayReceiving = false
            inputCapture.isDestinationDragRelayWaitingLocalRelease = false
            inputCapture.setLocalDestinationNativeDragActive(false)

        case .handshakeHello, .pairingDecision:
            break
        }
    }

    private func activateIncomingControlSession(
        fromPeerID peerID: String,
        senderPeer: ConnectedPeerInfo?,
        senderName: String,
        returnEdge: ScreenEdge,
        exitEdgesMask: UInt8,
        isMultiProtocol: Bool,
        normalizedPos: Double
    ) {
        let trusted = InputCapture.hasAccessibilityPermission()
        hasAccessibilityPermission = trusted
        fastRoutingState.setAccessibility(trusted)
        let activationDecision = fastRoutingState.consumeFastIncoming(peerID: peerID)
        if activationDecision == .cancelledBeforeMainActor {
            // 该快路径入向在主线程激活前就已退出，直接丢弃，严禁重新启动从机光标
            return
        }
        let didFastStart = (activationDecision == .alreadyStartedOnFastPath)
        guard trusted else {
            fastRoutingState.clearFastIncomingIfMatches(peerID)
            inputCapture.setBeingControlledByRemote(false)
            inputInjector.endRemoteSession()
            networkManager.send(.leaveRemote(normalizedPos: normalizedPos), to: peerID)
            lastStatusNotice = "收到来自「\(senderName)」的跨屏控制请求，但本机尚未开启「辅助功能」权限！请前往系统设置开启"
            if !hasPromptedAccessibilityOnRemoteRequest {
                hasPromptedAccessibilityOnRemoteRequest = true
                InputCapture.requestAccessibilityPermission()
            }
            return
        }
        activeControlledPeerID = nil
        fastRoutingState.setActiveControlledPeerID(nil)
        activeControllerPeerID = peerID
        activeIncomingReturnEdge = returnEdge
        lastIncomingPeerByEdge[returnEdge] = peerID
        setFastControllerPeerID(peerID)
        networkManager.setActiveHIDTargetPeerID(nil)
        inputCapture.setControllingRemote(false)
        inputInjector.seamlessRelayExitMask = (senderPeer?.protocolVersion ?? 2) >= 3 ? returnEdge.bitMask : 0
        edgeDropPanel.hidePanel()
        resetRemoteDragState()

        if layoutGrid.neighbor(of: LayoutGridConfiguration.localNodeID, towards: returnEdge)?.id != peerID {
            isApplyingRemoteEdgeSync = true
            var updatedGrid = layoutGrid
            updatedGrid.placePeer(
                peerID,
                name: senderName,
                platform: senderPeer?.platform ?? .macos,
                onEdgeOfLocal: returnEdge
            )
            layoutGrid = updatedGrid
            if connectedPeers.count <= 1 {
                edgeTowardsPeer = returnEdge
            } else {
                syncInputCaptureLocalEdges()
            }
            isApplyingRemoteEdgeSync = false
        }
        if !didFastStart {
            inputInjector.remotePlatform = senderPeer?.platform ?? .macos
            inputCapture.setBeingControlledByRemote(true)
            inputInjector.beginRemoteSession(
                returnEdge: returnEdge,
                exitEdgesMask: exitEdgesMask,
                isMultiProtocol: isMultiProtocol,
                normalizedOffset: normalizedPos
            )
        }
        kvmRole = .controlledByPeer(peerName: senderName)
    }

    private func returnLocalEdgeForPeer(_ peerID: String) -> ScreenEdge {
        for edge in ScreenEdge.allCases {
            if let nb = layoutGrid.neighbor(of: LayoutGridConfiguration.localNodeID, towards: edge),
               nb.id == peerID {
                return edge
            }
        }
        return edgeTowardsPeer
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

    nonisolated public func notifyBulkChunkReady(forPeer peerID: String?) {
        networkManager.notifyBulkAvailable(forPeer: peerID)
    }
}

// MARK: - InputCaptureDelegate

extension AppCoordinator: InputCaptureDelegate {
    public func inputCaptureDidCrossToRemote(edge: ScreenEdge, normalizedOffset: Double) {
        guard let targetPeer = peerForEdge(edge) else {
            fastRoutingState.clearFastCross()
            inputCapture.setControllingRemote(false)
            return
        }
        let alreadySentOnTap = fastRoutingState.consumeFastCross(peerID: targetPeer.deviceID)
        dragRelayController.cancel(batchID: nil)
        inputCapture.isDestinationDragRelayWaitingLocalRelease = false
        inputCapture.setLocalDestinationNativeDragActive(false)
        lastLocalReturnPoint = nil
        activeControlledPeerID = targetPeer.deviceID
        fastRoutingState.setActiveControlledPeerID(targetPeer.deviceID)
        if !alreadySentOnTap {
            networkManager.setActiveHIDTargetPeerID(targetPeer.deviceID)
        }
        inputCapture.setControllingRemote(true)
        kvmRole = .controllingPeer(peerName: targetPeer.deviceName)
        DiagnosticLogger.shared.info(
            "kvm.cross",
            "主动切入对端: edge=\(edge.rawValue) peer=\(targetPeer.deviceName)(\(targetPeer.deviceID.prefix(8))) fastPath=\(alreadySentOnTap)"
        )

        if !alreadySentOnTap {
            let mask = layoutGrid.exitEdgesMask(for: targetPeer.deviceID, activeIDs: connectedIDSet())
            if targetPeer.protocolVersion >= 2 {
                networkManager.send(
                    .enterRemoteMulti(returnEdge: edge.opposite, exitEdgesMask: mask, normalizedPos: normalizedOffset),
                    to: targetPeer.deviceID
                )
            } else {
                networkManager.send(
                    .enterRemote(returnEdge: edge.opposite, normalizedPos: normalizedOffset),
                    to: targetPeer.deviceID
                )
            }
        }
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
        networkManager.sendActiveHID(message)
    }

    public func inputCapture(_ capture: InputCapture, didUpdateEdgeDragHover edge: ScreenEdge?, nearPoint: CGPoint, isNearEdge: Bool) {
        if isNearEdge, let edge, let target = peerForEdge(edge) {
            edgeDropTargetPeerID = target.deviceID
            edgeDropPanel.showPanel(
                on: edge,
                nearQuartzPoint: nearPoint,
                displayGeometry: displayGeometry,
                targetDeviceName: target.deviceName
            )
        } else {
            edgeDropTargetPeerID = nil
            edgeDropPanel.hidePanel()
        }
    }

    public func inputCaptureDidEndFileDrag(_ capture: InputCapture) {
        if !edgeDropPanel.isDragHovering {
            edgeDropTargetPeerID = nil
        }
        edgeDropPanel.hidePanelIfNotHovered()
    }

    public func inputCaptureDidObserveLocalClipboardActivity() {
        pushClipboardIfChanged()
    }

    public func inputCapture(_ capture: InputCapture, didCrossToRemoteWithFileDragOn edge: ScreenEdge, normalizedOffset: Double, urls: [URL]) {
        guard let target = peerForEdge(edge) else { return }
        let finalURLs = urls.isEmpty ? InputCapture.resolveDraggedFileURLs(from: NSPasteboard(name: .drag)) : urls
        guard !finalURLs.isEmpty else { return }
        let staged = EdgeDropPanel.stageFileURLsForOutgoing(finalURLs)
        startOutgoingDragRelay(urls: staged.urls, cleanupDirectory: staged.cleanupDir, toPeerID: target.deviceID)
    }

    public func inputCapture(_ capture: InputCapture, didHitEdgeWithPromisedFileDragOn edge: ScreenEdge, at point: CGPoint, normalizedOffset: Double) {
        guard let target = peerForEdge(edge) else { return }
        let targetPeerID = target.deviceID
        edgeDropPanel.showStealthCapture(
            on: edge,
            atQuartzPoint: point,
            displayGeometry: displayGeometry,
            onEntered: {
                Self.postInjectedLocalLeftMouseUp(at: point)
            },
            onCaptured: { [weak self] capturedURLs, cleanupDir in
                guard let self else {
                    if let cleanupDir {
                        try? FileManager.default.removeItem(at: cleanupDir)
                    }
                    return
                }
                guard !capturedURLs.isEmpty else { return }
                self.inputCapture.enterRemoteHoldingLeftButton(edge: edge, normalizedOffset: normalizedOffset)
                self.startOutgoingDragRelay(urls: capturedURLs, cleanupDirectory: cleanupDir, toPeerID: targetPeerID)
            }
        )
        Self.postInjectedLocalLeftMouseDraggedNudge(at: point)
    }

    public func inputCapture(_ capture: InputCapture, didMoveLocalDestinationDragRelayTo point: CGPoint) {
        dragRelayController.updateCursor(quartzPoint: point)
    }

    public func inputCaptureDidReleaseLocalDestinationDragRelay(_ capture: InputCapture) {
        inputCapture.isDestinationDragRelayWaitingLocalRelease = false
        dragRelayController.handleButtonReleased()
    }

    public func inputCaptureDidCancelLocalDestinationDragRelay(_ capture: InputCapture) {
        inputCapture.isDestinationDragRelayWaitingLocalRelease = false
        dragRelayController.cancel(batchID: nil)
    }

    private func startOutgoingDragRelay(urls: [URL], cleanupDirectory: URL?, toPeerID targetID: String) {
        let batchID = UUID().uuidString
        let topNames = urls.map { $0.lastPathComponent }
        let estimatedBytes: UInt64 = urls.reduce(0) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + UInt64(max(0, size))
        }
        DiagnosticLogger.shared.info("drag.relay", "发起跨屏接力发送: id=\(batchID.prefix(8)) files=\(topNames.count) bytes=\(estimatedBytes)")
        networkManager.send(
            .dragRelayStart(batchID: batchID, topLevelNames: topNames, totalBytes: estimatedBytes),
            to: targetID
        )
        do {
            _ = try fileTransferEngine.enqueueSend(
                urls: urls,
                purpose: .dragRelay,
                targetPeerID: targetID,
                cleanupDirectory: cleanupDirectory,
                batchID: batchID
            )
            lastStatusNotice = nil
        } catch {
            networkManager.send(.dragRelayCancel(batchID: batchID), to: targetID)
            if let cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
            lastStatusNotice = "接力拖拽失败: \(error.localizedDescription)"
        }
    }

    private static func postInjectedLocalLeftMouseDraggedNudge(at point: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let ev = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left) {
            ev.setIntegerValueField(.eventSourceUserData, value: InputInjector.injectedEventMagic)
            ev.setDoubleValueField(.mouseEventDeltaX, value: 0)
            ev.setDoubleValueField(.mouseEventDeltaY, value: 0)
            ev.post(tap: .cghidEventTap)
        }
    }

    private static func postInjectedLocalLeftMouseUp(at point: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let ev = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            ev.setIntegerValueField(.eventSourceUserData, value: InputInjector.injectedEventMagic)
            ev.post(tap: .cghidEventTap)
        }
    }
}

// MARK: - InputInjectorDelegate

extension AppCoordinator: InputInjectorDelegate {
    public func inputInjector(
        _ injector: InputInjector,
        didCrossExitEdge edge: ScreenEdge,
        isMultiProtocol: Bool,
        normalizedOffset: Double,
        previousCursorPoint: CGPoint,
        parkedHidePoint: CGPoint
    ) {
        let controllerID = activeControllerPeerID ?? connectedPeers.first?.deviceID
        activeControllerPeerID = nil
        activeIncomingReturnEdge = nil
        setFastControllerPeerID(nil)
        resetRemoteDragState()
        edgeDropPanel.hidePanelIfNotHovered()
        inputCapture.setBeingControlledByRemote(false)
        inputCapture.showSlaveExitCursorShield(from: previousCursorPoint, at: parkedHidePoint)
        kvmRole = .idle
        DiagnosticLogger.shared.info("kvm.cross", "从机退回出口: exitEdge=\(edge.rawValue) multi=\(isMultiProtocol)")
        if let controllerID {
            if isMultiProtocol {
                networkManager.send(.leaveRemoteEdge(exitEdge: edge, normalizedPos: normalizedOffset), to: controllerID)
            } else {
                networkManager.send(.leaveRemote(normalizedPos: normalizedOffset), to: controllerID)
            }
        }
        pushClipboardIfChanged()
    }

    public func inputInjectorDidObserveRemoteCopyActivity() {
        pushClipboardIfChanged()
    }

    public func inputInjectorDidTriggerScreenshot() {
        beginScreenshotCapture()
    }

    public func inputInjector(_ injector: InputInjector, didUpdateRemoteDragPoint point: CGPoint, exitEdgesMask: UInt8) {
        guard isEdgeDropEnabled, !connectedPeers.isEmpty else { return }

        let dragPasteboard = NSPasteboard(name: .drag)
        let currentCount = dragPasteboard.changeCount
        if currentCount != remoteDragLastChangeCount {
            remoteDragLastChangeCount = currentCount
            let resolved = InputCapture.resolveDraggedFileURLs(from: dragPasteboard)
            let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
            let hasPromise = dragPasteboard.availableType(from: promiseTypes) != nil
            cachedRemoteDragURLs = resolved
            isRemoteDraggingFiles = !resolved.isEmpty || hasPromise
            inputInjector.setRemoteDragHasFiles(isRemoteDraggingFiles)
        }
        guard isRemoteDraggingFiles else { return }

        // 无缝接力启用的边缘不再弹出旧版 EdgeDropPanel 大条
        if isSeamlessDragRelayEnabled {
            let effectiveFallbackMask = (exitEdgesMask | (activeIncomingReturnEdge?.bitMask ?? 0)) & ~(activeIncomingReturnEdge?.bitMask ?? 0)
            if effectiveFallbackMask == 0 {
                return
            }
        }

        let effectiveMask = exitEdgesMask | (activeIncomingReturnEdge?.bitMask ?? 0)
        if let activeEdge = activeRemoteDropEdge {
            let bounds = displayGeometry.edgeBounds(for: activeEdge)
            if (effectiveMask & activeEdge.bitMask) == 0 || !ScreenGeometry.isNearEdge(
                point: point,
                bounds: bounds,
                edge: activeEdge,
                threshold: InputCapture.edgeHideThreshold
            ) {
                activeRemoteDropEdge = nil
                edgeDropTargetPeerID = nil
                edgeDropPanel.hidePanel()
            } else if let target = peerForEdge(activeEdge) {
                edgeDropTargetPeerID = target.deviceID
                let wasVisible = edgeDropPanel.isVisible
                edgeDropPanel.showPanel(
                    on: activeEdge,
                    nearQuartzPoint: point,
                    displayGeometry: displayGeometry,
                    targetDeviceName: target.deviceName
                )
                if !wasVisible {
                    inputInjector.nudgeActiveDragAfterPanelShown()
                }
            }
            return
        }

        // 优先匹配返回主控端的边缘，再按顺位扫描其他连通出口边缘
        var candidates: [ScreenEdge] = []
        if let retEdge = activeIncomingReturnEdge {
            candidates.append(retEdge)
        }
        for edge in ScreenEdge.allCases where edge != activeIncomingReturnEdge {
            candidates.append(edge)
        }

        for candidateEdge in candidates where (effectiveMask & candidateEdge.bitMask) != 0 {
            let bounds = displayGeometry.edgeBounds(for: candidateEdge)
            if ScreenGeometry.isNearEdge(
                point: point,
                bounds: bounds,
                edge: candidateEdge,
                threshold: InputCapture.edgeShowThreshold
            ), let target = peerForEdge(candidateEdge) {
                activeRemoteDropEdge = candidateEdge
                edgeDropTargetPeerID = target.deviceID
                edgeDropPanel.showPanel(
                    on: candidateEdge,
                    nearQuartzPoint: point,
                    displayGeometry: displayGeometry,
                    targetDeviceName: target.deviceName
                )
                inputInjector.nudgeActiveDragAfterPanelShown()
                break
            }
        }
    }

    public func inputInjectorDidEndRemoteDrag(_ injector: InputInjector) {
        resetRemoteDragState()
        if !edgeDropPanel.isDragHovering {
            edgeDropTargetPeerID = nil
        }
        edgeDropPanel.hidePanelIfNotHovered()
    }

    public func inputInjector(_ injector: InputInjector, didUpdateDragRelayCursorPoint point: CGPoint) {
        dragRelayController.updateCursor(quartzPoint: point)
    }

    public func inputInjectorDidReleaseDragRelayButton(_ injector: InputInjector) {
        dragRelayController.handleButtonReleased()
    }

    public func inputInjector(
        _ injector: InputInjector,
        didCrossExitEdgeWithFileDrag edge: ScreenEdge,
        isMultiProtocol: Bool,
        normalizedOffset: Double,
        previousCursorPoint: CGPoint,
        parkedHidePoint: CGPoint
    ) {
        let controllerID = activeControllerPeerID ?? connectedPeers.first?.deviceID
        let urls = cachedRemoteDragURLs.isEmpty
            ? InputCapture.resolveDraggedFileURLs(from: NSPasteboard(name: .drag))
            : cachedRemoteDragURLs

        activeControllerPeerID = nil
        activeIncomingReturnEdge = nil
        setFastControllerPeerID(nil)
        resetRemoteDragState()
        edgeDropPanel.hidePanel()
        inputCapture.setBeingControlledByRemote(false)
        inputCapture.showSlaveExitCursorShield(from: previousCursorPoint, at: parkedHidePoint)
        kvmRole = .idle

        if let controllerID {
            if isMultiProtocol {
                networkManager.send(.leaveRemoteEdge(exitEdge: edge, normalizedPos: normalizedOffset), to: controllerID)
            } else {
                networkManager.send(.leaveRemote(normalizedPos: normalizedOffset), to: controllerID)
            }
            if !urls.isEmpty {
                let staged = EdgeDropPanel.stageFileURLsForOutgoing(urls)
                startOutgoingDragRelay(urls: staged.urls, cleanupDirectory: staged.cleanupDir, toPeerID: controllerID)
            }
        }
    }
}

// MARK: - EdgeDropPanelDelegate

extension AppCoordinator: EdgeDropPanelDelegate {
    public func edgeDropPanel(_ panel: EdgeDropPanel, didReceiveDroppedURLs urls: [URL], cleanupDirectory: URL?) {
        let target = edgeDropTargetPeerID
        edgeDropTargetPeerID = nil
        sendDroppedFiles(urls, toPeerID: target, cleanupDirectory: cleanupDirectory)
    }
}

// MARK: - ScreenshotManagerDelegate

extension AppCoordinator: ScreenshotManagerDelegate {
    public func screenshotManager(_ manager: ScreenshotManager, didCopyImage image: NSImage, pngData: Data) {
        clipboardBridge.applyRemoteImagePNG(pngData, logicalSize: image.size)
        if !connectedPeers.isEmpty, isClipboardSyncEnabled {
            networkManager.broadcast(.clipboardImagePNG(pngData))
            lastStatusNotice = "已复制高清截图到本机与已连接对端剪贴板（可直接 ⌘V / Ctrl+V 粘贴）"
        } else {
            lastStatusNotice = "已复制高清标注截图到剪贴板"
        }
    }

    public func screenshotManager(_ manager: ScreenshotManager, didCopyColorHex hex: String) {
        clipboardBridge.applyRemoteText(hex)
        if !connectedPeers.isEmpty, isClipboardSyncEnabled {
            networkManager.broadcast(.clipboardText(hex))
            lastStatusNotice = "已复制像素色值 \(hex) 到本机与已连接对端剪贴板"
        } else {
            lastStatusNotice = "已复制像素色值 \(hex) 到剪贴板"
        }
    }

    public func screenshotManager(_ manager: ScreenshotManager, didSharePNGToPeer pngData: Data) {
        clipboardBridge.applyRemoteImagePNG(pngData)
        guard !connectedPeers.isEmpty else {
            lastStatusNotice = "尚未连接对端设备，已先将截图复制到本机剪贴板"
            return
        }
        let targetID = selectedTransferTargetPeerID ?? connectedPeers.first?.deviceID
        let peerName = connectedPeers.first { $0.deviceID == targetID }?.deviceName ?? "对端设备"
        networkManager.send(.sharedScreenshot(pngData: pngData, autoPin: true), to: targetID)
        lastStatusNotice = "已将高清截图共享到「\(peerName)」桌面并写入其剪贴板"
    }

    public func screenshotManager(_ manager: ScreenshotManager, didSaveScreenshotToURL url: URL) {
        lastStatusNotice = "截图已保存：\(url.path)"
    }

    public func screenshotManager(_ manager: ScreenshotManager, didSaveArchivedRemoteScreenshot url: URL) {
        lastStatusNotice = "收到对端共享截图，已写入剪贴板并归档至 \(url.lastPathComponent)"
    }

    public func screenshotManager(_ manager: ScreenshotManager, didFailWithMessage message: String) {
        lastStatusNotice = message
    }

    public func screenshotManagerDidUpdatePinCount(_ manager: ScreenshotManager, count: Int) {
        pinnedScreenshotCount = count
    }
}
