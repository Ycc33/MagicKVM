import CryptoKit
import Foundation

/// 基于 SHA-256 指纹的剪贴板内容去重器，用于防止对端回传、多跳中转环路以及重复写入系统剪贴板。
public struct ClipboardDeduplicator: Sendable {
    private var lastTextDigest: Data?
    private var lastImageDigest: Data?

    public init() {}

    /// 收到对端文本时调用：若与最近一次写入/发出的摘要一致则拒绝回环，否则记录并返回 `true`。
    public mutating func shouldAcceptAndMark(text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let digest = Data(SHA256.hash(data: Data(text.utf8)))
        if digest == lastTextDigest {
            return false
        }
        lastTextDigest = digest
        return true
    }

    /// 收到对端图片时调用：若与最近一次写入/发出的摘要一致则拒绝回环，否则记录并返回 `true`。
    public mutating func shouldAcceptAndMark(imagePNG: Data) -> Bool {
        guard !imagePNG.isEmpty else { return false }
        let digest = Data(SHA256.hash(data: imagePNG))
        if digest == lastImageDigest {
            return false
        }
        lastImageDigest = digest
        return true
    }

    /// 向对端发送文本前记录其摘要（当返回 `false` 表示非强制模式下与刚同步的内容相同）。
    @discardableResult
    public mutating func markSent(text: String) -> Bool {
        shouldAcceptAndMark(text: text)
    }

    /// 向对端发送图片前记录其摘要（当返回 `false` 表示非强制模式下与刚同步的图片相同）。
    @discardableResult
    public mutating func markSent(imagePNG: Data) -> Bool {
        shouldAcceptAndMark(imagePNG: imagePNG)
    }
}
