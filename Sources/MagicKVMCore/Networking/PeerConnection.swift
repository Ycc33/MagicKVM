import Foundation
import Network

public enum PeerConnectionEvent: Sendable {
    case ready
    case handshakeCompleted(remoteHello: HandshakeHello, pairingCode: String, autoTrusted: Bool)
    case message(WireMessage)
    case failed(String)
    case closed
}

/// 封装单个 NWConnection，提供：
/// 1. 自动 Curve25519 + AES-GCM 握手与串行加解密（保证加密序号与 TCP 发送顺序严格一致）
/// 2. 高/低双优先级发送调度（KVM 鼠标按键永远优先于大文件 32KB 数据块，绝不阻塞光标控制）
/// 3. 纯事件驱动异步收发，零定时器/零轮询/零睡眠
public final class PeerConnection: @unchecked Sendable {
    public let id = UUID()
    public let isOutgoing: Bool

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let crypto: SessionCrypto
    private let trustedStore: TrustedPeerStore
    private let codec = FrameCodec()

    private var eventHandler: (@Sendable (PeerConnectionEvent) -> Void)?

    // 发送队列与复用缓冲（仅在 queue 上访问）
    private var highPriorityQueue: [WireMessage] = []
    private var sendBatchBuffer = Data()
    private var bulkProducer: (() -> WireMessage?)?
    private var isSending = false
    private var isClosed = false
    private var hasCompletedCryptoHandshake = false

    public init(
        connection: NWConnection,
        isOutgoing: Bool,
        localIdentity: LocalIdentity,
        trustedStore: TrustedPeerStore
    ) {
        self.connection = connection
        self.isOutgoing = isOutgoing
        self.queue = DispatchQueue(label: "com.magickvm.peer.\(UUID().uuidString)", qos: .userInteractive)
        self.crypto = SessionCrypto(localIdentity: localIdentity)
        self.trustedStore = trustedStore
    }

    public static func makeTCPParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5
        tcpOptions.keepaliveInterval = 2
        tcpOptions.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = false
        params.serviceClass = .responsiveData
        return params
    }

    public func start(onEvent: @escaping @Sendable (PeerConnectionEvent) -> Void) {
        queue.async { [self] in
            self.eventHandler = onEvent
            self.connection.stateUpdateHandler = { [weak self] state in
                self?.handleStateUpdate(state)
            }
            self.connection.start(queue: self.queue)
        }
    }

    /// 发送高优先级控制/KVM消息或明文握手消息（自动合并相邻同态鼠标移动/滚轮，消除高频排队延迟）
    public func send(_ message: WireMessage) {
        queue.async {
            guard !self.isClosed else { return }
            self.enqueueHighPriorityLocked(message)
            self.drainSendQueue()
        }
    }

    private func enqueueHighPriorityLocked(_ message: WireMessage) {
        if case .hidMouseMove = message {
            DiagnosticLogger.shared.recordMouseMoveSent()
        }
        if let last = highPriorityQueue.last {
            switch (last, message) {
            case (.hidMouseMove(let ldx, let ldy, let lmask), .hidMouseMove(let dx, let dy, let mask)) where lmask == mask:
                DiagnosticLogger.shared.recordMouseMoveCoalescedSent()
                highPriorityQueue[highPriorityQueue.count - 1] = .hidMouseMove(
                    dx: ldx + dx,
                    dy: ldy + dy,
                    buttonMask: mask
                )
                return
            case (.hidScroll(let ldx, let ldy, let lcont, let lflags), .hidScroll(let dx, let dy, let cont, let flags))
                where lcont == cont && lflags == flags:
                highPriorityQueue[highPriorityQueue.count - 1] = .hidScroll(
                    dx: ldx + dx,
                    dy: ldy + dy,
                    isContinuous: cont,
                    flags: flags
                )
                return
            default:
                break
            }
        }
        highPriorityQueue.append(message)
        DiagnosticLogger.shared.recordSendQueueDepth(highPriorityQueue.count)
    }

    /// 注册低优先级分块数据拉取器（例如 FileTransferEngine 每次提供 32KB chunk）
    public func setBulkProducer(_ producer: (() -> WireMessage?)?) {
        queue.async {
            self.bulkProducer = producer
            self.drainSendQueue()
        }
    }

    /// 当有新的低优先级块就绪时唤醒发送循环
    public func notifyBulkAvailable() {
        queue.async {
            guard !self.isClosed else { return }
            self.drainSendQueue()
        }
    }

    public func close() {
        queue.async {
            self.closeInternal(notifyClosed: true, errorMessage: nil)
        }
    }

    private func handleStateUpdate(_ state: NWConnection.State) {
        switch state {
        case .ready:
            let path = connection.currentPath
            let ifaceDesc: String = {
                guard let path else { return "unknown" }
                if path.usesInterfaceType(.wiredEthernet) { return "wiredEthernet" }
                if path.usesInterfaceType(.wifi) { return "wifi" }
                if path.usesInterfaceType(.loopback) { return "loopback" }
                return path.availableInterfaces.first?.name ?? "other"
            }()
            let endpointDesc = connection.currentPath?.remoteEndpoint?.debugDescription ?? connection.endpoint.debugDescription
            DiagnosticLogger.shared.info("net.peer", "连接就绪(outgoing=\(isOutgoing)): iface=\(ifaceDesc) endpoint=\(endpointDesc)")
            eventHandler?(.ready)
            receiveLoop()
            do {
                let hello = try crypto.makeLocalHello()
                highPriorityQueue.append(.handshakeHello(hello))
                drainSendQueue()
            } catch {
                closeInternal(notifyClosed: false, errorMessage: "生成握手信息失败: \(error.localizedDescription)")
            }

        case .waiting(let error):
            DiagnosticLogger.shared.warn("net.peer", "连接等待中(outgoing=\(isOutgoing)): \(error.localizedDescription)")

        case .failed(let error):
            closeInternal(notifyClosed: false, errorMessage: "连接失败: \(error.localizedDescription)")

        case .cancelled:
            closeInternal(notifyClosed: true, errorMessage: nil)

        default:
            break
        }
    }

    private func receiveLoop() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    let frames = try self.codec.append(data)
                    DiagnosticLogger.shared.recordFrameBatchCount(frames.count)
                    var batchedCoalesced: [WireMessage] = []
                    batchedCoalesced.reserveCapacity(frames.count)
                    for frame in frames {
                        if let decoded = try self.decodeIncomingFrame(frame) {
                            Self.appendCoalescingHID(&batchedCoalesced, message: decoded)
                        }
                    }
                    for msg in batchedCoalesced {
                        self.eventHandler?(.message(msg))
                    }
                } catch {
                    DiagnosticLogger.shared.error("net.peer", "协议解包或解密失败: \(error.localizedDescription)")
                    self.closeInternal(notifyClosed: false, errorMessage: "协议解包或解密失败: \(error.localizedDescription)")
                    return
                }
            }

            if let error {
                self.closeInternal(notifyClosed: false, errorMessage: "接收数据异常: \(error.localizedDescription)")
                return
            }

            if isComplete {
                self.closeInternal(notifyClosed: true, errorMessage: nil)
                return
            }

            self.receiveLoop()
        }
    }

    private func decodeIncomingFrame(_ frame: RawFrame) throws -> WireMessage? {
        if frame.channel == .handshake {
            guard !hasCompletedCryptoHandshake else {
                throw CryptoError.decryptionFailed
            }
            let message = try WireMessageCodec.decode(frame.payload)
            guard case .handshakeHello(let remoteHello) = message else {
                throw WireCodingError.invalidPayload
            }
            let pairingCode = try crypto.processRemoteHello(remoteHello)
            hasCompletedCryptoHandshake = true
            let autoTrusted = trustedStore.isTrusted(
                deviceID: remoteHello.deviceID,
                identityPublicKeyBase64: remoteHello.identityPublicKeyBase64
            )
            eventHandler?(.handshakeCompleted(remoteHello: remoteHello, pairingCode: pairingCode, autoTrusted: autoTrusted))
            return nil
        }

        guard hasCompletedCryptoHandshake else {
            throw CryptoError.handshakeNotCompleted
        }
        let plaintext = try crypto.decrypt(frame.payload)
        return try WireMessageCodec.decode(plaintext)
    }

    private static func appendCoalescingHID(_ list: inout [WireMessage], message: WireMessage) {
        if case .hidMouseMove = message {
            DiagnosticLogger.shared.recordMouseMoveRecv()
        }
        if let last = list.last {
            switch (last, message) {
            case (.hidMouseMove(let ldx, let ldy, let lmask), .hidMouseMove(let dx, let dy, let mask)) where lmask == mask:
                DiagnosticLogger.shared.recordMouseMoveCoalescedRecv()
                list[list.count - 1] = .hidMouseMove(
                    dx: ldx + dx,
                    dy: ldy + dy,
                    buttonMask: mask
                )
                return
            case (.hidScroll(let ldx, let ldy, let lcont, let lflags), .hidScroll(let dx, let dy, let cont, let flags))
                where lcont == cont && lflags == flags:
                list[list.count - 1] = .hidScroll(
                    dx: ldx + dx,
                    dy: ldy + dy,
                    isContinuous: cont,
                    flags: flags
                )
                return
            default:
                break
            }
        }
        list.append(message)
    }

    private func drainSendQueue() {
        guard !isClosed, !isSending else { return }

        sendBatchBuffer.removeAll(keepingCapacity: true)
        if !highPriorityQueue.isEmpty {
            // 将积压的高优控制帧一次性加密合并写，彻底避免逐帧回调往返延迟
            let messages = highPriorityQueue
            highPriorityQueue.removeAll(keepingCapacity: true)
            do {
                for msg in messages {
                    let packet = try encodeAndPack(msg)
                    sendBatchBuffer.append(packet)
                }
            } catch {
                closeInternal(notifyClosed: false, errorMessage: "编码或加密发送失败: \(error.localizedDescription)")
                return
            }
        } else if hasCompletedCryptoHandshake, let bulkMsg = bulkProducer?() {
            do {
                sendBatchBuffer = try encodeAndPack(bulkMsg)
            } catch {
                closeInternal(notifyClosed: false, errorMessage: "编码或加密发送失败: \(error.localizedDescription)")
                return
            }
        } else {
            return
        }

        let outboundData = sendBatchBuffer
        isSending = true
        connection.send(content: outboundData, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.isSending = false
            if let error {
                self.closeInternal(notifyClosed: false, errorMessage: "发送失败: \(error.localizedDescription)")
                return
            }
            self.drainSendQueue()
        })
    }

    private func encodeAndPack(_ message: WireMessage) throws -> Data {
        let encoded = try WireMessageCodec.encode(message)
        let channel = message.channel
        let wirePayload: Data
        if channel == .handshake {
            wirePayload = encoded
        } else {
            wirePayload = try crypto.encrypt(encoded)
        }
        return try FrameCodec.pack(channel: channel, payload: wirePayload)
    }

    private func closeInternal(notifyClosed: Bool, errorMessage: String?) {
        guard !isClosed else { return }
        isClosed = true
        highPriorityQueue.removeAll()
        bulkProducer = nil
        connection.stateUpdateHandler = nil
        connection.cancel()

        let handler = eventHandler
        eventHandler = nil
        if let errorMessage {
            DiagnosticLogger.shared.warn("net.peer", "PeerConnection 异常关闭(outgoing=\(isOutgoing)): \(errorMessage)")
            handler?(.failed(errorMessage))
        } else if notifyClosed {
            DiagnosticLogger.shared.info("net.peer", "PeerConnection 正常关闭(outgoing=\(isOutgoing))")
            handler?(.closed)
        }
    }
}
