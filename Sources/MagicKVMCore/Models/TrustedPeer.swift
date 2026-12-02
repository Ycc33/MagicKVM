import CryptoKit
import Foundation

/// 已信任的局域网对端设备记录
public struct TrustedPeer: Codable, Identifiable, Equatable, Sendable {
    public let deviceID: String
    public var deviceName: String
    public let identityPublicKeyBase64: String
    public var addedAt: Date
    public var lastSeenAt: Date

    public var id: String { deviceID }

    public init(
        deviceID: String,
        deviceName: String,
        identityPublicKeyBase64: String,
        addedAt: Date = Date(),
        lastSeenAt: Date = Date()
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.identityPublicKeyBase64 = identityPublicKeyBase64
        self.addedAt = addedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// 本机持久化身份（UUID + Curve25519 签名密钥）
public struct LocalIdentity: Sendable {
    public let deviceID: String
    public let deviceName: String
    public let signingPrivateKey: Curve25519.Signing.PrivateKey

    public var identityPublicKeyData: Data {
        signingPrivateKey.publicKey.rawRepresentation
    }

    public var identityPublicKeyBase64: String {
        identityPublicKeyData.base64EncodedString()
    }

    public init(
        deviceID: String,
        deviceName: String,
        signingPrivateKey: Curve25519.Signing.PrivateKey
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.signingPrivateKey = signingPrivateKey
    }

    private struct StoredIdentity: Codable {
        let deviceID: String
        let privateKeyBase64: String
    }

    /// 从指定目录加载或生成本机持久化身份（测试与主应用可隔离存储目录）
    public static func loadOrCreate(
        in directoryURL: URL,
        deviceName: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) throws -> LocalIdentity {
        let fileURL = directoryURL.appendingPathComponent("identity.json")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(StoredIdentity.self, from: data)
            guard let keyData = Data(base64Encoded: decoded.privateKeyBase64) else {
                throw CryptoError.invalidStoredIdentity
            }
            let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
            return LocalIdentity(
                deviceID: decoded.deviceID,
                deviceName: deviceName,
                signingPrivateKey: privateKey
            )
        }

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let privateKey = Curve25519.Signing.PrivateKey()
        let deviceID = UUID().uuidString
        let stored = StoredIdentity(
            deviceID: deviceID,
            privateKeyBase64: privateKey.rawRepresentation.base64EncodedString()
        )
        let data = try JSONEncoder().encode(stored)
        try data.write(to: fileURL, options: .atomic)
        return LocalIdentity(
            deviceID: deviceID,
            deviceName: deviceName,
            signingPrivateKey: privateKey
        )
    }
}

/// 持久化信任列表管理（线程安全）
public final class TrustedPeerStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private var peers: [String: TrustedPeer] = [:]

    public init(directoryURL: URL) throws {
        self.fileURL = directoryURL.appendingPathComponent("trusted_peers.json")
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try load()
    }

    public func allPeers() -> [TrustedPeer] {
        lock.lock()
        defer { lock.unlock() }
        return peers.values.sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    public func peer(for deviceID: String) -> TrustedPeer? {
        lock.lock()
        defer { lock.unlock() }
        return peers[deviceID]
    }

    /// 验证设备是否已被信任且公钥未发生篡改
    public func isTrusted(deviceID: String, identityPublicKeyBase64: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = peers[deviceID] else { return false }
        return existing.identityPublicKeyBase64 == identityPublicKeyBase64
    }

    public func trust(_ peer: TrustedPeer) throws {
        lock.lock()
        defer { lock.unlock() }
        var updated = peer
        updated.lastSeenAt = Date()
        if let old = peers[peer.deviceID], old.identityPublicKeyBase64 == peer.identityPublicKeyBase64 {
            updated.addedAt = old.addedAt
        }
        peers[peer.deviceID] = updated
        try persistLocked()
    }

    public func remove(deviceID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        peers.removeValue(forKey: deviceID)
        try persistLocked()
    }

    private func load() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            peers = [:]
            return
        }
        let data = try Data(contentsOf: fileURL)
        let list = try JSONDecoder().decode([TrustedPeer].self, from: data)
        peers = Dictionary(uniqueKeysWithValues: list.map { ($0.deviceID, $0) })
    }

    private func persistLocked() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let list = peers.values.sorted { $0.deviceID < $1.deviceID }
        let data = try encoder.encode(list)
        try data.write(to: fileURL, options: .atomic)
    }
}
