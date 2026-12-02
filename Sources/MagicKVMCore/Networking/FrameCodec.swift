import Foundation

public enum FrameCodecError: Error, LocalizedError, Equatable {
    case frameTooLarge(size: Int, max: Int)
    case invalidChannel(UInt8)

    public var errorDescription: String? {
        switch self {
        case .frameTooLarge(let size, let max):
            return "帧大小超出限制（\(size) > \(max) 字节）"
        case .invalidChannel(let channel):
            return "非法帧通道号: \(channel)"
        }
    }
}

public struct RawFrame: Sendable, Equatable {
    public let channel: FrameChannel
    public let payload: Data

    public init(channel: FrameChannel, payload: Data) {
        self.channel = channel
        self.payload = payload
    }
}

/// 长度前缀流式拆包器
/// 线格式：[4字节 UInt32 大端 bodyLength（含1字节 channel + payload）][1字节 FrameChannel][payload]
public final class FrameCodec {
    public static let headerSize = 4
    /// 允许单帧最大 32 MB（用于支持较大切片或图片，同时防止畸形包 OOM）
    public static let maxBodyLength = 32 * 1024 * 1024

    private var buffer = Data()

    public init() {}

    public static func pack(channel: FrameChannel, payload: Data) throws -> Data {
        let bodyLength = 1 + payload.count
        guard bodyLength <= maxBodyLength else {
            throw FrameCodecError.frameTooLarge(size: bodyLength, max: maxBodyLength)
        }
        var out = Data(capacity: headerSize + bodyLength)
        var bigLen = UInt32(bodyLength).bigEndian
        withUnsafeBytes(of: &bigLen) { out.append(contentsOf: $0) }
        out.append(channel.rawValue)
        out.append(payload)
        return out
    }

    /// 喂入新收到的 TCP 字节流，返回所有已完整解析出的帧（读游标推进 + 单次残余压缩，避免循环 removeFirst 产生 O(N^2) 拷贝）
    public func append(_ data: Data) throws -> [RawFrame] {
        if !data.isEmpty {
            buffer.append(data)
        }
        var frames: [RawFrame] = []
        var readOffset = 0

        while buffer.count - readOffset >= Self.headerSize {
            let headerStart = buffer.startIndex + readOffset
            let bodyLength = Int(
                buffer[headerStart..<(headerStart + Self.headerSize)].withUnsafeBytes {
                    $0.loadUnaligned(as: UInt32.self).bigEndian
                }
            )

            guard bodyLength >= 1, bodyLength <= Self.maxBodyLength else {
                buffer.removeAll()
                throw FrameCodecError.frameTooLarge(size: bodyLength, max: Self.maxBodyLength)
            }

            let totalFrameLength = Self.headerSize + bodyLength
            guard buffer.count - readOffset >= totalFrameLength else {
                break
            }

            let channelByte = buffer[headerStart + Self.headerSize]
            guard let channel = FrameChannel(rawValue: channelByte) else {
                buffer.removeAll()
                throw FrameCodecError.invalidChannel(channelByte)
            }

            let payloadStart = headerStart + Self.headerSize + 1
            let payloadEnd = headerStart + totalFrameLength
            let payload = Data(buffer[payloadStart..<payloadEnd])

            frames.append(RawFrame(channel: channel, payload: payload))
            readOffset += totalFrameLength
        }

        if readOffset > 0 {
            if readOffset == buffer.count {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.removeFirst(readOffset)
            }
        }

        return frames
    }
}
