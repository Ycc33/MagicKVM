import Foundation

/// 传输通道类型（用于多路复用与发送优先级调度）
public enum FrameChannel: UInt8, Sendable {
    /// 握手明文通道（仅在建立会话密钥前用于交换 HandshakeHello）
    case handshake = 0x00
    /// 高优先级加密通道（配对确认、KVM 控制与键鼠 HID 事件、剪贴板元数据）
    case control = 0x01
    /// 低优先级加密通道（大文件分块传输，避免阻塞鼠标移动）
    case bulk = 0x02
}

/// 传输用途
public enum TransferPurpose: String, Codable, Sendable {
    /// 拖拽至屏幕边缘投送区：保存至用户接收目录并写入剪贴板
    case dropZone
    /// 跨机 Cmd+C / Cmd+V 复制文件：保存至临时剪贴板缓存并写入对端剪贴板
    case clipboardSync
    /// 跨屏无缝接力拖拽：永久保存至用户接收目录并立即触发目标端系统原生拖拽
    case dragRelay
}

/// 文件/目录清单中的单个条目
public struct TransferItemDescriptor: Codable, Sendable, Equatable {
    public let relativePath: String
    public let isDirectory: Bool
    public let byteSize: UInt64
    public let posixPermissions: UInt16

    public init(relativePath: String, isDirectory: Bool, byteSize: UInt64, posixPermissions: UInt16) {
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.byteSize = byteSize
        self.posixPermissions = posixPermissions
    }
}

/// 一次批量拖拽或复制的文件清单
public struct TransferManifest: Codable, Sendable, Equatable {
    public let batchID: String
    public let purpose: TransferPurpose
    public let topLevelNames: [String]
    public let items: [TransferItemDescriptor]
    public let totalBytes: UInt64

    public init(
        batchID: String,
        purpose: TransferPurpose,
        topLevelNames: [String],
        items: [TransferItemDescriptor],
        totalBytes: UInt64
    ) {
        self.batchID = batchID
        self.purpose = purpose
        self.topLevelNames = topLevelNames
        self.items = items
        self.totalBytes = totalBytes
    }
}

/// 所有网络层协议消息
public enum WireMessage: Sendable, Equatable {
    // 握手与配对
    case handshakeHello(HandshakeHello)
    case pairingDecision(accepted: Bool)
    case peerEdgeConfig(edgeTowardsPeer: ScreenEdge)

    // KVM 会话切换
    case enterRemote(returnEdge: ScreenEdge, normalizedPos: Double)
    case leaveRemote(normalizedPos: Double)
    case enterRemoteMulti(returnEdge: ScreenEdge, exitEdgesMask: UInt8, normalizedPos: Double)
    case leaveRemoteEdge(exitEdge: ScreenEdge, normalizedPos: Double)

    // HID 键鼠事件
    case hidMouseMove(dx: Double, dy: Double, buttonMask: UInt8)
    case hidMouseButton(button: UInt8, isDown: Bool, clickCount: Int64, flags: UInt64)
    case hidScroll(dx: Double, dy: Double, isContinuous: Bool, flags: UInt64)
    case hidKey(keyCode: UInt16, isDown: Bool, isRepeat: Bool, flags: UInt64)
    case hidFlagsChanged(keyCode: UInt16, flags: UInt64)

    // 剪贴板同步与局域网截图共享
    case clipboardText(String)
    case clipboardImagePNG(Data)
    case sharedScreenshot(pngData: Data, autoPin: Bool)

    // 文件流式传输与跨屏无缝接力拖拽
    case transferManifest(TransferManifest)
    case transferChunk(batchID: String, itemIndex: Int, offset: UInt64, data: Data)
    case transferItemFinish(batchID: String, itemIndex: Int, sha256Hex: String)
    case transferBatchComplete(batchID: String)
    case transferError(batchID: String, message: String)
    case dragRelayStart(batchID: String, topLevelNames: [String], totalBytes: UInt64)
    case dragRelayCancel(batchID: String)

    public var channel: FrameChannel {
        switch self {
        case .handshakeHello:
            return .handshake
        case .transferChunk:
            return .bulk
        default:
            return .control
        }
    }
}

public enum WireCodingError: Error, LocalizedError {
    case truncatedData
    case unknownTag(UInt8)
    case invalidUTF8
    case invalidPayload

    public var errorDescription: String? {
        switch self {
        case .truncatedData: return "协议数据帧被截断"
        case .unknownTag(let tag): return "未知协议消息标识: \(tag)"
        case .invalidUTF8: return "协议字符串编码无效"
        case .invalidPayload: return "协议载荷解析失败"
        }
    }
}

/// 消息载荷编解码：高频 HID 移动与文件分块使用紧凑二进制编码，其余控制消息使用 JSON 编码
public enum WireMessageCodec {
    private enum Tag: UInt8 {
        case jsonEnvelope = 0x01
        case hidMouseMove = 0x10
        case hidMouseButton = 0x11
        case hidScroll = 0x12
        case hidKey = 0x13
        case hidFlagsChanged = 0x14
        case transferChunk = 0x20
        case clipboardImagePNG = 0x30
        case sharedScreenshot = 0x31
        case enterRemoteMulti = 0x32
        case leaveRemoteEdge = 0x33
    }

    private enum JSONEnvelope: Codable, Equatable {
        case handshakeHello(HandshakeHello)
        case pairingDecision(accepted: Bool)
        case peerEdgeConfig(edgeTowardsPeer: ScreenEdge)
        case enterRemote(returnEdge: ScreenEdge, normalizedPos: Double)
        case leaveRemote(normalizedPos: Double)
        case clipboardText(String)
        case transferManifest(TransferManifest)
        case transferItemFinish(batchID: String, itemIndex: Int, sha256Hex: String)
        case transferBatchComplete(batchID: String)
        case transferError(batchID: String, message: String)
        case dragRelayStart(batchID: String, topLevelNames: [String], totalBytes: UInt64)
        case dragRelayCancel(batchID: String)

        private enum CodingKeys: String, CodingKey {
            case type
            case hello
            case accepted
            case edgeTowardsPeer
            case returnEdge
            case normalizedPos
            case text
            case manifest
            case batchID
            case itemIndex
            case sha256Hex
            case message
            case topLevelNames
            case totalBytes
        }

        private enum MessageType: String, Codable {
            case handshakeHello
            case pairingDecision
            case peerEdgeConfig
            case enterRemote
            case leaveRemote
            case clipboardText
            case transferManifest
            case transferItemFinish
            case transferBatchComplete
            case transferError
            case dragRelayStart
            case dragRelayCancel
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try container.decode(MessageType.self, forKey: .type)
            switch kind {
            case .handshakeHello:
                self = .handshakeHello(try container.decode(HandshakeHello.self, forKey: .hello))
            case .pairingDecision:
                self = .pairingDecision(accepted: try container.decode(Bool.self, forKey: .accepted))
            case .peerEdgeConfig:
                self = .peerEdgeConfig(edgeTowardsPeer: try container.decode(ScreenEdge.self, forKey: .edgeTowardsPeer))
            case .enterRemote:
                self = .enterRemote(
                    returnEdge: try container.decode(ScreenEdge.self, forKey: .returnEdge),
                    normalizedPos: try container.decode(Double.self, forKey: .normalizedPos)
                )
            case .leaveRemote:
                self = .leaveRemote(normalizedPos: try container.decode(Double.self, forKey: .normalizedPos))
            case .clipboardText:
                self = .clipboardText(try container.decode(String.self, forKey: .text))
            case .transferManifest:
                self = .transferManifest(try container.decode(TransferManifest.self, forKey: .manifest))
            case .transferItemFinish:
                self = .transferItemFinish(
                    batchID: try container.decode(String.self, forKey: .batchID),
                    itemIndex: try container.decode(Int.self, forKey: .itemIndex),
                    sha256Hex: try container.decode(String.self, forKey: .sha256Hex)
                )
            case .transferBatchComplete:
                self = .transferBatchComplete(batchID: try container.decode(String.self, forKey: .batchID))
            case .transferError:
                self = .transferError(
                    batchID: try container.decode(String.self, forKey: .batchID),
                    message: try container.decode(String.self, forKey: .message)
                )
            case .dragRelayStart:
                self = .dragRelayStart(
                    batchID: try container.decode(String.self, forKey: .batchID),
                    topLevelNames: try container.decode([String].self, forKey: .topLevelNames),
                    totalBytes: try container.decode(UInt64.self, forKey: .totalBytes)
                )
            case .dragRelayCancel:
                self = .dragRelayCancel(batchID: try container.decode(String.self, forKey: .batchID))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .handshakeHello(let hello):
                try container.encode(MessageType.handshakeHello, forKey: .type)
                try container.encode(hello, forKey: .hello)
            case .pairingDecision(let accepted):
                try container.encode(MessageType.pairingDecision, forKey: .type)
                try container.encode(accepted, forKey: .accepted)
            case .peerEdgeConfig(let edge):
                try container.encode(MessageType.peerEdgeConfig, forKey: .type)
                try container.encode(edge, forKey: .edgeTowardsPeer)
            case .enterRemote(let returnEdge, let normalizedPos):
                try container.encode(MessageType.enterRemote, forKey: .type)
                try container.encode(returnEdge, forKey: .returnEdge)
                try container.encode(normalizedPos, forKey: .normalizedPos)
            case .leaveRemote(let normalizedPos):
                try container.encode(MessageType.leaveRemote, forKey: .type)
                try container.encode(normalizedPos, forKey: .normalizedPos)
            case .clipboardText(let text):
                try container.encode(MessageType.clipboardText, forKey: .type)
                try container.encode(text, forKey: .text)
            case .transferManifest(let manifest):
                try container.encode(MessageType.transferManifest, forKey: .type)
                try container.encode(manifest, forKey: .manifest)
            case .transferItemFinish(let batchID, let itemIndex, let sha256Hex):
                try container.encode(MessageType.transferItemFinish, forKey: .type)
                try container.encode(batchID, forKey: .batchID)
                try container.encode(itemIndex, forKey: .itemIndex)
                try container.encode(sha256Hex, forKey: .sha256Hex)
            case .transferBatchComplete(let batchID):
                try container.encode(MessageType.transferBatchComplete, forKey: .type)
                try container.encode(batchID, forKey: .batchID)
            case .transferError(let batchID, let message):
                try container.encode(MessageType.transferError, forKey: .type)
                try container.encode(batchID, forKey: .batchID)
                try container.encode(message, forKey: .message)
            case .dragRelayStart(let batchID, let topLevelNames, let totalBytes):
                try container.encode(MessageType.dragRelayStart, forKey: .type)
                try container.encode(batchID, forKey: .batchID)
                try container.encode(topLevelNames, forKey: .topLevelNames)
                try container.encode(totalBytes, forKey: .totalBytes)
            case .dragRelayCancel(let batchID):
                try container.encode(MessageType.dragRelayCancel, forKey: .type)
                try container.encode(batchID, forKey: .batchID)
            }
        }
    }

    public static func encode(_ message: WireMessage) throws -> Data {
        var writer = BinaryWriter()
        switch message {
        case .hidMouseMove(let dx, let dy, let buttonMask):
            writer.writeUInt8(Tag.hidMouseMove.rawValue)
            writer.writeDouble(dx)
            writer.writeDouble(dy)
            writer.writeUInt8(buttonMask)
            return writer.data

        case .hidMouseButton(let button, let isDown, let clickCount, let flags):
            writer.writeUInt8(Tag.hidMouseButton.rawValue)
            writer.writeUInt8(button)
            writer.writeUInt8(isDown ? 1 : 0)
            writer.writeInt64(clickCount)
            writer.writeUInt64(flags)
            return writer.data

        case .hidScroll(let dx, let dy, let isContinuous, let flags):
            writer.writeUInt8(Tag.hidScroll.rawValue)
            writer.writeDouble(dx)
            writer.writeDouble(dy)
            writer.writeUInt8(isContinuous ? 1 : 0)
            writer.writeUInt64(flags)
            return writer.data

        case .hidKey(let keyCode, let isDown, let isRepeat, let flags):
            writer.writeUInt8(Tag.hidKey.rawValue)
            writer.writeUInt16(keyCode)
            writer.writeUInt8(isDown ? 1 : 0)
            writer.writeUInt8(isRepeat ? 1 : 0)
            writer.writeUInt64(flags)
            return writer.data

        case .hidFlagsChanged(let keyCode, let flags):
            writer.writeUInt8(Tag.hidFlagsChanged.rawValue)
            writer.writeUInt16(keyCode)
            writer.writeUInt64(flags)
            return writer.data

        case .transferChunk(let batchID, let itemIndex, let offset, let chunkData):
            guard let idData = batchID.data(using: .utf8), idData.count <= Int(UInt16.max) else {
                throw WireCodingError.invalidPayload
            }
            writer.writeUInt8(Tag.transferChunk.rawValue)
            writer.writeUInt16(UInt16(idData.count))
            writer.writeData(idData)
            writer.writeUInt32(UInt32(itemIndex))
            writer.writeUInt64(offset)
            writer.writeUInt32(UInt32(chunkData.count))
            writer.writeData(chunkData)
            return writer.data

        case .clipboardImagePNG(let pngData):
            writer.writeUInt8(Tag.clipboardImagePNG.rawValue)
            writer.writeUInt32(UInt32(pngData.count))
            writer.writeData(pngData)
            return writer.data

        case .sharedScreenshot(let pngData, let autoPin):
            writer.writeUInt8(Tag.sharedScreenshot.rawValue)
            writer.writeUInt8(autoPin ? 1 : 0)
            writer.writeUInt32(UInt32(pngData.count))
            writer.writeData(pngData)
            return writer.data

        case .enterRemoteMulti(let returnEdge, let exitEdgesMask, let normalizedPos):
            writer.writeUInt8(Tag.enterRemoteMulti.rawValue)
            writer.writeUInt8(returnEdge.u8Code)
            writer.writeUInt8(exitEdgesMask)
            writer.writeDouble(normalizedPos)
            return writer.data

        case .leaveRemoteEdge(let exitEdge, let normalizedPos):
            writer.writeUInt8(Tag.leaveRemoteEdge.rawValue)
            writer.writeUInt8(exitEdge.u8Code)
            writer.writeDouble(normalizedPos)
            return writer.data

        case .handshakeHello(let hello):
            return try encodeJSON(.handshakeHello(hello))
        case .pairingDecision(let accepted):
            return try encodeJSON(.pairingDecision(accepted: accepted))
        case .peerEdgeConfig(let edge):
            return try encodeJSON(.peerEdgeConfig(edgeTowardsPeer: edge))
        case .enterRemote(let returnEdge, let normalizedPos):
            return try encodeJSON(.enterRemote(returnEdge: returnEdge, normalizedPos: normalizedPos))
        case .leaveRemote(let normalizedPos):
            return try encodeJSON(.leaveRemote(normalizedPos: normalizedPos))
        case .clipboardText(let text):
            return try encodeJSON(.clipboardText(text))
        case .transferManifest(let manifest):
            return try encodeJSON(.transferManifest(manifest))
        case .transferItemFinish(let batchID, let itemIndex, let sha256Hex):
            return try encodeJSON(.transferItemFinish(batchID: batchID, itemIndex: itemIndex, sha256Hex: sha256Hex))
        case .transferBatchComplete(let batchID):
            return try encodeJSON(.transferBatchComplete(batchID: batchID))
        case .transferError(let batchID, let message):
            return try encodeJSON(.transferError(batchID: batchID, message: message))
        case .dragRelayStart(let batchID, let topLevelNames, let totalBytes):
            return try encodeJSON(.dragRelayStart(batchID: batchID, topLevelNames: topLevelNames, totalBytes: totalBytes))
        case .dragRelayCancel(let batchID):
            return try encodeJSON(.dragRelayCancel(batchID: batchID))
        }
    }

    public static func decode(_ data: Data) throws -> WireMessage {
        var reader = BinaryReader(data: data)
        let rawTag = try reader.readUInt8()
        guard let tag = Tag(rawValue: rawTag) else {
            throw WireCodingError.unknownTag(rawTag)
        }

        switch tag {
        case .jsonEnvelope:
            let jsonData = reader.remainingData()
            let env = try JSONDecoder().decode(JSONEnvelope.self, from: jsonData)
            switch env {
            case .handshakeHello(let hello): return .handshakeHello(hello)
            case .pairingDecision(let accepted): return .pairingDecision(accepted: accepted)
            case .peerEdgeConfig(let edge): return .peerEdgeConfig(edgeTowardsPeer: edge)
            case .enterRemote(let returnEdge, let pos): return .enterRemote(returnEdge: returnEdge, normalizedPos: pos)
            case .leaveRemote(let pos): return .leaveRemote(normalizedPos: pos)
            case .clipboardText(let text): return .clipboardText(text)
            case .transferManifest(let manifest): return .transferManifest(manifest)
            case .transferItemFinish(let batchID, let idx, let sha): return .transferItemFinish(batchID: batchID, itemIndex: idx, sha256Hex: sha)
            case .transferBatchComplete(let batchID): return .transferBatchComplete(batchID: batchID)
            case .transferError(let batchID, let message): return .transferError(batchID: batchID, message: message)
            case .dragRelayStart(let batchID, let names, let totalBytes):
                return .dragRelayStart(batchID: batchID, topLevelNames: names, totalBytes: totalBytes)
            case .dragRelayCancel(let batchID):
                return .dragRelayCancel(batchID: batchID)
            }

        case .hidMouseMove:
            let dx = try reader.readDouble()
            let dy = try reader.readDouble()
            let mask = try reader.readUInt8()
            return .hidMouseMove(dx: dx, dy: dy, buttonMask: mask)

        case .hidMouseButton:
            let button = try reader.readUInt8()
            let isDown = try reader.readUInt8() != 0
            let clickCount = try reader.readInt64()
            let flags = try reader.readUInt64()
            return .hidMouseButton(button: button, isDown: isDown, clickCount: clickCount, flags: flags)

        case .hidScroll:
            let dx = try reader.readDouble()
            let dy = try reader.readDouble()
            let isContinuous = try reader.readUInt8() != 0
            let flags = try reader.readUInt64()
            return .hidScroll(dx: dx, dy: dy, isContinuous: isContinuous, flags: flags)

        case .hidKey:
            let keyCode = try reader.readUInt16()
            let isDown = try reader.readUInt8() != 0
            let isRepeat = try reader.readUInt8() != 0
            let flags = try reader.readUInt64()
            return .hidKey(keyCode: keyCode, isDown: isDown, isRepeat: isRepeat, flags: flags)

        case .hidFlagsChanged:
            let keyCode = try reader.readUInt16()
            let flags = try reader.readUInt64()
            return .hidFlagsChanged(keyCode: keyCode, flags: flags)

        case .transferChunk:
            let idLen = Int(try reader.readUInt16())
            let idBytes = try reader.readData(count: idLen)
            guard let batchID = String(data: idBytes, encoding: .utf8) else {
                throw WireCodingError.invalidUTF8
            }
            let itemIndex = Int(try reader.readUInt32())
            let offset = try reader.readUInt64()
            let chunkLen = Int(try reader.readUInt32())
            let chunkData = try reader.readData(count: chunkLen)
            return .transferChunk(batchID: batchID, itemIndex: itemIndex, offset: offset, data: chunkData)

        case .clipboardImagePNG:
            let len = Int(try reader.readUInt32())
            let pngData = try reader.readData(count: len)
            return .clipboardImagePNG(pngData)

        case .sharedScreenshot:
            let autoPin = try reader.readUInt8() != 0
            let len = Int(try reader.readUInt32())
            let pngData = try reader.readData(count: len)
            return .sharedScreenshot(pngData: pngData, autoPin: autoPin)

        case .enterRemoteMulti:
            let edgeCode = try reader.readUInt8()
            guard let returnEdge = ScreenEdge(u8Code: edgeCode) else {
                throw WireCodingError.invalidPayload
            }
            let exitEdgesMask = try reader.readUInt8()
            let normalizedPos = try reader.readDouble()
            return .enterRemoteMulti(returnEdge: returnEdge, exitEdgesMask: exitEdgesMask, normalizedPos: normalizedPos)

        case .leaveRemoteEdge:
            let edgeCode = try reader.readUInt8()
            guard let exitEdge = ScreenEdge(u8Code: edgeCode) else {
                throw WireCodingError.invalidPayload
            }
            let normalizedPos = try reader.readDouble()
            return .leaveRemoteEdge(exitEdge: exitEdge, normalizedPos: normalizedPos)
        }
    }

    private static func encodeJSON(_ env: JSONEnvelope) throws -> Data {
        let jsonData = try JSONEncoder().encode(env)
        var out = Data(capacity: 1 + jsonData.count)
        out.append(Tag.jsonEnvelope.rawValue)
        out.append(jsonData)
        return out
    }
}

private struct BinaryWriter {
    var data = Data()

    mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeUInt16(_ value: UInt16) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt32(_ value: UInt32) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt64(_ value: UInt64) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    mutating func writeInt64(_ value: Int64) {
        writeUInt64(UInt64(bitPattern: value))
    }

    mutating func writeDouble(_ value: Double) {
        writeUInt64(value.bitPattern)
    }

    mutating func writeData(_ bytes: Data) {
        data.append(bytes)
    }
}

private struct BinaryReader {
    let data: Data
    var offset: Int = 0

    mutating func readUInt8() throws -> UInt8 {
        guard offset + 1 <= data.count else { throw WireCodingError.truncatedData }
        let val = data[data.startIndex + offset]
        offset += 1
        return val
    }

    mutating func readUInt16() throws -> UInt16 {
        let bytes = try readData(count: 2)
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).bigEndian }
    }

    mutating func readUInt32() throws -> UInt32 {
        let bytes = try readData(count: 4)
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
    }

    mutating func readUInt64() throws -> UInt64 {
        let bytes = try readData(count: 8)
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
    }

    mutating func readInt64() throws -> Int64 {
        Int64(bitPattern: try readUInt64())
    }

    mutating func readDouble() throws -> Double {
        Double(bitPattern: try readUInt64())
    }

    mutating func readData(count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else {
            throw WireCodingError.truncatedData
        }
        let start = data.startIndex + offset
        let slice = data[start ..< (start + count)]
        offset += count
        return Data(slice)
    }

    func remainingData() -> Data {
        guard offset <= data.count else { return Data() }
        return Data(data[(data.startIndex + offset)...])
    }
}
