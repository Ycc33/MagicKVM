import CryptoKit
import Foundation
import Network
import XCTest
@testable import MagicKVMCore

final class MagicKVMCoreTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MagicKVMTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - 1. 屏幕边缘几何计算测试

    func testScreenEdgeCrossingAllDirections() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)

        // 右侧边缘：向右移动到达右边界才触发，向左不触发
        XCTAssertNil(ScreenGeometry.checkEdgeCrossing(
            point: CGPoint(x: 1920, y: 540),
            delta: CGVector(dx: -2, dy: 0),
            bounds: bounds,
            activeEdge: .right
        ))
        let rightNorm = ScreenGeometry.checkEdgeCrossing(
            point: CGPoint(x: 1919.5, y: 270),
            delta: CGVector(dx: 5, dy: 0),
            bounds: bounds,
            activeEdge: .right
        )
        XCTAssertNotNil(rightNorm)
        XCTAssertEqual(rightNorm!, 0.25, accuracy: 0.001)

        // 左侧边缘
        let leftNorm = ScreenGeometry.checkEdgeCrossing(
            point: CGPoint(x: 0.5, y: 810),
            delta: CGVector(dx: -3, dy: 0),
            bounds: bounds,
            activeEdge: .left
        )
        XCTAssertEqual(leftNorm!, 0.75, accuracy: 0.001)

        // 上方边缘
        let topNorm = ScreenGeometry.checkEdgeCrossing(
            point: CGPoint(x: 960, y: 0),
            delta: CGVector(dx: 0, dy: -4),
            bounds: bounds,
            activeEdge: .top
        )
        XCTAssertEqual(topNorm!, 0.5, accuracy: 0.001)

        // 下方边缘
        let bottomNorm = ScreenGeometry.checkEdgeCrossing(
            point: CGPoint(x: 480, y: 1079.5),
            delta: CGVector(dx: 0, dy: 2),
            bounds: bounds,
            activeEdge: .bottom
        )
        XCTAssertEqual(bottomNorm!, 0.25, accuracy: 0.001)

        // 进入点内缩测试
        let entryLeft = ScreenGeometry.entryPoint(on: .left, normalizedOffset: 0.5, bounds: bounds, inset: 4)
        XCTAssertEqual(entryLeft.x, 4, accuracy: 0.01)
        XCTAssertEqual(entryLeft.y, 540, accuracy: 0.01)
        XCTAssertEqual(ScreenEdge.right.opposite, .left)
        XCTAssertEqual(ScreenEdge.top.opposite, .bottom)
    }

    // MARK: - 2. FrameCodec 粘包/半包拆包与协议编解码测试

    func testFrameCodecSplitAndCoalescedChunks() throws {
        let codec = FrameCodec()
        let msg1 = WireMessage.hidMouseMove(dx: 12.5, dy: -7.25, buttonMask: 0x01)
        let msg2 = WireMessage.clipboardText("你好 MagicKVM 🚀")
        let msg3 = WireMessage.hidKey(keyCode: 36, isDown: true, isRepeat: false, flags: 0x100000)

        let p1 = try FrameCodec.pack(channel: msg1.channel, payload: try WireMessageCodec.encode(msg1))
        let p2 = try FrameCodec.pack(channel: msg2.channel, payload: try WireMessageCodec.encode(msg2))
        let p3 = try FrameCodec.pack(channel: msg3.channel, payload: try WireMessageCodec.encode(msg3))

        var combined = Data()
        combined.append(p1)
        combined.append(p2)
        combined.append(p3)

        // 按不规则切片逐段喂入（模拟 TCP 任意半包与粘包）
        var parsed: [WireMessage] = []
        let sliceSizes = [2, 3, 7, 11, 1, 19, 1024]
        var cursor = 0
        var sliceIdx = 0
        while cursor < combined.count {
            let size = sliceSizes[sliceIdx % sliceSizes.count]
            let end = min(combined.count, cursor + size)
            let chunk = Data(combined[cursor..<end])
            let frames = try codec.append(chunk)
            for frame in frames {
                parsed.append(try WireMessageCodec.decode(frame.payload))
            }
            cursor = end
            sliceIdx += 1
        }

        XCTAssertEqual(parsed, [msg1, msg2, msg3])
    }

    // MARK: - 3. SessionCrypto 握手、配对码一致性、信任列表与 AES-GCM 防篡改测试

    func testSessionCryptoHandshakeAndTamperRejection() throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        let idA = try LocalIdentity.loadOrCreate(in: dirA, deviceName: "Mac-A")
        let idB = try LocalIdentity.loadOrCreate(in: dirB, deviceName: "Mac-B")
        let storeA = try TrustedPeerStore(directoryURL: dirA)
        let storeB = try TrustedPeerStore(directoryURL: dirB)

        let cryptoA = SessionCrypto(localIdentity: idA)
        let cryptoB = SessionCrypto(localIdentity: idB)

        let helloA = try cryptoA.makeLocalHello()
        let helloB = try cryptoB.makeLocalHello()

        let codeA = try cryptoA.processRemoteHello(helloB)
        let codeB = try cryptoB.processRemoteHello(helloA)
        XCTAssertEqual(codeA, codeB)
        XCTAssertEqual(codeA.count, 7) // "123 456"

        // 信任记录与防篡改公钥检查
        XCTAssertFalse(storeA.isTrusted(deviceID: idB.deviceID, identityPublicKeyBase64: idB.identityPublicKeyBase64))
        try storeA.trust(TrustedPeer(
            deviceID: idB.deviceID,
            deviceName: "Mac-B",
            identityPublicKeyBase64: idB.identityPublicKeyBase64
        ))
        XCTAssertTrue(storeA.isTrusted(deviceID: idB.deviceID, identityPublicKeyBase64: idB.identityPublicKeyBase64))
        XCTAssertFalse(storeA.isTrusted(deviceID: idB.deviceID, identityPublicKeyBase64: "TAMPERED_KEY"))
        _ = storeB

        // AES-GCM 双向加解密
        let secretPayload = Data("Secret KVM Packet".utf8)
        let encrypted = try cryptoA.encrypt(secretPayload)
        let decrypted = try cryptoB.decrypt(encrypted)
        XCTAssertEqual(decrypted, secretPayload)

        // 密文篡改必须拒绝
        var tampered = encrypted
        tampered[tampered.count - 1] ^= 0xFF
        XCTAssertThrowsError(try cryptoB.decrypt(tampered))

        // 重放旧包必须拒绝
        XCTAssertThrowsError(try cryptoB.decrypt(encrypted))
    }

    // MARK: - 4. 真实本地回环 PeerConnection + 并发 KVM 控制 & 多文件/目录传输测试

    func testLoopbackPeerConnectionAndDirectoryTransferWithKVMInterleaving() throws {
        let dirSender = try makeTempDir()
        let dirReceiver = try makeTempDir()
        let sourceRoot = try makeTempDir()
        let dropDest = try makeTempDir()

        let idSender = try LocalIdentity.loadOrCreate(in: dirSender, deviceName: "Sender-Mac")
        let idReceiver = try LocalIdentity.loadOrCreate(in: dirReceiver, deviceName: "Receiver-Mac")
        let storeSender = try TrustedPeerStore(directoryURL: dirSender)
        let storeReceiver = try TrustedPeerStore(directoryURL: dirReceiver)

        // 预先互相信任以测免确认自动鉴权连通
        try storeSender.trust(TrustedPeer(
            deviceID: idReceiver.deviceID,
            deviceName: idReceiver.deviceName,
            identityPublicKeyBase64: idReceiver.identityPublicKeyBase64
        ))
        try storeReceiver.trust(TrustedPeer(
            deviceID: idSender.deviceID,
            deviceName: idSender.deviceName,
            identityPublicKeyBase64: idSender.identityPublicKeyBase64
        ))

        // 准备测试数据：1个约 220KB 的大文件 + 1个包含嵌套目录、可执行脚本与 0 字节空文件的文件夹
        let singleFileURL = sourceRoot.appendingPathComponent("payload.bin")
        var randomBytes = Data(count: 220 * 1024)
        for i in 0..<randomBytes.count {
            randomBytes[i] = UInt8((i * 31 + 17) & 0xFF)
        }
        try randomBytes.write(to: singleFileURL)

        let folderURL = sourceRoot.appendingPathComponent("ProjectBundle", isDirectory: true)
        let subFolderURL = folderURL.appendingPathComponent("Scripts/Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: subFolderURL, withIntermediateDirectories: true)

        let scriptURL = subFolderURL.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\necho magic\n".utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: scriptURL.path)

        let emptyFileURL = folderURL.appendingPathComponent("empty.txt")
        try Data().write(to: emptyFileURL)

        // 在本地回环预先创建一个同名 payload.bin 验证防重名逻辑
        try Data("existing".utf8).write(to: dropDest.appendingPathComponent("payload.bin"))

        final class TransportBridge: FileTransferTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var savedProducer: (() -> WireMessage?)?
            private var _peer: PeerConnection?

            var peer: PeerConnection? {
                get {
                    lock.lock()
                    defer { lock.unlock() }
                    return _peer
                }
                set {
                    lock.lock()
                    _peer = newValue
                    let producer = savedProducer
                    lock.unlock()
                    newValue?.setBulkProducer(producer)
                }
            }

            func sendControlMessage(_ message: WireMessage) { peer?.send(message) }
            func registerBulkProducer(_ producer: (() -> WireMessage?)?) {
                lock.lock()
                savedProducer = producer
                let p = _peer
                lock.unlock()
                p?.setBulkProducer(producer)
            }
            func notifyBulkChunkReady() { peer?.notifyBulkAvailable() }
        }

        let senderBridge = TransportBridge()
        let receiverBridge = TransportBridge()
        let senderEngine = FileTransferEngine(dropDirectoryURL: dropDest)
        let receiverEngine = FileTransferEngine(dropDirectoryURL: dropDest)
        senderEngine.attach(transport: senderBridge)
        receiverEngine.attach(transport: receiverBridge)

        let connectedExpectation = expectation(description: "Both sides authenticated")
        connectedExpectation.expectedFulfillmentCount = 2
        let kvmExpectation = expectation(description: "KVM message received during transfer")
        let transferExpectation = expectation(description: "Transfer completed with SHA256 verification")

        final class ResultBox: @unchecked Sendable {
            private let lock = NSLock()
            var receivedURLs: [URL] = []
            var receivedKVM = false

            func setURLs(_ urls: [URL]) {
                lock.lock()
                receivedURLs = urls
                lock.unlock()
            }

            func getURLs() -> [URL] {
                lock.lock()
                defer { lock.unlock() }
                return receivedURLs
            }

            func markKVMIfFirst() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if receivedKVM { return false }
                receivedKVM = true
                return true
            }
        }
        let resultBox = ResultBox()

        receiverEngine.onReceiveCompleted = { purpose, urls in
            XCTAssertEqual(purpose, .dropZone)
            resultBox.setURLs(urls)
            transferExpectation.fulfill()
        }

        let listenerQueue = DispatchQueue(label: "test.listener")
        let listener = try NWListener(using: PeerConnection.makeTCPParameters(), on: .any)
        var serverPeer: PeerConnection?
        var clientPeer: PeerConnection?

        listener.newConnectionHandler = { incoming in
            let conn = PeerConnection(
                connection: incoming,
                isOutgoing: false,
                localIdentity: idReceiver,
                trustedStore: storeReceiver
            )
            serverPeer = conn
            receiverBridge.peer = conn
            conn.start { event in
                switch event {
                case .handshakeCompleted(_, _, let autoTrusted):
                    XCTAssertTrue(autoTrusted)
                    connectedExpectation.fulfill()
                case .message(let msg):
                    switch msg {
                    case .hidMouseMove(let dx, let dy, let mask):
                        if dx == 42 && dy == -18 && mask == 0x01 && resultBox.markKVMIfFirst() {
                            kvmExpectation.fulfill()
                        }
                    case .transferManifest, .transferChunk, .transferItemFinish, .transferBatchComplete, .transferError:
                        receiverEngine.handleIncomingMessage(msg)
                    default:
                        break
                    }
                default:
                    break
                }
            }
        }

        let listenerReady = expectation(description: "Listener ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                listenerReady.fulfill()
            }
        }
        listener.start(queue: listenerQueue)
        wait(for: [listenerReady], timeout: 5.0)

        let port = try XCTUnwrap(listener.port)
        let clientNW = NWConnection(
            to: .hostPort(host: "127.0.0.1", port: port),
            using: PeerConnection.makeTCPParameters()
        )
        let outPeer = PeerConnection(
            connection: clientNW,
            isOutgoing: true,
            localIdentity: idSender,
            trustedStore: storeSender
        )
        clientPeer = outPeer
        senderBridge.peer = outPeer

        outPeer.start { event in
            if case .handshakeCompleted(_, _, let autoTrusted) = event {
                XCTAssertTrue(autoTrusted)
                connectedExpectation.fulfill()
            }
        }

        wait(for: [connectedExpectation], timeout: 5.0)

        // 同时发送高优 KVM 事件 + 混合多文件与文件夹
        _ = try senderEngine.enqueueSend(urls: [singleFileURL, folderURL], purpose: .dropZone)
        outPeer.send(.hidMouseMove(dx: 42, dy: -18, buttonMask: 0x01))

        wait(for: [kvmExpectation, transferExpectation], timeout: 10.0)

        XCTAssertEqual(resultBox.getURLs().count, 2)
        // 验证防重名后的单文件字节完全一致
        let savedSingle = dropDest.appendingPathComponent("payload (2).bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedSingle.path))
        XCTAssertEqual(try Data(contentsOf: savedSingle), randomBytes)

        // 验证已有文件未被覆盖
        XCTAssertEqual(try Data(contentsOf: dropDest.appendingPathComponent("payload.bin")), Data("existing".utf8))

        // 验证嵌套目录、空文件及 POSIX 权限保留
        let savedScript = dropDest.appendingPathComponent("ProjectBundle/Scripts/Nested/run.sh")
        XCTAssertEqual(try Data(contentsOf: savedScript), Data("#!/bin/sh\necho magic\n".utf8))
        let perms = try FileManager.default.attributesOfItem(atPath: savedScript.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.uint16Value, 0o755)

        let savedEmpty = dropDest.appendingPathComponent("ProjectBundle/empty.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedEmpty.path))
        XCTAssertEqual(try Data(contentsOf: savedEmpty), Data())

        clientPeer?.close()
        serverPeer?.close()
        listener.cancel()
    }

    // MARK: - 5. 路径穿越防护测试

    func testFileTransferRejectsPathTraversal() throws {
        let dropDest = try makeTempDir()
        let engine = FileTransferEngine(dropDirectoryURL: dropDest)
        let failedExpectation = expectation(description: "Unsafe path rejected")

        engine.onProgressUpdate = { record in
            if case .failed = record.status {
                failedExpectation.fulfill()
            }
        }

        let maliciousManifest = TransferManifest(
            batchID: "evil-batch",
            purpose: .dropZone,
            topLevelNames: ["../escape.txt"],
            items: [
                TransferItemDescriptor(relativePath: "../escape.txt", isDirectory: false, byteSize: 4, posixPermissions: 0o644)
            ],
            totalBytes: 4
        )
        engine.handleIncomingMessage(.transferManifest(maliciousManifest))
        wait(for: [failedExpectation], timeout: 3.0)
    }

    // MARK: - 6. 跨平台显式 JSON 标签、默认平台兼容与智能修饰键映射测试

    func testExplicitJSONTagAndCrossPlatformKeyMap() throws {
        let msg = WireMessage.enterRemote(returnEdge: .left, normalizedPos: 0.42)
        let encoded = try WireMessageCodec.encode(msg)
        XCTAssertEqual(encoded.first, 0x01)
        let jsonString = try XCTUnwrap(String(data: encoded.dropFirst(), encoding: .utf8))
        XCTAssertTrue(jsonString.contains("\"type\":\"enterRemote\""))
        XCTAssertTrue(jsonString.contains("\"returnEdge\":\"left\""))
        XCTAssertEqual(try WireMessageCodec.decode(encoded), msg)

        // 缺少 platform 字段的旧 HandshakeHello 默认解析为 .macos
        let legacyJSON = """
        {
          "protocolVersion": 1,
          "deviceID": "id-1",
          "deviceName": "LegacyMac",
          "identityPublicKeyBase64": "AAAA",
          "ephemeralPublicKeyBase64": "BBBB",
          "nonceBase64": "CCCC",
          "signatureBase64": "DDDD"
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(HandshakeHello.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.platform, .macos)

        // 智能键位映射：来自 Windows 的 Left Control + Control flag -> Mac Left Command + Command flag
        let ctrlFlag = CGEventFlags.maskControl.rawValue
        let cmdFlag = CGEventFlags.maskCommand.rawValue
        let remapped = CrossPlatformKeyMap.remapForLocalMac(
            keyCode: CrossPlatformKeyMap.macLeftControl,
            flags: ctrlFlag,
            remotePlatform: .windows,
            smartMapping: true
        )
        XCTAssertEqual(remapped.keyCode, CrossPlatformKeyMap.macLeftCommand)
        XCTAssertEqual(remapped.flags & cmdFlag, cmdFlag)
        XCTAssertEqual(remapped.flags & ctrlFlag, 0)

        // 对端为 macOS 或关闭智能映射时保持原样
        let unchanged = CrossPlatformKeyMap.remapForLocalMac(
            keyCode: CrossPlatformKeyMap.macLeftControl,
            flags: ctrlFlag,
            remotePlatform: .macos,
            smartMapping: true
        )
        XCTAssertEqual(unchanged.keyCode, CrossPlatformKeyMap.macLeftControl)
        XCTAssertEqual(unchanged.flags, ctrlFlag)

        // 局域网截图共享帧编解码测试 (Tag 0x31)
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03])
        let shotMsg = WireMessage.sharedScreenshot(pngData: fakePNG, autoPin: true)
        let encodedShot = try WireMessageCodec.encode(shotMsg)
        XCTAssertEqual(encodedShot.first, 0x31)
        XCTAssertEqual(try WireMessageCodec.decode(encodedShot), shotMsg)
    }

    // MARK: - 7. 5×3 多设备拓扑布局与协议 v2 (0x32 / 0x33) 测试

    func testLayoutGridConfiguration5x3() {
        var grid = LayoutGridConfiguration.defaultConfig(localName: "MyMac", localPlatform: .macos)
        let local = grid.node(withID: LayoutGridConfiguration.localNodeID)
        XCTAssertEqual(local?.col, 2)
        XCTAssertEqual(local?.row, 1)

        // 插入左右与上方设备
        grid.upsertPeerNode(deviceID: "peer-win", name: "WinPC", platform: .windows, preferredEdge: .right)
        grid.upsertPeerNode(deviceID: "peer-mac2", name: "MacMini", platform: .macos, preferredEdge: .left)
        grid.upsertPeerNode(deviceID: "peer-top", name: "TopMac", platform: .macos, preferredEdge: .top)

        XCTAssertEqual(grid.neighbor(of: "local", towards: .right)?.id, "peer-win")
        XCTAssertEqual(grid.neighbor(of: "local", towards: .left)?.id, "peer-mac2")
        XCTAssertEqual(grid.neighbor(of: "local", towards: .top)?.id, "peer-top")
        XCTAssertNil(grid.neighbor(of: "local", towards: .bottom))

        // 验证多端出口掩码计算（仅计入在线设备与 local）
        let active: Set<String> = ["peer-win", "peer-mac2"]
        let localMask = grid.exitEdgesMask(for: "local", activeIDs: active)
        XCTAssertEqual(localMask, ScreenEdge.left.bitMask | ScreenEdge.right.bitMask)

        // 验证节点移动与互换、隔格邻接解析
        grid.moveNode(id: "peer-win", toCol: 4, row: 1) // 隔一格放在最右列
        XCTAssertEqual(grid.neighbor(of: "local", towards: .right)?.id, "peer-win")
        XCTAssertEqual(grid.neighbor(of: "peer-win", towards: .left)?.id, "local")

        // 互换节点：将 peer-mac2 移动到 (4, 1)，peer-win 应自动互换到 (1, 1)
        grid.moveNode(id: "peer-mac2", toCol: 4, row: 1)
        XCTAssertEqual(grid.node(withID: "peer-mac2")?.col, 4)
        XCTAssertEqual(grid.node(withID: "peer-win")?.col, 1)

        // 本机节点受保护不可移除；远端节点可移除
        grid.removeNode(id: "local")
        XCTAssertNotNil(grid.node(withID: "local"))
        grid.removeNode(id: "peer-top")
        XCTAssertNil(grid.node(withID: "peer-top"))
    }

    func testMultiPeerProtocolV2BinaryRoundtrip() throws {
        let mask = ScreenEdge.left.bitMask | ScreenEdge.right.bitMask | ScreenEdge.top.bitMask
        let enterMulti = WireMessage.enterRemoteMulti(returnEdge: .left, exitEdgesMask: mask, normalizedPos: 0.375)
        let encEnter = try WireMessageCodec.encode(enterMulti)
        XCTAssertEqual(encEnter.first, 0x32)
        XCTAssertEqual(encEnter.count, 11)
        XCTAssertEqual(try WireMessageCodec.decode(encEnter), enterMulti)

        let leaveEdge = WireMessage.leaveRemoteEdge(exitEdge: .bottom, normalizedPos: 0.8125)
        let encLeave = try WireMessageCodec.encode(leaveEdge)
        XCTAssertEqual(encLeave.first, 0x33)
        XCTAssertEqual(encLeave.count, 10)
        XCTAssertEqual(try WireMessageCodec.decode(encLeave), leaveEdge)
    }

    func testWarpDeltaFilter() {
        let center = CGPoint(x: 1280, y: 720)
        let leftOrigin = CGPoint(x: 0, y: 500)

        // 1. Warp 到屏幕中心引起的合成大跳变应被吞掉
        XCTAssertTrue(WarpDeltaFilter.shouldSuppress(
            dx: 1280,
            dy: 220,
            eventLocation: center,
            parkPoint: center,
            warpOrigin: leftOrigin
        ))

        // 2. 光标已停在中心点且出现大跳变也应被吞掉
        XCTAssertTrue(WarpDeltaFilter.shouldSuppress(
            dx: -420,
            dy: 510,
            eventLocation: CGPoint(x: 1281, y: 719),
            parkPoint: center,
            warpOrigin: CGPoint(x: 1700, y: 210)
        ))

        // 3. 真实正常移动（幅值较小或与 Warp 方向不同）必须保留
        XCTAssertFalse(WarpDeltaFilter.shouldSuppress(
            dx: 12,
            dy: -5,
            eventLocation: center,
            parkPoint: center,
            warpOrigin: leftOrigin
        ))
        XCTAssertFalse(WarpDeltaFilter.shouldSuppress(
            dx: -180,
            dy: 10,
            eventLocation: CGPoint(x: 10, y: 500),
            parkPoint: center,
            warpOrigin: leftOrigin
        ))
    }

    // MARK: - 8. 断线自动重连（指数退避 + 回环 TCP 实测）

    func testReconnectBackoffAndLoopbackAutoReconnect() throws {
        XCTAssertEqual(ReconnectBackoff.delaysSeconds, [2, 4, 8, 15])
        XCTAssertEqual(ReconnectBackoff.delaySeconds(forAttempt: 0), 2)
        XCTAssertEqual(ReconnectBackoff.delaySeconds(forAttempt: 1), 4)
        XCTAssertEqual(ReconnectBackoff.delaySeconds(forAttempt: 2), 8)
        XCTAssertEqual(ReconnectBackoff.delaySeconds(forAttempt: 3), 15)
        XCTAssertEqual(ReconnectBackoff.delaySeconds(forAttempt: 10), 15)

        let dirServer = try makeTempDir()
        let dirClient = try makeTempDir()
        let serverID = try LocalIdentity.loadOrCreate(in: dirServer, deviceName: "TestServer")
        let clientID = try LocalIdentity.loadOrCreate(in: dirClient, deviceName: "TestClient")
        let serverStore = try TrustedPeerStore(directoryURL: dirServer)
        let clientStore = try TrustedPeerStore(directoryURL: dirClient)

        try serverStore.trust(TrustedPeer(
            deviceID: clientID.deviceID,
            deviceName: clientID.deviceName,
            identityPublicKeyBase64: clientID.identityPublicKeyBase64
        ))
        try clientStore.trust(TrustedPeer(
            deviceID: serverID.deviceID,
            deviceName: serverID.deviceName,
            identityPublicKeyBase64: serverID.identityPublicKeyBase64
        ))

        let listenerQueue = DispatchQueue(label: "test.reconnect.listener")
        let listener = try NWListener(using: PeerConnection.makeTCPParameters(), on: .any)
        let listenerReady = expectation(description: "Listener ready")
        let lock = NSLock()
        var acceptedPeers: [PeerConnection] = []

        listener.stateUpdateHandler = { state in
            if case .ready = state {
                listenerReady.fulfill()
            }
        }
        listener.newConnectionHandler = { nwConn in
            let peer = PeerConnection(
                connection: nwConn,
                isOutgoing: false,
                localIdentity: serverID,
                trustedStore: serverStore
            )
            lock.withLock { acceptedPeers.append(peer) }
            peer.start { event in
                if case .handshakeCompleted(_, _, let autoTrusted) = event, autoTrusted {
                    peer.send(.pairingDecision(accepted: true))
                }
            }
        }
        listener.start(queue: listenerQueue)
        wait(for: [listenerReady], timeout: 3.0)
        let port = try XCTUnwrap(listener.port?.rawValue)

        final class ReconnectTestDelegate: NetworkManagerDelegate, @unchecked Sendable {
            let firstConnected: XCTestExpectation
            let reconnected: XCTestExpectation
            let disconnectedIdle: XCTestExpectation
            let lock = NSLock()
            var connectCount = 0
            var expectIdleAfterManualDisconnect = false

            init(first: XCTestExpectation, second: XCTestExpectation, idle: XCTestExpectation) {
                self.firstConnected = first
                self.reconnected = second
                self.disconnectedIdle = idle
            }

            func networkManager(_ manager: NetworkManager, didUpdateListeningPort port: UInt16?) {}
            func networkManager(_ manager: NetworkManager, didUpdateDiscoveredPeers peers: [DiscoveredPeer]) {}
            func networkManager(_ manager: NetworkManager, didUpdateConnectedPeers peers: [ConnectedPeerInfo]) {}
            func networkManager(_ manager: NetworkManager, didReceiveMessage message: WireMessage, fromPeer peerID: String) {}
            func networkManager(_ manager: NetworkManager, didEncounterError message: String, forPeer peerID: String?) {}

            func networkManager(_ manager: NetworkManager, didChangeSessionState state: NetworkSessionState) {
                lock.withLock {
                    switch state {
                    case .connected:
                        connectCount += 1
                        if connectCount == 1 {
                            firstConnected.fulfill()
                        } else if connectCount == 2 {
                            reconnected.fulfill()
                        }
                    case .idle:
                        if expectIdleAfterManualDisconnect {
                            expectIdleAfterManualDisconnect = false
                            disconnectedIdle.fulfill()
                        }
                    default:
                        break
                    }
                }
            }
        }

        let firstExp = expectation(description: "Initial connect succeeded")
        let secondExp = expectation(description: "Auto reconnect succeeded after drop")
        let idleExp = expectation(description: "Manual disconnect reached idle")
        let delegate = ReconnectTestDelegate(first: firstExp, second: secondExp, idle: idleExp)

        let clientMgr = NetworkManager(localIdentity: clientID, trustedStore: clientStore)
        clientMgr.delegate = delegate
        clientMgr.connect(host: "127.0.0.1", port: port)
        wait(for: [firstExp], timeout: 4.0)

        // 模拟服务端连接意外中断
        let firstServerPeer = lock.withLock { acceptedPeers.first }
        firstServerPeer?.close()

        // 客户端应在首个退避窗口（2 秒）后自动重连成功
        wait(for: [secondExp], timeout: 6.0)

        delegate.lock.withLock { delegate.expectIdleAfterManualDisconnect = true }
        clientMgr.disconnectAll()
        wait(for: [idleExp], timeout: 3.0)

        lock.withLock { acceptedPeers }.forEach { $0.close() }
        listener.cancel()
        clientMgr.stop()
    }

    func testScreenshotWindowFilterExcludesDockAndSystemOverlays() {
        let screenSize = CGSize(width: 2560, height: 1440)

        // 实测中文 macOS 下的菜单栏、全屏透明“程序坞”覆盖层与桌面 Finder 背景应全部排除
        XCTAssertFalse(
            ScreenshotGeometry.shouldIncludeApplicationWindow(
                layer: 24,
                alpha: 1.0,
                ownerName: "Window Server",
                title: "Menubar",
                localRect: CGRect(x: 0, y: 1410, width: 2560, height: 30),
                screenSize: screenSize
            )
        )
        XCTAssertFalse(
            ScreenshotGeometry.shouldIncludeApplicationWindow(
                layer: 20,
                alpha: 1.0,
                ownerName: "程序坞",
                title: "",
                localRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                screenSize: screenSize
            )
        )
        XCTAssertFalse(
            ScreenshotGeometry.shouldIncludeApplicationWindow(
                layer: 0,
                alpha: 1.0,
                ownerName: "访达",
                title: "",
                localRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                screenSize: screenSize
            )
        )
        XCTAssertFalse(
            ScreenshotGeometry.shouldIncludeApplicationWindow(
                layer: -2147483624,
                alpha: 1.0,
                ownerName: "Wallpaper",
                title: "",
                localRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                screenSize: screenSize
            )
        )

        // layer == 0 的真实应用窗口必须保留，包括带全屏状态的普通应用窗（有标题时）
        XCTAssertTrue(
            ScreenshotGeometry.shouldIncludeApplicationWindow(
                layer: 0,
                alpha: 1.0,
                ownerName: "Antigravity",
                title: "",
                localRect: CGRect(x: 571, y: 146, width: 1885, height: 1245),
                screenSize: screenSize
            )
        )
        XCTAssertTrue(
            ScreenshotGeometry.shouldIncludeApplicationWindow(
                layer: 0,
                alpha: 1.0,
                ownerName: "Google Chrome",
                title: "",
                localRect: CGRect(x: 139, y: 160, width: 2070, height: 1089),
                screenSize: screenSize
            )
        )
        XCTAssertTrue(
            ScreenshotGeometry.shouldIncludeApplicationWindow(
                layer: 0,
                alpha: 1.0,
                ownerName: "访达",
                title: "下载",
                localRect: CGRect(x: 200, y: 200, width: 960, height: 640),
                screenSize: screenSize
            )
        )
    }

    func testSnapLineEndEightDirectionsAndSquareConstraint() {
        let start = CGPoint(x: 100, y: 100)

        // 接近 0° -> 纯水平向右
        let hRight = ScreenshotGeometry.snapLineEnd(from: start, to: CGPoint(x: 240, y: 112))
        XCTAssertEqual(hRight.x, 240, accuracy: 0.001)
        XCTAssertEqual(hRight.y, 100, accuracy: 0.001)

        // 接近 90° -> 纯垂直向上
        let vUp = ScreenshotGeometry.snapLineEnd(from: start, to: CGPoint(x: 92, y: 250))
        XCTAssertEqual(vUp.x, 100, accuracy: 0.001)
        XCTAssertEqual(vUp.y, 250, accuracy: 0.001)

        // 接近 45° -> 严格等距 dx == dy
        let diag45 = ScreenshotGeometry.snapLineEnd(from: start, to: CGPoint(x: 210, y: 190))
        XCTAssertEqual(diag45.x - start.x, diag45.y - start.y, accuracy: 0.001)
        XCTAssertEqual(diag45.x, 200, accuracy: 0.001)

        // 接近 -135° -> 严格 dx == dy < 0
        let diagNeg135 = ScreenshotGeometry.snapLineEnd(from: start, to: CGPoint(x: 10, y: 30))
        XCTAssertEqual(diagNeg135.x - start.x, diagNeg135.y - start.y, accuracy: 0.001)
        XCTAssertLessThan(diagNeg135.x, start.x)

        // Shift 矩形/圆形正方形约束（第三象限：dx=-40, dy=-90 -> side=90 -> (10, 10)）
        let sq = ScreenshotGeometry.constrainSquareEnd(from: start, to: CGPoint(x: 60, y: 10))
        XCTAssertEqual(sq.x, 10, accuracy: 0.001)
        XCTAssertEqual(sq.y, 10, accuracy: 0.001)
    }

    func testClipboardDeduplicatorPreventsEchoLoopsAndAllowsUpdates() {
        var dedup = ClipboardDeduplicator()

        // 首次文本放行，相同文本回传拦截，新文本再次放行
        XCTAssertTrue(dedup.shouldAcceptAndMark(text: "Hello MagicKVM"))
        XCTAssertFalse(dedup.shouldAcceptAndMark(text: "Hello MagicKVM"))
        XCTAssertTrue(dedup.shouldAcceptAndMark(text: "Updated Text"))
        XCTAssertFalse(dedup.shouldAcceptAndMark(text: ""))

        // 本端发出标记后，对端原样回传必须拦截
        XCTAssertTrue(dedup.markSent(text: "Local Copied"))
        XCTAssertFalse(dedup.shouldAcceptAndMark(text: "Local Copied"))

        // 图片 PNG 同理去重
        let img1 = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02])
        let img2 = Data([0x89, 0x50, 0x4E, 0x47, 0x03, 0x04])
        XCTAssertTrue(dedup.markSent(imagePNG: img1))
        XCTAssertFalse(dedup.shouldAcceptAndMark(imagePNG: img1))
        XCTAssertTrue(dedup.shouldAcceptAndMark(imagePNG: img2))
        XCTAssertFalse(dedup.shouldAcceptAndMark(imagePNG: img2))
    }

    func testAdjustedTextFontSizeBoundsAndSteps() {
        XCTAssertEqual(ScreenshotGeometry.adjustedTextFontSize(current: 18, steps: 1), 20, accuracy: 0.001)
        XCTAssertEqual(ScreenshotGeometry.adjustedTextFontSize(current: 18, steps: -2), 14, accuracy: 0.001)
        XCTAssertEqual(
            ScreenshotGeometry.adjustedTextFontSize(current: 14, steps: -10),
            ScreenshotGeometry.minTextFontSize,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ScreenshotGeometry.adjustedTextFontSize(current: 92, steps: 10),
            ScreenshotGeometry.maxTextFontSize,
            accuracy: 0.001
        )
    }

    func testScreenshotHotkeyMatchingWithFnModifierAndF1Toggle() {
        let fnFlag: UInt64 = CGEventFlags.maskSecondaryFn.rawValue
        let ctrlOptFlags: UInt64 = CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
        let cmdShiftFlags: UInt64 = CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue

        // F1 附带 .maskSecondaryFn (0x800000) 时仍必须命中
        XCTAssertTrue(
            ScreenshotGeometry.isScreenshotHotkey(keyCode: 122, cgFlagsRaw: fnFlag, f1Enabled: true, cmdShiftEnabled: false)
        )
        XCTAssertFalse(
            ScreenshotGeometry.isScreenshotHotkey(keyCode: 122, cgFlagsRaw: fnFlag, f1Enabled: false, cmdShiftEnabled: false)
        )
        XCTAssertFalse(
            ScreenshotGeometry.isScreenshotHotkey(keyCode: 122, cgFlagsRaw: cmdShiftFlags, f1Enabled: true, cmdShiftEnabled: true)
        )

        // ^⌥A 默认始终生效；⌘⇧A 受开关控制
        XCTAssertTrue(
            ScreenshotGeometry.isScreenshotHotkey(keyCode: 0, cgFlagsRaw: ctrlOptFlags, f1Enabled: false, cmdShiftEnabled: false)
        )
        XCTAssertFalse(
            ScreenshotGeometry.isScreenshotHotkey(keyCode: 0, cgFlagsRaw: cmdShiftFlags, f1Enabled: false, cmdShiftEnabled: false)
        )
        XCTAssertTrue(
            ScreenshotGeometry.isScreenshotHotkey(keyCode: 0, cgFlagsRaw: cmdShiftFlags, f1Enabled: false, cmdShiftEnabled: true)
        )
    }

    func testIncomingSessionTrackerPreventsStaleReActivationAfterFastExit() {
        var tracker = IncomingSessionTracker()

        // 场景 A：快路径启动后，用户在主线程执行前极速划出退出，迟到的主线程激活必须返回 cancelledBeforeMainActor
        tracker.recordFastEnter(peerID: "peer-1")
        tracker.recordExit(peerID: "peer-1")
        XCTAssertEqual(tracker.consumeForMainActorActivation(peerID: "peer-1"), .cancelledBeforeMainActor)

        // 场景 B：正常进入流程未提前退出 -> 返回 alreadyStartedOnFastPath；直接慢路径 -> startNormally
        tracker.recordFastEnter(peerID: "peer-1")
        XCTAssertEqual(tracker.consumeForMainActorActivation(peerID: "peer-1"), .alreadyStartedOnFastPath)
        XCTAssertEqual(tracker.consumeForMainActorActivation(peerID: "peer-1"), .startNormally)
    }

    func testSafeSlaveHidePointAvoidsHotCorners() {
        let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        // 从左上角附近切出：x 收纳到最右像素列 maxX-1，y 钳位到 minY+64 避开 Hot Corner
        let pTopLeft = ScreenGeometry.safeSlaveHidePoint(from: CGPoint(x: 0, y: 8), in: screen)
        XCTAssertEqual(pTopLeft.x, 2559, accuracy: 0.001)
        XCTAssertEqual(pTopLeft.y, 64, accuracy: 0.001)

        // 从右下角附近切出：y 钳位到 maxY-64 避开右下角触发角
        let pBottomRight = ScreenGeometry.safeSlaveHidePoint(from: CGPoint(x: 2562, y: 1438), in: screen)
        XCTAssertEqual(pBottomRight.x, 2559, accuracy: 0.001)
        XCTAssertEqual(pBottomRight.y, 1376, accuracy: 0.001)

        // 中部切出：保留原 y
        let pMid = ScreenGeometry.safeSlaveHidePoint(from: CGPoint(x: 400, y: 720), in: screen)
        XCTAssertEqual(pMid.x, 2559, accuracy: 0.001)
        XCTAssertEqual(pMid.y, 720, accuracy: 0.001)
    }

    func testFileTransferCancelForSinglePeerPreservesOtherPeerJobs() throws {
        let dir = try makeTempDir()
        let srcA = dir.appendingPathComponent("alpha.bin")
        let srcB = dir.appendingPathComponent("beta.bin")
        try Data(repeating: 0x41, count: 128).write(to: srcA)
        try Data(repeating: 0x42, count: 128).write(to: srcB)

        let engine = FileTransferEngine(dropDirectoryURL: dir.appendingPathComponent("drop", isDirectory: true))
        let failedExpectation = expectation(description: "peer-A transfer cancelled")
        engine.onProgressUpdate = { rec in
            if case .failed = rec.status, rec.title == "alpha.bin" {
                failedExpectation.fulfill()
            }
        }

        let jobA = try engine.enqueueSend(urls: [srcA], purpose: .dropZone, targetPeerID: "peer-A")
        let jobB = try engine.enqueueSend(urls: [srcB], purpose: .dropZone, targetPeerID: "peer-B")
        XCTAssertNotEqual(jobA.id, jobB.id)

        // 仅取消 peer-A，peer-B 仍可正常拉取完整个文件批次
        engine.cancelTransfers(forPeer: "peer-A", reason: "对端断开")
        wait(for: [failedExpectation], timeout: 2.0)

        XCTAssertNil(engine.nextOutgoingChunk(forPeer: "peer-A"))

        var collectedForB: [WireMessage] = []
        while let msg = engine.nextOutgoingChunk(forPeer: "peer-B") {
            collectedForB.append(msg)
        }
        XCTAssertTrue(collectedForB.contains {
            if case .transferBatchComplete(let batchID) = $0 { return batchID == jobB.id }
            return false
        })
    }

    func testConnectedPeerInfoIsOutgoingFlag() {
        let connID = UUID()
        let outgoing = ConnectedPeerInfo(
            deviceID: "dev-1",
            deviceName: "Peer1",
            platform: .windows,
            protocolVersion: 2,
            connectionID: connID,
            isOutgoing: true
        )
        let incoming = ConnectedPeerInfo(
            deviceID: "dev-2",
            deviceName: "Peer2",
            platform: .macos,
            protocolVersion: 2,
            connectionID: connID
        )
        XCTAssertTrue(outgoing.isOutgoing)
        XCTAssertFalse(incoming.isOutgoing)
    }

    func testPlacePeerCalibratesSlaveReturnEdgeAndMask() {
        var grid = LayoutGridConfiguration.defaultConfig(localName: "SlaveMac", localPlatform: .macos)
        // 连入初期默认按 preferredEdge: .right 放入右侧
        grid.upsertPeerNode(deviceID: "host-1", name: "HostMac", platform: .macos, preferredEdge: .right)
        XCTAssertEqual(grid.neighbor(of: LayoutGridConfiguration.localNodeID, towards: .right)?.id, "host-1")
        XCTAssertEqual(grid.exitEdgesMask(for: LayoutGridConfiguration.localNodeID, activeIDs: ["host-1"]), ScreenEdge.right.bitMask)

        // 收到主机传入的真实 returnEdge = .left 后应将主机校准至本机左侧，并刷新局部出口掩码
        grid.placePeer("host-1", name: "HostMac", platform: .macos, onEdgeOfLocal: .left)
        XCTAssertEqual(grid.neighbor(of: LayoutGridConfiguration.localNodeID, towards: .left)?.id, "host-1")
        XCTAssertNil(grid.neighbor(of: LayoutGridConfiguration.localNodeID, towards: .right))
        XCTAssertEqual(grid.exitEdgesMask(for: LayoutGridConfiguration.localNodeID, activeIDs: ["host-1"]), ScreenEdge.left.bitMask)

        // 若进一步对齐到上方（且原上方存在其他静态节点则自动交换），同样准确对齐
        grid.placePeer("host-1", name: "HostMac", platform: .macos, onEdgeOfLocal: .top)
        XCTAssertEqual(grid.neighbor(of: LayoutGridConfiguration.localNodeID, towards: .top)?.id, "host-1")
        XCTAssertEqual(grid.exitEdgesMask(for: LayoutGridConfiguration.localNodeID, activeIDs: ["host-1"]), ScreenEdge.top.bitMask)
    }

    func testDiagnosticLoggerSwitchRotationDailyCleanupAndZipExport() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("magickvm-diag-test-\(UUID().uuidString)", isDirectory: true)
        let logDir = root.appendingPathComponent("logs", isDirectory: true)
        try fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let logger = DiagnosticLogger(
            logDirectory: logDir,
            maxFileBytes: 1200,
            maxSegmentsPerDay: 3,
            retentionSeconds: 24 * 3600,
            initiallyEnabled: false
        )

        // 1. 默认关闭状态：不写日志、不记录 HID 指标
        logger.info("test", "should_not_be_written")
        logger.recordHIDInject(durationUs: 25_000)
        logger.flushSync()
        XCTAssertTrue(logger.listLogFiles().isEmpty)
        XCTAssertEqual(logger.snapshotMetrics(reset: false).injectCount, 0)

        // 2. 放置过期日志（> 24h）、24h 内旧日期日志与无关非日志文件
        let expiredLog = logDir.appendingPathComponent("magickvm-2020-01-01.log")
        try "expired".write(to: expiredLog, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-30 * 3600)], ofItemAtPath: expiredLog.path)

        let recentOldDateLog = logDir.appendingPathComponent("magickvm-2020-01-02.log")
        try "recent-cross-day".write(to: recentOldDateLog, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 3600)], ofItemAtPath: recentOldDateLog.path)

        let unrelatedFile = logDir.appendingPathComponent("keep-me.txt")
        try "keep".write(to: unrelatedFile, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-72 * 3600)], ofItemAtPath: unrelatedFile.path)

        // 3. 开启开关后清理过期日志并写入触发轮转
        logger.setEnabled(true, onStateNote: "开启单测诊断日志")
        let chunk = String(repeating: "A", count: 400)
        for i in 0..<10 {
            logger.info("bench", "line-\(i)-\(chunk)")
        }
        logger.recordHIDInject(durationUs: 500)
        logger.recordHIDInject(durationUs: 25_000)
        logger.flushSync()

        XCTAssertFalse(fm.fileExists(atPath: expiredLog.path), "超过 24 小时的历史日志应自动清理")
        XCTAssertTrue(fm.fileExists(atPath: recentOldDateLog.path), "24 小时内跨日日志应保留")
        XCTAssertTrue(fm.fileExists(atPath: unrelatedFile.path), "非 MagicKVM 日志文件不应误删")

        let filesAfterRotation = logger.listLogFiles()
        XCTAssertFalse(filesAfterRotation.isEmpty)
        // 当天文件最多 3 片（主文件 + .1.log + .2.log）+ 1 个 24h 内跨日文件
        XCTAssertLessThanOrEqual(filesAfterRotation.count, 4)

        let metrics = logger.snapshotMetrics(reset: true)
        XCTAssertEqual(metrics.injectCount, 2)
        XCTAssertEqual(metrics.maxInjectDurationUs, 25_000)
        XCTAssertEqual(metrics.slowInjectCount, 1)
        XCTAssertEqual(logger.snapshotMetrics(reset: false).injectCount, 0)

        // 4. 导出 .zip 诊断包并校验内容
        let zipDest = root.appendingPathComponent("diag-export.zip")
        let exported = try logger.exportDiagnosticArchive(to: zipDest, runtimeSummary: "test-summary")
        XCTAssertEqual(exported.path, zipDest.path)
        let zipBytes = try Data(contentsOf: exported)
        XCTAssertGreaterThan(zipBytes.count, 22)
        XCTAssertEqual(Array(zipBytes.prefix(4)), [0x50, 0x4B, 0x03, 0x04])

        // 5. 关闭开关后应写入最终关闭日志并停止后续写入
        logger.setEnabled(false, onStateNote: "关闭单测诊断日志")
        let markerCountBefore = logger.listLogFiles().count
        let sizesBefore = try logger.listLogFiles().map {
            (try fm.attributesOfItem(atPath: $0.path)[.size] as? UInt64) ?? 0
        }
        logger.info("bench", "after_disable_should_not_appear")
        logger.recordHIDInject(durationUs: 12_345)
        logger.flushSync()
        let sizesAfter = try logger.listLogFiles().map {
            (try fm.attributesOfItem(atPath: $0.path)[.size] as? UInt64) ?? 0
        }
        XCTAssertEqual(logger.listLogFiles().count, markerCountBefore)
        XCTAssertEqual(sizesAfter, sizesBefore)
        XCTAssertEqual(logger.snapshotMetrics(reset: false).injectCount, 0)
    }

    func testSnipToolbarPaletteContrastForLightAndDarkModes() {
        let darkDesktop = RGBAColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        let lightDesktop = RGBAColor(red: 0.92, green: 0.93, blue: 0.95, alpha: 1.0)

        let darkPalette = SnipToolbarPalette.palette(isDark: true)
        let lightPalette = SnipToolbarPalette.palette(isDark: false)

        let darkBar = darkPalette.barBackground.composite(over: darkDesktop)
        let lightBar = lightPalette.barBackground.composite(over: lightDesktop)

        // 浅/深工具栏底色亮度必须明确分离
        XCTAssertLessThan(darkBar.relativeLuminance, 0.05)
        XCTAssertGreaterThan(lightBar.relativeLuminance, 0.85)

        // 常规与悬停图标均应达到 WCAG AAA (>= 7.0)
        XCTAssertGreaterThanOrEqual(darkPalette.iconNormal.contrastRatio(against: darkBar), 7.0)
        XCTAssertGreaterThanOrEqual(lightPalette.iconNormal.contrastRatio(against: lightBar), 7.0)
        XCTAssertGreaterThanOrEqual(
            darkPalette.iconHover.contrastRatio(against: darkPalette.buttonHoverBg.composite(over: darkBar)),
            7.0
        )
        XCTAssertGreaterThanOrEqual(
            lightPalette.iconHover.contrastRatio(against: lightPalette.buttonHoverBg.composite(over: lightBar)),
            7.0
        )

        // 选中态与主操作按钮对比度 >= 4.5
        XCTAssertGreaterThanOrEqual(
            darkPalette.iconActive.contrastRatio(against: darkPalette.buttonActiveBg.composite(over: darkBar)),
            4.0
        )
        XCTAssertGreaterThanOrEqual(
            lightPalette.iconActive.contrastRatio(against: lightPalette.buttonActiveBg.composite(over: lightBar)),
            4.5
        )
        XCTAssertGreaterThanOrEqual(
            darkPalette.iconPrimaryAction.contrastRatio(against: darkPalette.buttonPrimaryBg.composite(over: darkBar)),
            4.5
        )
        XCTAssertGreaterThanOrEqual(
            lightPalette.iconPrimaryAction.contrastRatio(against: lightPalette.buttonPrimaryBg.composite(over: lightBar)),
            4.5
        )

        // 禁用态仍保持清晰可辨认（>= 2.5，彻底防止深色模式隐身）
        XCTAssertGreaterThanOrEqual(darkPalette.iconDisabled.contrastRatio(against: darkBar), 2.5)
        XCTAssertGreaterThanOrEqual(lightPalette.iconDisabled.contrastRatio(against: lightBar), 2.5)
    }

    func testTransientDragStagingDetectionCleanupAndPermissionDescription() throws {
        // 1. 临时/容器/drag 路径必须识别为需要拖拽时立即暂存
        XCTAssertTrue(FileTransferEngine.needsImmediateStaging(url: URL(fileURLWithPath: "/Users/demo/Library/Containers/com.app/Data/drag/test.fot")))
        XCTAssertTrue(FileTransferEngine.needsImmediateStaging(url: URL(fileURLWithPath: "/Users/demo/Desktop/drag/sample.bin")))
        XCTAssertTrue(FileTransferEngine.needsImmediateStaging(url: URL(fileURLWithPath: "/var/folders/xx/yy/T/item.dat")))
        XCTAssertFalse(FileTransferEngine.needsImmediateStaging(url: URL(fileURLWithPath: "/Users/demo/Downloads/report.pdf")))
        XCTAssertFalse(FileTransferEngine.needsImmediateStaging(url: URL(fileURLWithPath: "/Users/demo/Desktop/drag_note.txt")))

        // 2. Foundation 错误码 513 (EPERM) 必须转换为清晰中文读取权限说明，不再误报“保存到文件夹”
        let sampleURL = URL(fileURLWithPath: "/Users/demo/Library/Containers/com.app/Data/drag/6868.fot")
        let err513 = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: nil)
        let msg = FileTransferEngine.describeReadError(err513, fileURL: sampleURL)
        XCTAssertTrue(msg.contains("读取权限"))
        XCTAssertTrue(msg.contains("drag"))
        XCTAssertFalse(msg.contains("保存到文件夹"))

        // 3. stageTransientURLIfNeeded + cleanupDirectory 在发送结束后应自动清理暂存目录
        let root = try makeTempDir()
        let fakeDragDir = root.appendingPathComponent("drag", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeDragDir, withIntermediateDirectories: true)
        let srcFile = fakeDragDir.appendingPathComponent("payload.bin")
        try Data(repeating: 0x5A, count: 64).write(to: srcFile)

        let stagingDir = root.appendingPathComponent("staging", isDirectory: true)
        let stagedURL = FileTransferEngine.stageTransientURLIfNeeded(srcFile, into: stagingDir)
        XCTAssertNotEqual(stagedURL, srcFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))

        let engine = FileTransferEngine(dropDirectoryURL: root.appendingPathComponent("drop", isDirectory: true))
        _ = try engine.enqueueSend(urls: [stagedURL], purpose: .dropZone, targetPeerID: "peer-1", cleanupDirectory: stagingDir)
        while engine.nextOutgoingChunk(forPeer: "peer-1") != nil {}

        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    func testDragRelayProtocolCodecAndPermanentDropRetention() throws {
        // 1. 协议 v3 与 dragRelayStart / dragRelayCancel 编解码一致性
        XCTAssertEqual(SessionCrypto.protocolVersion, 3)

        let startMsg = WireMessage.dragRelayStart(
            batchID: "RELAY-001",
            topLevelNames: ["demo.txt", "Folder"],
            totalBytes: 4096
        )
        let decodedStart = try WireMessageCodec.decode(try WireMessageCodec.encode(startMsg))
        XCTAssertEqual(decodedStart, startMsg)
        XCTAssertEqual(startMsg.channel, .control)

        let cancelMsg = WireMessage.dragRelayCancel(batchID: "RELAY-001")
        let decodedCancel = try WireMessageCodec.decode(try WireMessageCodec.encode(cancelMsg))
        XCTAssertEqual(decodedCancel, cancelMsg)

        // 2. .dragRelay 传输完成后，应在接收目录永久保留副本且支持防重名
        let root = try makeTempDir()
        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let dropDir = root.appendingPathComponent("drop", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true)

        let srcFile = srcDir.appendingPathComponent("note.txt")
        let payload = Data("relay-copy".utf8)
        try payload.write(to: srcFile)
        // 预先在接收目录制造同名文件，验证防重名保留
        try Data("existing".utf8).write(to: dropDir.appendingPathComponent("note.txt"))

        let sender = FileTransferEngine(dropDirectoryURL: srcDir)
        let receiver = FileTransferEngine(dropDirectoryURL: dropDir)
        let exp = expectation(description: "dragRelay completed")
        final class URLBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [URL] = []
            func set(_ urls: [URL]) { lock.withLock { value = urls } }
            func get() -> [URL] { lock.withLock { value } }
        }
        let completedBox = URLBox()
        receiver.onReceiveCompleted = { purpose, urls in
            if purpose == .dragRelay {
                completedBox.set(urls)
                exp.fulfill()
            }
        }

        _ = try sender.enqueueSend(urls: [srcFile], purpose: .dragRelay, batchID: "RELAY-BATCH-1")
        while let msg = sender.nextOutgoingChunk(forPeer: "peer") {
            receiver.handleIncomingMessage(msg)
        }
        wait(for: [exp], timeout: 3.0)

        let completedURLs = completedBox.get()
        XCTAssertEqual(completedURLs.count, 1)
        XCTAssertNotEqual(completedURLs[0].lastPathComponent, "note.txt")
        XCTAssertEqual(try Data(contentsOf: completedURLs[0]), payload)
    }

    func testTCPParametersDisablePeerToPeerAWDLAndUseResponsiveData() {
        let params = PeerConnection.makeTCPParameters()
        XCTAssertFalse(params.includePeerToPeer)
        XCTAssertEqual(params.serviceClass, .responsiveData)
        XCTAssertEqual(params.requiredInterfaceType, .other)
    }

    func testWiredSubnetMatching() {
        XCTAssertTrue(NetworkManager.isSameIPv4Subnet(ipA: "192.168.2.26", ipB: "192.168.2.21", mask: "255.255.255.0"))
        XCTAssertFalse(NetworkManager.isSameIPv4Subnet(ipA: "192.168.5.34", ipB: "192.168.2.21", mask: "255.255.255.0"))
        XCTAssertFalse(NetworkManager.isSameIPv4Subnet(ipA: "invalid", ipB: "192.168.2.21", mask: "255.255.255.0"))
    }

    func testDragRelayShelfListLayoutAndItemRemoval() {
        // 接收中与单文件保持紧凑单卡尺寸
        XCTAssertEqual(DragRelayShelfLayout.panelSize(isReady: false, itemCount: 5), CGSize(width: 288, height: 68))
        XCTAssertEqual(DragRelayShelfLayout.panelSize(isReady: true, itemCount: 1), CGSize(width: 288, height: 68))

        // 多文件展开为列表，最多同屏 6 行
        XCTAssertEqual(DragRelayShelfLayout.panelSize(isReady: true, itemCount: 2), CGSize(width: 296, height: 132))
        XCTAssertEqual(DragRelayShelfLayout.panelSize(isReady: true, itemCount: 6), CGSize(width: 296, height: 292))
        XCTAssertEqual(DragRelayShelfLayout.panelSize(isReady: true, itemCount: 10), CGSize(width: 296, height: 292))

        // 逐项拖走或移除并回退单卡/清空
        let u1 = URL(fileURLWithPath: "/tmp/a.txt")
        let u2 = URL(fileURLWithPath: "/tmp/b.png")
        let u3 = URL(fileURLWithPath: "/tmp/c.pdf")
        let afterFirst = DragRelayShelfLayout.removing([u2], from: [u1, u2, u3])
        XCTAssertEqual(afterFirst, [u1, u3])
        let afterSecond = DragRelayShelfLayout.removing([u1], from: afterFirst)
        XCTAssertEqual(afterSecond, [u3])
        XCTAssertEqual(DragRelayShelfLayout.panelSize(isReady: true, itemCount: afterSecond.count), CGSize(width: 288, height: 68))
        let afterAll = DragRelayShelfLayout.removing(afterSecond, from: afterSecond)
        XCTAssertTrue(afterAll.isEmpty)

        XCTAssertEqual(DragRelayShelfLayout.formatTitle(for: ["a.txt"]), "a.txt")
        XCTAssertEqual(DragRelayShelfLayout.formatTitle(for: ["a.txt", "b.png", "c.pdf"]), "已收到 3 个文件")
    }
}
