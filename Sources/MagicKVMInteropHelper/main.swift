import Foundation
import MagicKVMCore
import Network

/// 跨进程联调辅助工具：仅用于测试 Swift (macOS) <-> Rust (Windows) 真实 TCP 协议互通
final class InteropTransport: FileTransferTransport, @unchecked Sendable {
    var peer: PeerConnection?
    private var producer: (() -> WireMessage?)?
    private let lock = NSLock()

    func attach(_ conn: PeerConnection) {
        lock.lock()
        peer = conn
        let p = producer
        lock.unlock()
        conn.setBulkProducer(p)
    }

    func sendControlMessage(_ message: WireMessage) {
        peer?.send(message)
    }

    func registerBulkProducer(_ producer: (() -> WireMessage?)?) {
        lock.lock()
        self.producer = producer
        let p = peer
        lock.unlock()
        p?.setBulkProducer(producer)
    }

    func notifyBulkChunkReady() {
        peer?.notifyBulkAvailable()
    }
}

struct PeerReg: Decodable {
    let deviceID: String
    let publicKey: String
}

let args = CommandLine.arguments
guard args.count >= 4 else {
    fputs("Usage: MagicKVMInteropHelper <stateDir> <dropDir> <replySourceDir>\n", stderr)
    exit(2)
}

let stateDir = URL(fileURLWithPath: args[1], isDirectory: true)
let dropDir = URL(fileURLWithPath: args[2], isDirectory: true)
let replySourceDir = URL(fileURLWithPath: args[3], isDirectory: true)

let identity = try LocalIdentity.loadOrCreate(in: stateDir, deviceName: "Swift-Mac-Helper")
let store = try TrustedPeerStore(directoryURL: stateDir)

// 先从 stdin 预读 Rust 端身份信息以便收到连接时自动互信
if let line = readLine(), let lineData = line.data(using: .utf8) {
    let reg = try JSONDecoder().decode(PeerReg.self, from: lineData)
    try store.trust(TrustedPeer(
        deviceID: reg.deviceID,
        deviceName: "Rust-Win-Test",
        identityPublicKeyBase64: reg.publicKey
    ))
}

let transport = InteropTransport()
let transferEngine = FileTransferEngine(dropDirectoryURL: dropDir)
transferEngine.attach(transport: transport)

let doneSemaphore = DispatchSemaphore(value: 0)
let stateLock = NSLock()
var sawMouse = false
var sawClipboard = false
var sawSharedScreenshot = false
var sawEnterMulti = false
var sawLeaveEdge = false
var sawTransfer = false
var sentReply = false

@Sendable func maybeSendReply() {
    stateLock.lock()
    let ready = sawMouse && sawClipboard && sawSharedScreenshot && sawEnterMulti && sawLeaveEdge && sawTransfer && !sentReply
    if ready { sentReply = true }
    stateLock.unlock()

    guard ready else { return }
    transport.sendControlMessage(.clipboardText("ACK_FROM_SWIFT"))
    transport.sendControlMessage(.sharedScreenshot(pngData: Data([0x89, 0x50, 0x4E, 0x47, 0x11, 0x22, 0x33]), autoPin: true))
    transport.sendControlMessage(.enterRemoteMulti(
        returnEdge: .right,
        exitEdgesMask: ScreenEdge.left.bitMask | ScreenEdge.right.bitMask,
        normalizedPos: 0.25
    ))
    transport.sendControlMessage(.leaveRemoteEdge(exitEdge: .right, normalizedPos: 0.75))
    let fileURL = replySourceDir.appendingPathComponent("from_mac.txt")
    let dirURL = replySourceDir.appendingPathComponent("MacFolder", isDirectory: true)
    _ = try? transferEngine.enqueueSend(urls: [fileURL, dirURL], purpose: .dropZone)
}

transferEngine.onReceiveCompleted = { _, _ in
    stateLock.lock()
    sawTransfer = true
    stateLock.unlock()
    maybeSendReply()
}

let listenerQueue = DispatchQueue(label: "interop.listener")
let listener = try NWListener(using: PeerConnection.makeTCPParameters(), on: .any)

listener.stateUpdateHandler = { state in
    if case .ready = state, let port = listener.port?.rawValue {
        let info: [String: Any] = [
            "port": Int(port),
            "deviceID": identity.deviceID,
            "publicKey": identity.identityPublicKeyBase64
        ]
        if let json = try? JSONSerialization.data(withJSONObject: info),
           let str = String(data: json, encoding: .utf8) {
            print(str)
            fflush(stdout)
        }
    }
}

listener.newConnectionHandler = { nwConn in
    let peerConn = PeerConnection(
        connection: nwConn,
        isOutgoing: false,
        localIdentity: identity,
        trustedStore: store
    )
    transport.attach(peerConn)
    peerConn.start { event in
        switch event {
        case .handshakeCompleted(_, _, let autoTrusted):
            if autoTrusted {
                peerConn.send(.pairingDecision(accepted: true))
            }
        case .message(let msg):
            switch msg {
            case .hidMouseMove:
                stateLock.lock()
                sawMouse = true
                stateLock.unlock()
                maybeSendReply()
            case .clipboardText(let text) where text == "HELLO_FROM_RUST":
                stateLock.lock()
                sawClipboard = true
                stateLock.unlock()
                maybeSendReply()
            case .sharedScreenshot(let pngData, let autoPin) where autoPin && pngData == Data([0x89, 0x50, 0x4E, 0x47, 0xAA, 0xBB, 0xCC]):
                stateLock.lock()
                sawSharedScreenshot = true
                stateLock.unlock()
                maybeSendReply()
            case .enterRemoteMulti(let returnEdge, let exitEdgesMask, let normalizedPos)
                where returnEdge == .left && exitEdgesMask == (ScreenEdge.left.bitMask | ScreenEdge.top.bitMask) && abs(normalizedPos - 0.5) < 0.001:
                stateLock.lock()
                sawEnterMulti = true
                stateLock.unlock()
                maybeSendReply()
            case .leaveRemoteEdge(let exitEdge, let normalizedPos)
                where exitEdge == .top && abs(normalizedPos - 0.35) < 0.001:
                stateLock.lock()
                sawLeaveEdge = true
                stateLock.unlock()
                maybeSendReply()
            case .transferManifest, .transferChunk, .transferItemFinish, .transferBatchComplete, .transferError:
                transferEngine.handleIncomingMessage(msg)
            default:
                break
            }
        case .closed, .failed:
            doneSemaphore.signal()
        default:
            break
        }
    }
}

listener.start(queue: listenerQueue)
doneSemaphore.wait()
listener.cancel()
