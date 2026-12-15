import Darwin
import Foundation
import Network
import SystemConfiguration

/// 断线自动重连指数退避策略（2s -> 4s -> 8s -> 15s 上限）
public enum ReconnectBackoff {
    public static let delaysSeconds: [Int] = [2, 4, 8, 15]

    public static func delaySeconds(forAttempt attempt: Int) -> Int {
        guard !delaysSeconds.isEmpty else { return 2 }
        let clamped = min(max(attempt, 0), delaysSeconds.count - 1)
        return delaysSeconds[clamped]
    }
}

public struct DiscoveredPeer: Identifiable, Equatable, Sendable {
    public let id: String
    public let deviceName: String
    public let deviceID: String?
    public let platform: PeerPlatform
    public let endpoint: NWEndpoint
    public let wiredHost: String?
    public let wiredPort: UInt16?

    public init(
        id: String,
        deviceName: String,
        deviceID: String?,
        platform: PeerPlatform,
        endpoint: NWEndpoint,
        wiredHost: String? = nil,
        wiredPort: UInt16? = nil
    ) {
        self.id = id
        self.deviceName = deviceName
        self.deviceID = deviceID
        self.platform = platform
        self.endpoint = endpoint
        self.wiredHost = wiredHost
        self.wiredPort = wiredPort
    }
}

public struct ConnectedPeerInfo: Identifiable, Equatable, Sendable {
    public var id: String { deviceID }
    public let deviceID: String
    public let deviceName: String
    public let platform: PeerPlatform
    public let protocolVersion: Int
    public let connectionID: UUID
    public let isOutgoing: Bool

    public init(
        deviceID: String,
        deviceName: String,
        platform: PeerPlatform,
        protocolVersion: Int,
        connectionID: UUID,
        isOutgoing: Bool = false
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.platform = platform
        self.protocolVersion = protocolVersion
        self.connectionID = connectionID
        self.isOutgoing = isOutgoing
    }
}

public enum NetworkSessionState: Equatable, Sendable {
    case idle
    case connecting(targetName: String)
    case awaitingPairing(
        remoteDeviceID: String,
        remoteName: String,
        remotePlatform: PeerPlatform,
        remotePublicKey: String,
        pairingCode: String,
        localAccepted: Bool,
        remoteAccepted: Bool
    )
    case connected(remoteDeviceID: String, remoteName: String, remotePlatform: PeerPlatform, remotePublicKey: String)
    case error(String)
}

public protocol NetworkManagerDelegate: AnyObject {
    func networkManager(_ manager: NetworkManager, didUpdateListeningPort port: UInt16?)
    func networkManager(_ manager: NetworkManager, didUpdateDiscoveredPeers peers: [DiscoveredPeer])
    func networkManager(_ manager: NetworkManager, didChangeSessionState state: NetworkSessionState)
    func networkManager(_ manager: NetworkManager, didUpdateConnectedPeers peers: [ConnectedPeerInfo])
    func networkManager(_ manager: NetworkManager, didReceiveMessage message: WireMessage, fromPeer peerID: String)
    func networkManager(_ manager: NetworkManager, didEncounterError message: String, forPeer peerID: String?)
}

/// 多设备局域网发现（Bonjour）+ TCP 监听 + 多对端并发加密组网 + 直通 HID 路由
public final class NetworkManager: @unchecked Sendable {
    public static let defaultPort: UInt16 = 52525
    public static let bonjourServiceType = "_magickvm._tcp"

    public let localIdentity: LocalIdentity
    public let trustedStore: TrustedPeerStore
    public weak var delegate: NetworkManagerDelegate?

    private enum SlotPhase {
        case connecting(targetName: String)
        case awaitingPairing(
            remoteDeviceID: String,
            remoteName: String,
            remotePlatform: PeerPlatform,
            remotePublicKey: String,
            protocolVersion: Int,
            pairingCode: String,
            localAccepted: Bool,
            remoteAccepted: Bool
        )
        case connected(info: ConnectedPeerInfo, publicKey: String)
    }

    private enum OutgoingTarget: Sendable, Equatable {
        case bonjour(deviceID: String?, endpoint: NWEndpoint, name: String, wiredHost: String?, wiredPort: UInt16?)
        case hostPort(deviceID: String?, host: String, port: UInt16, name: String)

        var key: String {
            switch self {
            case .bonjour(let deviceID, let endpoint, _, _, _):
                if let deviceID, !deviceID.isEmpty {
                    return "dev:\(deviceID)"
                }
                return "ep:\(endpoint.debugDescription)"
            case .hostPort(let deviceID, let host, let port, _):
                if let deviceID, !deviceID.isEmpty {
                    return "dev:\(deviceID)"
                }
                return "hp:\(host):\(port)"
            }
        }

        var deviceID: String? {
            switch self {
            case .bonjour(let deviceID, _, _, _, _): return deviceID
            case .hostPort(let deviceID, _, _, _): return deviceID
            }
        }

        var displayName: String {
            switch self {
            case .bonjour(_, _, let name, _, _): return name
            case .hostPort(_, _, _, let name): return name
            }
        }

        func withDeviceID(_ newID: String, name: String? = nil) -> OutgoingTarget {
            switch self {
            case .bonjour(_, let endpoint, let oldName, let wiredHost, let wiredPort):
                return .bonjour(
                    deviceID: newID,
                    endpoint: endpoint,
                    name: name ?? oldName,
                    wiredHost: wiredHost,
                    wiredPort: wiredPort
                )
            case .hostPort(_, let host, let port, let oldName):
                return .hostPort(deviceID: newID, host: host, port: port, name: name ?? oldName)
            }
        }

        func matches(_ other: OutgoingTarget) -> Bool {
            if key == other.key {
                return true
            }
            if let d1 = deviceID, let d2 = other.deviceID, d1 == d2 {
                return true
            }
            switch (self, other) {
            case (.hostPort(_, let h1, let p1, _), .hostPort(_, let h2, let p2, _)):
                return h1 == h2 && p1 == p2
            case (.bonjour(_, let e1, _, _, _), .bonjour(_, let e2, _, _, _)):
                return e1 == e2
            default:
                return false
            }
        }
    }

    private final class PendingReconnect {
        let key: String
        var target: OutgoingTarget
        var attempt: Int
        var timer: DispatchSourceTimer?

        init(key: String, target: OutgoingTarget, attempt: Int) {
            self.key = key
            self.target = target
            self.attempt = attempt
        }

        func cancelTimer() {
            timer?.cancel()
            timer = nil
        }
    }

    private struct PeerSlot {
        let conn: PeerConnection
        var phase: SlotPhase
        var outgoingTarget: OutgoingTarget?
        var wasEverConnected: Bool = false
        var isAutoReconnectAttempt: Bool = false
        var reconnectAttempt: Int = 0
    }

    private let queue = DispatchQueue(label: "com.magickvm.networkmanager", qos: .userInitiated)
    private let fastLock = NSLock()
    private var fastPeerConnections: [String: PeerConnection] = [:]
    private var fastConnToPeerID: [UUID: String] = [:]
    private var _activeHIDTargetPeerID: String?
    private var _fastActiveConnection: PeerConnection?
    private var _onFastHIDMessage: (@Sendable (WireMessage, String) -> Void)?
    private var _onFastSessionControl: (@Sendable (WireMessage, String) -> Void)?
    private var _isAutoReconnectEnabled: Bool = true

    public var isAutoReconnectEnabled: Bool {
        get { fastLock.withLock { _isAutoReconnectEnabled } }
        set {
            fastLock.withLock { _isAutoReconnectEnabled = newValue }
            if !newValue {
                queue.async { [weak self] in
                    guard let self else { return }
                    self.cancelAllReconnectsLocked()
                    self.publishStateLocked()
                }
            }
        }
    }

    public var onFastHIDMessage: (@Sendable (WireMessage, String) -> Void)? {
        get { fastLock.withLock { _onFastHIDMessage } }
        set { fastLock.withLock { _onFastHIDMessage = newValue } }
    }

    public var onFastSessionControl: (@Sendable (WireMessage, String) -> Void)? {
        get { fastLock.withLock { _onFastSessionControl } }
        set { fastLock.withLock { _onFastSessionControl = newValue } }
    }

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var pathMonitor: NWPathMonitor?
    private var lastPathStatus: NWPath.Status?
    private var slots: [UUID: PeerSlot] = [:]
    private var slotOrder: [UUID] = []
    private var pendingReconnects: [String: PendingReconnect] = [:]
    private var discoveredByDeviceID: [String: DiscoveredPeer] = [:]
    private var peerBulkProducer: (@Sendable (String) -> WireMessage?)?
    private var singleBulkProducer: (() -> WireMessage?)?
    private var lastNonConnectedError: String?

    private var sessionState: NetworkSessionState = .idle {
        didSet {
            if sessionState != oldValue {
                delegate?.networkManager(self, didChangeSessionState: sessionState)
            }
        }
    }

    public init(localIdentity: LocalIdentity, trustedStore: TrustedPeerStore) {
        self.localIdentity = localIdentity
        self.trustedStore = trustedStore
    }

    /// 启动局域网监听与 Bonjour 发现（若默认端口被占用，自动回退为系统可用端口）
    public func start(preferredPort: UInt16 = NetworkManager.defaultPort) {
        queue.async {
            self.startListener(port: NWEndpoint.Port(rawValue: preferredPort) ?? .any, allowFallbackToAny: true)
            self.startBrowser()
            self.startPathMonitorLocked()
        }
    }

    public func stop() {
        queue.async {
            self.cancelAllReconnectsLocked()
            for (_, slot) in self.slots {
                slot.conn.close()
            }
            self.slots.removeAll()
            self.slotOrder.removeAll()
            self.discoveredByDeviceID.removeAll()
            self.syncFastMapLocked()
            self.listener?.cancel()
            self.listener = nil
            self.browser?.cancel()
            self.browser = nil
            self.pathMonitor?.cancel()
            self.pathMonitor = nil
            self.lastPathStatus = nil
            self.lastNonConnectedError = nil
            self.delegate?.networkManager(self, didUpdateConnectedPeers: [])
            self.sessionState = .idle
            self.delegate?.networkManager(self, didUpdateListeningPort: nil)
        }
    }

    public func connect(to peer: DiscoveredPeer) {
        queue.async {
            self.lastNonConnectedError = nil
            let target = OutgoingTarget.bonjour(
                deviceID: peer.deviceID,
                endpoint: peer.endpoint,
                name: peer.deviceName,
                wiredHost: peer.wiredHost,
                wiredPort: peer.wiredPort
            )
            self.cancelMatchingReconnectLocked(target: target)
            let endpoint = Self.makeOutgoingEndpoint(
                bonjourEndpoint: peer.endpoint,
                wiredHost: peer.wiredHost,
                wiredPort: peer.wiredPort,
                allowWiredDirect: true
            )
            let conn = NWConnection(to: endpoint, using: PeerConnection.makeTCPParameters())
            self.establishConnection(conn, isOutgoing: true, targetName: peer.deviceName, outgoingTarget: target)
        }
    }

    public func connect(host: String, port: UInt16) {
        queue.async {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
                self.emitErrorLocked("IP 地址或端口无效", peerID: nil)
                return
            }
            self.lastNonConnectedError = nil
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmed), port: nwPort)
            let target = OutgoingTarget.hostPort(deviceID: nil, host: trimmed, port: port, name: "\(trimmed):\(port)")
            self.cancelMatchingReconnectLocked(target: target)
            let conn = NWConnection(to: endpoint, using: PeerConnection.makeTCPParameters())
            self.establishConnection(conn, isOutgoing: true, targetName: "\(trimmed):\(port)", outgoingTarget: target)
        }
    }

    public func disconnect() {
        disconnectAll()
    }

    public func disconnectAll() {
        queue.async {
            self.cancelAllReconnectsLocked()
            for (_, slot) in self.slots {
                slot.conn.close()
            }
            self.slots.removeAll()
            self.slotOrder.removeAll()
            self.lastNonConnectedError = nil
            self.syncFastMapLocked()
            self.publishStateLocked()
        }
    }

    public func disconnect(peerID: String) {
        queue.async {
            self.cancelReconnectsForDeviceLocked(peerID)
            let matchingIDs = self.slots.compactMap { connID, slot -> UUID? in
                switch slot.phase {
                case .connected(let info, _) where info.deviceID == peerID:
                    return connID
                case .awaitingPairing(let rid, _, _, _, _, _, _, _) where rid == peerID:
                    return connID
                default:
                    return nil
                }
            }
            for cid in matchingIDs {
                if let removed = self.slots.removeValue(forKey: cid) {
                    if let target = removed.outgoingTarget {
                        self.cancelMatchingReconnectLocked(target: target)
                    }
                    removed.conn.close()
                }
                self.slotOrder.removeAll { $0 == cid }
            }
            self.syncFastMapLocked()
            self.publishStateLocked()
        }
    }

    /// 指定直通 HID 控制的目标设备 ID（跨屏切入某台电脑前调用）
    public func setActiveHIDTargetPeerID(_ peerID: String?) {
        fastLock.withLock {
            _activeHIDTargetPeerID = peerID
            if let peerID, let conn = fastPeerConnections[peerID] {
                _fastActiveConnection = conn
            } else {
                _fastActiveConnection = nil
            }
        }
    }

    /// 直接发送高优先级 HID 帧给当前活跃被控设备（完全绕过 NetworkManager.queue）
    public func sendActiveHID(_ message: WireMessage) {
        if let conn = fastLock.withLock({ _fastActiveConnection }) {
            conn.send(message)
        }
    }

    /// 向指定对端（peerID == nil 时取当前活跃或首个已连接设备）发送消息
    public func send(_ message: WireMessage, to peerID: String? = nil) {
        let fastConn: PeerConnection? = fastLock.withLock {
            if let peerID {
                return fastPeerConnections[peerID]
            }
            return _fastActiveConnection ?? fastPeerConnections.values.first
        }
        if let fastConn {
            fastConn.send(message)
            return
        }
        queue.async {
            if let peerID {
                for slot in self.slots.values {
                    if case .connected(let info, _) = slot.phase, info.deviceID == peerID {
                        slot.conn.send(message)
                        return
                    }
                }
            } else if let cid = self.firstConnectedConnIDLocked(), let slot = self.slots[cid] {
                slot.conn.send(message)
            }
        }
    }

    /// 向所有已连接设备广播消息（如本机剪贴板变更）；可排除指定来源设备避免多机中转回环
    public func broadcast(_ message: WireMessage, excludingPeerID: String? = nil) {
        let peers = fastLock.withLock { Array(fastPeerConnections) }
        for (peerID, conn) in peers where peerID != excludingPeerID {
            conn.send(message)
        }
    }

    /// 用户在 UI 点击“允许并信任”或“拒绝”配对码
    public func respondToPairing(accepted: Bool) {
        queue.async {
            guard let cid = self.currentPairingConnIDLocked(),
                  var slot = self.slots[cid],
                  case .awaitingPairing(
                    let remoteID,
                    let remoteName,
                    let remotePlatform,
                    let remoteKey,
                    let protocolVersion,
                    let code,
                    _,
                    let remoteAccepted
                  ) = slot.phase
            else {
                return
            }

            slot.conn.send(.pairingDecision(accepted: accepted))

            if !accepted {
                self.slots.removeValue(forKey: cid)
                self.slotOrder.removeAll { $0 == cid }
                if let target = slot.outgoingTarget {
                    self.cancelMatchingReconnectLocked(target: target)
                }
                self.cancelReconnectsForDeviceLocked(remoteID)
                slot.conn.close()
                self.syncFastMapLocked()
                self.emitErrorLocked("已拒绝与 \(remoteName) 配对", peerID: remoteID)
                return
            }

            if remoteAccepted {
                self.finalizeTrustAndConnectLocked(
                    connID: cid,
                    remoteID: remoteID,
                    remoteName: remoteName,
                    remotePlatform: remotePlatform,
                    remoteKey: remoteKey,
                    protocolVersion: protocolVersion
                )
            } else {
                slot.phase = .awaitingPairing(
                    remoteDeviceID: remoteID,
                    remoteName: remoteName,
                    remotePlatform: remotePlatform,
                    remotePublicKey: remoteKey,
                    protocolVersion: protocolVersion,
                    pairingCode: code,
                    localAccepted: true,
                    remoteAccepted: false
                )
                self.slots[cid] = slot
                self.publishStateLocked()
            }
        }
    }

    public func setBulkProducer(_ producer: (() -> WireMessage?)?) {
        queue.async { [weak self] in
            guard let self else { return }
            self.singleBulkProducer = producer
            for slot in self.slots.values {
                if case .connected(let info, _) = slot.phase {
                    let pid = info.deviceID
                    slot.conn.setBulkProducer { [weak self] in
                        if let peerProd = self?.peerBulkProducer {
                            return peerProd(pid)
                        }
                        return self?.singleBulkProducer?()
                    }
                }
            }
        }
    }

    public func setPeerBulkProducer(_ producer: (@Sendable (String) -> WireMessage?)?) {
        queue.async { [weak self] in
            guard let self else { return }
            self.peerBulkProducer = producer
            for slot in self.slots.values {
                if case .connected(let info, _) = slot.phase {
                    let pid = info.deviceID
                    slot.conn.setBulkProducer { [weak self] in
                        self?.peerBulkProducer?(pid)
                    }
                }
            }
        }
    }

    public func notifyBulkAvailable(forPeer peerID: String? = nil) {
        let targetConns: [PeerConnection] = fastLock.withLock {
            if let peerID, let conn = fastPeerConnections[peerID] {
                return [conn]
            }
            return Array(fastPeerConnections.values)
        }
        for conn in targetConns {
            conn.notifyBulkAvailable()
        }
    }

    /// 枚举本机所有活跃的有线以太网 IPv4 地址与子网掩码（排除 Wi-Fi 与链路本地 169.254.x.x）
    public static func localWiredIPv4Subnets() -> [(ip: String, ipRaw: UInt32, maskRaw: UInt32)] {
        let scIfaces = (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? []
        var wiredBSDNames = Set<String>()
        for iface in scIfaces {
            let type = SCNetworkInterfaceGetInterfaceType(iface) as String?
            let bsd = SCNetworkInterfaceGetBSDName(iface) as String?
            if type == (kSCNetworkInterfaceTypeEthernet as String), let bsd {
                wiredBSDNames.insert(bsd)
            }
        }
        guard !wiredBSDNames.isEmpty else { return [] }

        var result: [(ip: String, ipRaw: UInt32, maskRaw: UInt32)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return []
        }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let name = String(cString: interface.ifa_name)
            if wiredBSDNames.contains(name),
               (flags & IFF_UP) != 0,
               (flags & IFF_RUNNING) != 0,
               (flags & IFF_LOOPBACK) == 0,
               let addr = interface.ifa_addr,
               let mask = interface.ifa_netmask,
               addr.pointee.sa_family == UInt8(AF_INET),
               mask.pointee.sa_family == UInt8(AF_INET)
            {
                let ipIn = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let maskIn = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("169.254.") && !result.contains(where: { $0.ip == ip }) {
                        result.append((
                            ip: ip,
                            ipRaw: UInt32(bigEndian: ipIn.s_addr),
                            maskRaw: UInt32(bigEndian: maskIn.s_addr)
                        ))
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return result
    }

    public static func primaryWiredIPv4Address() -> String? {
        localWiredIPv4Subnets().first?.ip
    }

    public static func isSameIPv4Subnet(ipA: String, ipB: String, mask: String) -> Bool {
        var a = in_addr()
        var b = in_addr()
        var m = in_addr()
        guard inet_pton(AF_INET, ipA, &a) == 1,
              inet_pton(AF_INET, ipB, &b) == 1,
              inet_pton(AF_INET, mask, &m) == 1
        else {
            return false
        }
        let aRaw = UInt32(bigEndian: a.s_addr)
        let bRaw = UInt32(bigEndian: b.s_addr)
        let mRaw = UInt32(bigEndian: m.s_addr)
        return (aRaw & mRaw) == (bRaw & mRaw)
    }

    public static func matchesLocalWiredSubnet(_ remoteIP: String) -> Bool {
        var remoteAddr = in_addr()
        guard inet_pton(AF_INET, remoteIP, &remoteAddr) == 1 else {
            return false
        }
        let remoteRaw = UInt32(bigEndian: remoteAddr.s_addr)
        return localWiredIPv4Subnets().contains { entry in
            (entry.ipRaw & entry.maskRaw) == (remoteRaw & entry.maskRaw)
        }
    }

    private static func makeOutgoingEndpoint(
        bonjourEndpoint: NWEndpoint,
        wiredHost: String?,
        wiredPort: UInt16?,
        allowWiredDirect: Bool
    ) -> NWEndpoint {
        if allowWiredDirect,
           let host = wiredHost,
           let port = wiredPort,
           let nwPort = NWEndpoint.Port(rawValue: port),
           matchesLocalWiredSubnet(host)
        {
            return .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        }
        return bonjourEndpoint
    }

    private func makeListenerService(port: UInt16?) -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["deviceID"] = localIdentity.deviceID
        txt["platform"] = PeerPlatform.macos.rawValue
        if let wiredIP = Self.primaryWiredIPv4Address() {
            txt["wiredIP"] = wiredIP
        }
        if let port, port > 0 {
            txt["port"] = "\(port)"
        }
        return NWListener.Service(
            name: localIdentity.deviceName,
            type: Self.bonjourServiceType,
            txtRecord: txt
        )
    }

    /// 枚举本机所有活跃的非回环 IPv4 局域网地址
    public static func localIPv4Addresses() -> [String] {
        var addresses: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return []
        }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback, let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if result == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("169.254.") && !addresses.contains(ip) {
                        addresses.append(ip)
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return addresses
    }

    private func startListener(port: NWEndpoint.Port, allowFallbackToAny: Bool) {
        listener?.cancel()
        do {
            let newListener = try NWListener(using: PeerConnection.makeTCPParameters(), on: port)
            newListener.service = makeListenerService(port: port == .any ? nil : port.rawValue)

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actualPort = newListener.port?.rawValue
                    if port == .any, let actualPort {
                        newListener.service = self.makeListenerService(port: actualPort)
                    }
                    DiagnosticLogger.shared.info("net.mgr", "TCP 监听就绪: port=\(actualPort.map(String.init) ?? "nil")")
                    self.delegate?.networkManager(self, didUpdateListeningPort: actualPort)
                case .failed(let error):
                    DiagnosticLogger.shared.warn("net.mgr", "TCP 监听异常(port=\(port)): \(error.localizedDescription)")
                    if allowFallbackToAny && port != .any {
                        self.startListener(port: .any, allowFallbackToAny: false)
                    } else {
                        self.emitErrorLocked("监听端口启动失败: \(error.localizedDescription)", peerID: nil)
                        self.delegate?.networkManager(self, didUpdateListeningPort: nil)
                    }
                case .cancelled:
                    self.delegate?.networkManager(self, didUpdateListeningPort: nil)
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] incoming in
                guard let self else { return }
                if self.slots.count >= 16 {
                    incoming.cancel()
                    return
                }
                self.establishConnection(incoming, isOutgoing: false, targetName: "局域网来访设备")
            }

            newListener.start(queue: queue)
            self.listener = newListener
        } catch {
            if allowFallbackToAny && port != .any {
                startListener(port: .any, allowFallbackToAny: false)
            } else {
                emitErrorLocked("无法创建监听服务: \(error.localizedDescription)", peerID: nil)
            }
        }
    }

    private func startBrowser() {
        browser?.cancel()
        let params = NWParameters()
        params.includePeerToPeer = false
        let newBrowser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.bonjourServiceType, domain: nil), using: params)

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var peers: [DiscoveredPeer] = []
            for result in results {
                var peerDeviceID: String?
                var peerPlatform: PeerPlatform = .macos
                var wiredHost: String?
                var wiredPort: UInt16?
                if case .bonjour(let txt) = result.metadata {
                    peerDeviceID = txt["deviceID"]
                    if let rawPlat = txt["platform"], let parsed = PeerPlatform(rawValue: rawPlat) {
                        peerPlatform = parsed
                    }
                    if let rawWired = txt["wiredIP"], !rawWired.isEmpty {
                        wiredHost = rawWired
                        if let rawPort = txt["port"], let parsedPort = UInt16(rawPort), parsedPort > 0 {
                            wiredPort = parsedPort
                        } else {
                            wiredPort = NetworkManager.defaultPort
                        }
                    }
                }
                if peerDeviceID == self.localIdentity.deviceID {
                    continue
                }
                let name: String
                switch result.endpoint {
                case .service(let serviceName, _, _, _):
                    name = serviceName
                default:
                    name = result.endpoint.debugDescription
                }
                let id = peerDeviceID ?? result.endpoint.debugDescription
                peers.append(DiscoveredPeer(
                    id: id,
                    deviceName: name,
                    deviceID: peerDeviceID,
                    platform: peerPlatform,
                    endpoint: result.endpoint,
                    wiredHost: wiredHost,
                    wiredPort: wiredPort
                ))
            }
            peers.sort { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
            self.handleDiscoveredPeersUpdatedLocked(peers)
            self.delegate?.networkManager(self, didUpdateDiscoveredPeers: peers)
        }

        newBrowser.start(queue: queue)
        self.browser = newBrowser
    }

    private func establishConnection(
        _ nwConn: NWConnection,
        isOutgoing: Bool,
        targetName: String,
        outgoingTarget: OutgoingTarget? = nil,
        isAutoReconnectAttempt: Bool = false,
        reconnectAttempt: Int = 0
    ) {
        let peerConn = PeerConnection(
            connection: nwConn,
            isOutgoing: isOutgoing,
            localIdentity: localIdentity,
            trustedStore: trustedStore
        )
        let connID = peerConn.id
        slots[connID] = PeerSlot(
            conn: peerConn,
            phase: .connecting(targetName: targetName),
            outgoingTarget: outgoingTarget,
            wasEverConnected: false,
            isAutoReconnectAttempt: isAutoReconnectAttempt,
            reconnectAttempt: reconnectAttempt
        )
        slotOrder.append(connID)
        publishStateLocked()

        peerConn.start { [weak self] event in
            guard let self else { return }
            if case .message(let msg) = event {
                switch msg {
                case .hidMouseMove, .hidMouseButton, .hidScroll, .hidKey, .hidFlagsChanged:
                    let (senderPeerID, fastHandler) = self.fastLock.withLock {
                        (self.fastConnToPeerID[connID], self._onFastHIDMessage)
                    }
                    if let senderPeerID, let fastHandler {
                        fastHandler(msg, senderPeerID)
                        return
                    }
                case .enterRemote, .enterRemoteMulti, .leaveRemote, .leaveRemoteEdge:
                    // 先在接收线程同步准备会话状态，确保严序排在同批后续 hidMouseMove 之前
                    let (senderPeerID, controlHandler) = self.fastLock.withLock {
                        (self.fastConnToPeerID[connID], self._onFastSessionControl)
                    }
                    if let senderPeerID, let controlHandler {
                        controlHandler(msg, senderPeerID)
                    }
                default:
                    break
                }
            }
            self.queue.async {
                guard self.slots[connID] != nil else { return }
                self.handlePeerEventLocked(event, connID: connID)
            }
        }
    }

    private func handlePeerEventLocked(_ event: PeerConnectionEvent, connID: UUID) {
        guard var slot = slots[connID] else { return }

        switch event {
        case .ready:
            break

        case .handshakeCompleted(let remoteHello, let pairingCode, let autoTrusted):
            let shortID = String(remoteHello.deviceID.prefix(8))
            DiagnosticLogger.shared.info(
                "net.mgr",
                "握手完成: peer=\(remoteHello.deviceName)(\(shortID)) platform=\(remoteHello.platform.rawValue) proto=v\(remoteHello.protocolVersion) autoTrusted=\(autoTrusted)"
            )
            if autoTrusted {
                slot.conn.send(.pairingDecision(accepted: true))
                slot.phase = .awaitingPairing(
                    remoteDeviceID: remoteHello.deviceID,
                    remoteName: remoteHello.deviceName,
                    remotePlatform: remoteHello.platform,
                    remotePublicKey: remoteHello.identityPublicKeyBase64,
                    protocolVersion: remoteHello.protocolVersion,
                    pairingCode: pairingCode,
                    localAccepted: true,
                    remoteAccepted: false
                )
            } else {
                slot.phase = .awaitingPairing(
                    remoteDeviceID: remoteHello.deviceID,
                    remoteName: remoteHello.deviceName,
                    remotePlatform: remoteHello.platform,
                    remotePublicKey: remoteHello.identityPublicKeyBase64,
                    protocolVersion: remoteHello.protocolVersion,
                    pairingCode: pairingCode,
                    localAccepted: false,
                    remoteAccepted: false
                )
            }
            slots[connID] = slot
            publishStateLocked()

        case .message(let message):
            if case .pairingDecision(let accepted) = message {
                handleRemotePairingDecisionLocked(connID: connID, accepted: accepted)
                return
            }
            guard case .connected(let info, _) = slot.phase else { return }
            delegate?.networkManager(self, didReceiveMessage: message, fromPeer: info.deviceID)

        case .failed(let errMsg):
            let failedPeerID = peerID(for: slot.phase)
            let shortID = failedPeerID.map { String($0.prefix(8)) } ?? "-"
            DiagnosticLogger.shared.warn("net.mgr", "连接失败: peer=\(shortID) err=\(errMsg)")
            slots.removeValue(forKey: connID)
            slotOrder.removeAll { $0 == connID }
            syncFastMapLocked()
            if maybeScheduleReconnectAfterDropLocked(slot: slot, droppedPeerID: failedPeerID) {
                lastNonConnectedError = nil
                publishStateLocked()
            } else {
                emitErrorLocked(errMsg, peerID: failedPeerID)
            }

        case .closed:
            let closedPeerID = peerID(for: slot.phase)
            let shortID = closedPeerID.map { String($0.prefix(8)) } ?? "-"
            DiagnosticLogger.shared.info("net.mgr", "连接断开: peer=\(shortID)")
            slots.removeValue(forKey: connID)
            slotOrder.removeAll { $0 == connID }
            syncFastMapLocked()
            if maybeScheduleReconnectAfterDropLocked(slot: slot, droppedPeerID: closedPeerID) {
                lastNonConnectedError = nil
            }
            publishStateLocked()
        }
    }

    private func handleRemotePairingDecisionLocked(connID: UUID, accepted: Bool) {
        guard var slot = slots[connID],
              case .awaitingPairing(
                let remoteID,
                let remoteName,
                let remotePlatform,
                let remoteKey,
                let protocolVersion,
                let code,
                let localAccepted,
                _
              ) = slot.phase
        else {
            return
        }
        if !accepted {
            slots.removeValue(forKey: connID)
            slotOrder.removeAll { $0 == connID }
            if let target = slot.outgoingTarget {
                cancelMatchingReconnectLocked(target: target)
            }
            cancelReconnectsForDeviceLocked(remoteID)
            slot.conn.close()
            syncFastMapLocked()
            emitErrorLocked("对端 \(remoteName) 拒绝了配对请求", peerID: remoteID)
            return
        }
        if localAccepted {
            finalizeTrustAndConnectLocked(
                connID: connID,
                remoteID: remoteID,
                remoteName: remoteName,
                remotePlatform: remotePlatform,
                remoteKey: remoteKey,
                protocolVersion: protocolVersion
            )
        } else {
            slot.phase = .awaitingPairing(
                remoteDeviceID: remoteID,
                remoteName: remoteName,
                remotePlatform: remotePlatform,
                remotePublicKey: remoteKey,
                protocolVersion: protocolVersion,
                pairingCode: code,
                localAccepted: false,
                remoteAccepted: true
            )
            slots[connID] = slot
            publishStateLocked()
        }
    }

    private func finalizeTrustAndConnectLocked(
        connID: UUID,
        remoteID: String,
        remoteName: String,
        remotePlatform: PeerPlatform,
        remoteKey: String,
        protocolVersion: Int
    ) {
        do {
            try trustedStore.trust(TrustedPeer(
                deviceID: remoteID,
                deviceName: remoteName,
                identityPublicKeyBase64: remoteKey
            ))

            // 清理同一 deviceID 的旧重复连接
            let duplicateIDs = slots.compactMap { id, s -> UUID? in
                guard id != connID else { return nil }
                if peerID(for: s.phase) == remoteID {
                    return id
                }
                return nil
            }
            for dupID in duplicateIDs {
                if let old = slots.removeValue(forKey: dupID) {
                    old.conn.close()
                }
                slotOrder.removeAll { $0 == dupID }
            }

            guard var slot = slots[connID] else { return }
            let info = ConnectedPeerInfo(
                deviceID: remoteID,
                deviceName: remoteName,
                platform: remotePlatform,
                protocolVersion: protocolVersion,
                connectionID: connID,
                isOutgoing: slot.conn.isOutgoing
            )
            let shortID = String(remoteID.prefix(8))
            DiagnosticLogger.shared.info(
                "net.mgr",
                "已连接设备: peer=\(remoteName)(\(shortID)) platform=\(remotePlatform.rawValue) outgoing=\(slot.conn.isOutgoing)"
            )
            slot.phase = .connected(info: info, publicKey: remoteKey)
            slot.wasEverConnected = true
            slot.isAutoReconnectAttempt = false
            slot.reconnectAttempt = 0
            if let existingTarget = slot.outgoingTarget {
                let upgraded = existingTarget.withDeviceID(remoteID, name: remoteName)
                slot.outgoingTarget = upgraded
                cancelMatchingReconnectLocked(target: upgraded)
            }
            cancelReconnectsForDeviceLocked(remoteID)
            slot.conn.setBulkProducer { [weak self] in
                if let peerProd = self?.peerBulkProducer {
                    return peerProd(remoteID)
                }
                return self?.singleBulkProducer?()
            }
            slots[connID] = slot
            lastNonConnectedError = nil
            syncFastMapLocked()
            publishStateLocked()
        } catch {
            if let removed = slots.removeValue(forKey: connID) {
                removed.conn.close()
            }
            slotOrder.removeAll { $0 == connID }
            syncFastMapLocked()
            emitErrorLocked("保存信任设备失败: \(error.localizedDescription)", peerID: remoteID)
        }
    }

    private func peerID(for phase: SlotPhase) -> String? {
        switch phase {
        case .connecting:
            return nil
        case .awaitingPairing(let rid, _, _, _, _, _, _, _):
            return rid
        case .connected(let info, _):
            return info.deviceID
        }
    }

    private func currentPairingConnIDLocked() -> UUID? {
        for cid in slotOrder.reversed() {
            if let slot = slots[cid], case .awaitingPairing = slot.phase {
                return cid
            }
        }
        return nil
    }

    private func firstConnectedConnIDLocked() -> UUID? {
        for cid in slotOrder {
            if let slot = slots[cid], case .connected = slot.phase {
                return cid
            }
        }
        return nil
    }

    private func syncFastMapLocked() {
        var peerConns: [String: PeerConnection] = [:]
        var connToPeer: [UUID: String] = [:]
        for (cid, slot) in slots {
            if case .connected(let info, _) = slot.phase {
                peerConns[info.deviceID] = slot.conn
                connToPeer[cid] = info.deviceID
            }
        }
        fastLock.withLock {
            fastPeerConnections = peerConns
            fastConnToPeerID = connToPeer
            if let active = _activeHIDTargetPeerID, let conn = peerConns[active] {
                _fastActiveConnection = conn
            } else {
                _fastActiveConnection = nil
            }
        }
    }

    private func emitErrorLocked(_ msg: String, peerID: String?) {
        let hasAnyConnected = slots.values.contains {
            if case .connected = $0.phase { return true }
            return false
        }
        delegate?.networkManager(self, didEncounterError: msg, forPeer: peerID)
        if !hasAnyConnected && slots.isEmpty {
            lastNonConnectedError = msg
        }
        publishStateLocked()
    }

    private func publishStateLocked() {
        var connectedList: [ConnectedPeerInfo] = []
        var firstConnectedState: NetworkSessionState?
        var pairingState: NetworkSessionState?
        var connectingState: NetworkSessionState?

        for cid in slotOrder {
            guard let slot = slots[cid] else { continue }
            switch slot.phase {
            case .connected(let info, let pubKey):
                connectedList.append(info)
                if firstConnectedState == nil {
                    firstConnectedState = .connected(
                        remoteDeviceID: info.deviceID,
                        remoteName: info.deviceName,
                        remotePlatform: info.platform,
                        remotePublicKey: pubKey
                    )
                }
            case .awaitingPairing(let rid, let rname, let rplat, let rkey, _, let code, let localAcc, let remAcc):
                pairingState = .awaitingPairing(
                    remoteDeviceID: rid,
                    remoteName: rname,
                    remotePlatform: rplat,
                    remotePublicKey: rkey,
                    pairingCode: code,
                    localAccepted: localAcc,
                    remoteAccepted: remAcc
                )
            case .connecting(let target):
                if connectingState == nil {
                    connectingState = .connecting(targetName: target)
                }
            }
        }

        delegate?.networkManager(self, didUpdateConnectedPeers: connectedList)

        if let pairingState {
            sessionState = pairingState
        } else if let firstConnectedState {
            sessionState = firstConnectedState
        } else if let connectingState {
            sessionState = connectingState
        } else if let reconnectTarget = pendingReconnects.values.sorted(by: { $0.key < $1.key }).first {
            sessionState = .connecting(targetName: "正在重连 \(reconnectTarget.target.displayName)…")
        } else if let err = lastNonConnectedError {
            sessionState = .error(err)
        } else {
            sessionState = .idle
        }
    }

    // MARK: - 断线自动重连（事件驱动 + 指数退避）

    private func startPathMonitorLocked() {
        pathMonitor?.cancel()
        lastPathStatus = nil
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let prev = self.lastPathStatus
            self.lastPathStatus = path.status
            if path.status == .satisfied, let prev, prev != .satisfied {
                self.triggerImmediateReconnectsLocked()
            }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func handleDiscoveredPeersUpdatedLocked(_ peers: [DiscoveredPeer]) {
        var nextMap: [String: DiscoveredPeer] = [:]
        for peer in peers {
            if let did = peer.deviceID {
                nextMap[did] = peer
            }
        }
        discoveredByDeviceID = nextMap

        guard isAutoReconnectEnabled, !pendingReconnects.isEmpty else { return }
        for peer in peers {
            guard let did = peer.deviceID,
                  let pending = pendingReconnects["dev:\(did)"],
                  !isPeerConnectedOrConnectingLocked(deviceID: did)
            else {
                continue
            }
            if case .bonjour = pending.target {
                pending.target = .bonjour(
                    deviceID: did,
                    endpoint: peer.endpoint,
                    name: peer.deviceName,
                    wiredHost: peer.wiredHost,
                    wiredPort: peer.wiredPort
                )
            }
            fireReconnectLocked(key: pending.key, resetAttempt: true)
        }
    }

    private func maybeScheduleReconnectAfterDropLocked(slot: PeerSlot, droppedPeerID: String?) -> Bool {
        guard isAutoReconnectEnabled else { return false }
        guard slot.wasEverConnected || slot.isAutoReconnectAttempt else { return false }

        var resolvedTarget: OutgoingTarget? = slot.outgoingTarget
        if resolvedTarget == nil,
           let did = droppedPeerID,
           let discovered = discoveredByDeviceID[did],
           let trusted = trustedStore.allPeers().first(where: { $0.deviceID == did }) {
            resolvedTarget = .bonjour(
                deviceID: did,
                endpoint: discovered.endpoint,
                name: trusted.deviceName,
                wiredHost: discovered.wiredHost,
                wiredPort: discovered.wiredPort
            )
        } else if let did = resolvedTarget?.deviceID ?? droppedPeerID,
                  let discovered = discoveredByDeviceID[did],
                  case .bonjour = resolvedTarget {
            resolvedTarget = .bonjour(
                deviceID: did,
                endpoint: discovered.endpoint,
                name: discovered.deviceName,
                wiredHost: discovered.wiredHost,
                wiredPort: discovered.wiredPort
            )
        }

        guard let finalTarget = resolvedTarget else { return false }
        if let did = finalTarget.deviceID ?? droppedPeerID,
           isPeerConnectedOrConnectingLocked(deviceID: did) {
            return false
        }

        let nextAttempt = slot.wasEverConnected ? 0 : slot.reconnectAttempt
        scheduleReconnectLocked(target: finalTarget, attempt: nextAttempt)
        return true
    }

    private func scheduleReconnectLocked(target: OutgoingTarget, attempt: Int) {
        let key = target.key
        if let existing = pendingReconnects.removeValue(forKey: key) {
            existing.cancelTimer()
        }

        let delaySec = ReconnectBackoff.delaySeconds(forAttempt: attempt)
        DiagnosticLogger.shared.info("net.mgr", "调度自动重连: target=\(target.displayName) attempt=\(attempt + 1) delay=\(delaySec)s")
        let pending = PendingReconnect(key: key, target: target, attempt: attempt)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(delaySec))
        timer.setEventHandler { [weak self] in
            self?.fireReconnectLocked(key: key, resetAttempt: false)
        }
        pending.timer = timer
        pendingReconnects[key] = pending
        timer.resume()
    }

    private func fireReconnectLocked(key: String, resetAttempt: Bool) {
        guard let pending = pendingReconnects.removeValue(forKey: key) else { return }
        pending.cancelTimer()
        guard isAutoReconnectEnabled else { return }

        if let did = pending.target.deviceID, isPeerConnectedOrConnectingLocked(deviceID: did) {
            return
        }

        let currentAttempt = resetAttempt ? 0 : pending.attempt
        var target = pending.target
        if let did = target.deviceID,
           let discovered = discoveredByDeviceID[did],
           case .bonjour = target {
            target = .bonjour(
                deviceID: did,
                endpoint: discovered.endpoint,
                name: discovered.deviceName,
                wiredHost: discovered.wiredHost,
                wiredPort: discovered.wiredPort
            )
        }

        let nwConn: NWConnection
        switch target {
        case .bonjour(_, let endpoint, _, let wiredHost, let wiredPort):
            // 首次重连尝试优先同网段有线 IPv4 直连；连续失败（attempt >= 1）自动回退标准 Bonjour
            let resolvedEndpoint = Self.makeOutgoingEndpoint(
                bonjourEndpoint: endpoint,
                wiredHost: wiredHost,
                wiredPort: wiredPort,
                allowWiredDirect: currentAttempt == 0
            )
            nwConn = NWConnection(to: resolvedEndpoint, using: PeerConnection.makeTCPParameters())
        case .hostPort(_, let host, let port, _):
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
            nwConn = NWConnection(to: endpoint, using: PeerConnection.makeTCPParameters())
        }

        establishConnection(
            nwConn,
            isOutgoing: true,
            targetName: "正在重连 \(target.displayName)…",
            outgoingTarget: target,
            isAutoReconnectAttempt: true,
            reconnectAttempt: currentAttempt + 1
        )
    }

    private func triggerImmediateReconnectsLocked() {
        guard isAutoReconnectEnabled, !pendingReconnects.isEmpty else { return }
        let keys = Array(pendingReconnects.keys)
        for key in keys {
            fireReconnectLocked(key: key, resetAttempt: true)
        }
    }

    private func cancelMatchingReconnectLocked(target: OutgoingTarget) {
        let matchingKeys = pendingReconnects.compactMap { key, pending in
            pending.target.matches(target) ? key : nil
        }
        for key in matchingKeys {
            if let removed = pendingReconnects.removeValue(forKey: key) {
                removed.cancelTimer()
            }
        }
    }

    private func cancelReconnectsForDeviceLocked(_ deviceID: String) {
        let matchingKeys = pendingReconnects.compactMap { key, pending in
            (key == "dev:\(deviceID)" || pending.target.deviceID == deviceID) ? key : nil
        }
        for key in matchingKeys {
            if let removed = pendingReconnects.removeValue(forKey: key) {
                removed.cancelTimer()
            }
        }
    }

    private func cancelAllReconnectsLocked() {
        for (_, pending) in pendingReconnects {
            pending.cancelTimer()
        }
        pendingReconnects.removeAll()
    }

    private func isPeerConnectedOrConnectingLocked(deviceID: String) -> Bool {
        slots.values.contains { slot in
            peerID(for: slot.phase) == deviceID || slot.outgoingTarget?.deviceID == deviceID
        }
    }
}
