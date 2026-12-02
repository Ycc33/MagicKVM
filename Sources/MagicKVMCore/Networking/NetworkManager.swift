import Darwin
import Foundation
import Network

public struct DiscoveredPeer: Identifiable, Equatable, Sendable {
    public let id: String
    public let deviceName: String
    public let deviceID: String?
    public let platform: PeerPlatform
    public let endpoint: NWEndpoint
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
    func networkManager(_ manager: NetworkManager, didReceiveMessage message: WireMessage)
}

/// 局域网发现（Bonjour）+ TCP 监听 + 手动 IP 直连 + 双向配对状态机
public final class NetworkManager: @unchecked Sendable {
    public static let defaultPort: UInt16 = 52525
    public static let bonjourServiceType = "_magickvm._tcp"

    public let localIdentity: LocalIdentity
    public let trustedStore: TrustedPeerStore
    public weak var delegate: NetworkManagerDelegate?

    private let queue = DispatchQueue(label: "com.magickvm.networkmanager", qos: .userInitiated)
    private let fastLock = NSLock()
    private var fastActiveConnection: PeerConnection?
    private var _onFastHIDMessage: (@Sendable (WireMessage) -> Void)?

    public var onFastHIDMessage: (@Sendable (WireMessage) -> Void)? {
        get { fastLock.withLock { _onFastHIDMessage } }
        set { fastLock.withLock { _onFastHIDMessage = newValue } }
    }

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var activeConnection: PeerConnection?
    private var bulkProducer: (() -> WireMessage?)?

    private var sessionState: NetworkSessionState = .idle {
        didSet {
            if case .connected = sessionState {
                fastLock.withLock {
                    fastActiveConnection = activeConnection
                }
            } else {
                fastLock.withLock {
                    fastActiveConnection = nil
                }
            }
            delegate?.networkManager(self, didChangeSessionState: sessionState)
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
        }
    }

    public func stop() {
        queue.async {
            self.activeConnection?.close()
            self.activeConnection = nil
            self.listener?.cancel()
            self.listener = nil
            self.browser?.cancel()
            self.browser = nil
            self.sessionState = .idle
            self.delegate?.networkManager(self, didUpdateListeningPort: nil)
        }
    }

    public func connect(to peer: DiscoveredPeer) {
        queue.async {
            let conn = NWConnection(to: peer.endpoint, using: PeerConnection.makeTCPParameters())
            self.establishConnection(conn, isOutgoing: true, targetName: peer.deviceName)
        }
    }

    public func connect(host: String, port: UInt16) {
        queue.async {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
                self.sessionState = .error("IP 地址或端口无效")
                return
            }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmed), port: nwPort)
            let conn = NWConnection(to: endpoint, using: PeerConnection.makeTCPParameters())
            self.establishConnection(conn, isOutgoing: true, targetName: "\(trimmed):\(port)")
        }
    }

    public func disconnect() {
        queue.async {
            self.activeConnection?.close()
            self.activeConnection = nil
            self.sessionState = .idle
        }
    }

    /// 用户在 UI 点击“允许并信任”或“拒绝”配对码
    public func respondToPairing(accepted: Bool) {
        queue.async {
            guard case .awaitingPairing(let remoteID, let remoteName, let remotePlatform, let remoteKey, let code, _, let remoteAccepted) = self.sessionState else {
                return
            }
            guard let conn = self.activeConnection else { return }

            conn.send(.pairingDecision(accepted: accepted))

            if !accepted {
                self.activeConnection?.close()
                self.activeConnection = nil
                self.sessionState = .error("已拒绝与 \(remoteName) 配对")
                return
            }

            if remoteAccepted {
                self.finalizeTrustAndConnect(
                    remoteID: remoteID,
                    remoteName: remoteName,
                    remotePlatform: remotePlatform,
                    remoteKey: remoteKey
                )
            } else {
                self.sessionState = .awaitingPairing(
                    remoteDeviceID: remoteID,
                    remoteName: remoteName,
                    remotePlatform: remotePlatform,
                    remotePublicKey: remoteKey,
                    pairingCode: code,
                    localAccepted: true,
                    remoteAccepted: false
                )
            }
        }
    }

    public func send(_ message: WireMessage) {
        if let conn = fastLock.withLock({ fastActiveConnection }) {
            conn.send(message)
            return
        }
        queue.async {
            guard case .connected = self.sessionState else { return }
            self.activeConnection?.send(message)
        }
    }

    public func setBulkProducer(_ producer: (() -> WireMessage?)?) {
        queue.async {
            self.bulkProducer = producer
            self.activeConnection?.setBulkProducer(producer)
        }
    }

    public func notifyBulkAvailable() {
        queue.async {
            self.activeConnection?.notifyBulkAvailable()
        }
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
            var txt = NWTXTRecord()
            txt["deviceID"] = localIdentity.deviceID
            txt["platform"] = PeerPlatform.macos.rawValue
            newListener.service = NWListener.Service(
                name: localIdentity.deviceName,
                type: Self.bonjourServiceType,
                txtRecord: txt
            )

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.delegate?.networkManager(self, didUpdateListeningPort: newListener.port?.rawValue)
                case .failed(let error):
                    if allowFallbackToAny && port != .any {
                        self.startListener(port: .any, allowFallbackToAny: false)
                    } else {
                        self.sessionState = .error("监听端口启动失败: \(error.localizedDescription)")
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
                // 若当前已在有效会话或正有连接，拒绝多余并发接入或仅在空闲时接收
                if self.activeConnection != nil {
                    incoming.cancel()
                    return
                }
                self.establishConnection(incoming, isOutgoing: false, targetName: "局域网来访 Mac")
            }

            newListener.start(queue: queue)
            self.listener = newListener
        } catch {
            if allowFallbackToAny && port != .any {
                startListener(port: .any, allowFallbackToAny: false)
            } else {
                sessionState = .error("无法创建监听服务: \(error.localizedDescription)")
            }
        }
    }

    private func startBrowser() {
        browser?.cancel()
        let params = NWParameters()
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.bonjourServiceType, domain: nil), using: params)

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var peers: [DiscoveredPeer] = []
            for result in results {
                var peerDeviceID: String?
                var peerPlatform: PeerPlatform = .macos
                if case .bonjour(let txt) = result.metadata {
                    peerDeviceID = txt["deviceID"]
                    if let rawPlat = txt["platform"], let parsed = PeerPlatform(rawValue: rawPlat) {
                        peerPlatform = parsed
                    }
                }
                // 过滤掉本机自己的广播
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
                    endpoint: result.endpoint
                ))
            }
            peers.sort { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
            self.delegate?.networkManager(self, didUpdateDiscoveredPeers: peers)
        }

        newBrowser.start(queue: queue)
        self.browser = newBrowser
    }

    private func establishConnection(_ nwConn: NWConnection, isOutgoing: Bool, targetName: String) {
        activeConnection?.close()
        let peerConn = PeerConnection(
            connection: nwConn,
            isOutgoing: isOutgoing,
            localIdentity: localIdentity,
            trustedStore: trustedStore
        )
        let connID = peerConn.id
        activeConnection = peerConn
        if let bulkProducer {
            peerConn.setBulkProducer(bulkProducer)
        }
        sessionState = .connecting(targetName: targetName)

        peerConn.start { [weak self] event in
            guard let self else { return }
            if case .message(let msg) = event {
                switch msg {
                case .hidMouseMove, .hidMouseButton, .hidScroll, .hidKey, .hidFlagsChanged:
                    let (fastConn, fastHandler) = self.fastLock.withLock {
                        (self.fastActiveConnection, self._onFastHIDMessage)
                    }
                    if fastConn?.id == connID, let fastHandler {
                        fastHandler(msg)
                        return
                    }
                default:
                    break
                }
            }
            self.queue.async {
                guard self.activeConnection?.id == connID else { return }
                self.handlePeerEvent(event, conn: peerConn)
            }
        }
    }

    private func handlePeerEvent(_ event: PeerConnectionEvent, conn: PeerConnection) {
        switch event {
        case .ready:
            break

        case .handshakeCompleted(let remoteHello, let pairingCode, let autoTrusted):
            if autoTrusted {
                conn.send(.pairingDecision(accepted: true))
                // 对端若尚未信任本机，可能仍在等待人工确认，因此先标记 localAccepted = true
                sessionState = .awaitingPairing(
                    remoteDeviceID: remoteHello.deviceID,
                    remoteName: remoteHello.deviceName,
                    remotePlatform: remoteHello.platform,
                    remotePublicKey: remoteHello.identityPublicKeyBase64,
                    pairingCode: pairingCode,
                    localAccepted: true,
                    remoteAccepted: false
                )
            } else {
                sessionState = .awaitingPairing(
                    remoteDeviceID: remoteHello.deviceID,
                    remoteName: remoteHello.deviceName,
                    remotePlatform: remoteHello.platform,
                    remotePublicKey: remoteHello.identityPublicKeyBase64,
                    pairingCode: pairingCode,
                    localAccepted: false,
                    remoteAccepted: false
                )
            }

        case .message(let message):
            if case .pairingDecision(let accepted) = message {
                handleRemotePairingDecision(accepted: accepted)
                return
            }
            guard case .connected = sessionState else { return }
            delegate?.networkManager(self, didReceiveMessage: message)

        case .failed(let errMsg):
            activeConnection = nil
            sessionState = .error(errMsg)

        case .closed:
            activeConnection = nil
            if case .error = sessionState {
                return
            }
            sessionState = .idle
        }
    }

    private func handleRemotePairingDecision(accepted: Bool) {
        guard case .awaitingPairing(let remoteID, let remoteName, let remotePlatform, let remoteKey, let code, let localAccepted, _) = sessionState else {
            return
        }
        if !accepted {
            activeConnection?.close()
            activeConnection = nil
            sessionState = .error("对端拒绝了配对请求")
            return
        }
        if localAccepted {
            finalizeTrustAndConnect(
                remoteID: remoteID,
                remoteName: remoteName,
                remotePlatform: remotePlatform,
                remoteKey: remoteKey
            )
        } else {
            sessionState = .awaitingPairing(
                remoteDeviceID: remoteID,
                remoteName: remoteName,
                remotePlatform: remotePlatform,
                remotePublicKey: remoteKey,
                pairingCode: code,
                localAccepted: false,
                remoteAccepted: true
            )
        }
    }

    private func finalizeTrustAndConnect(
        remoteID: String,
        remoteName: String,
        remotePlatform: PeerPlatform,
        remoteKey: String
    ) {
        do {
            try trustedStore.trust(TrustedPeer(
                deviceID: remoteID,
                deviceName: remoteName,
                identityPublicKeyBase64: remoteKey
            ))
            sessionState = .connected(
                remoteDeviceID: remoteID,
                remoteName: remoteName,
                remotePlatform: remotePlatform,
                remotePublicKey: remoteKey
            )
        } catch {
            activeConnection?.close()
            activeConnection = nil
            sessionState = .error("保存信任设备失败: \(error.localizedDescription)")
        }
    }
}
