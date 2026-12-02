import CryptoKit
import Foundation

public enum CryptoError: Error, LocalizedError, Equatable {
    case invalidStoredIdentity
    case invalidPublicKey
    case invalidSignature
    case handshakeNotCompleted
    case encryptionFailed
    case decryptionFailed
    case replayOrOutOfOrderNonce(expected: UInt64, actual: UInt64)

    public var errorDescription: String? {
        switch self {
        case .invalidStoredIdentity:
            return "本地设备身份密钥损坏"
        case .invalidPublicKey:
            return "对端公钥格式无效"
        case .invalidSignature:
            return "对端身份签名校验失败"
        case .handshakeNotCompleted:
            return "安全密钥协商尚未完成"
        case .encryptionFailed:
            return "消息加密失败"
        case .decryptionFailed:
            return "消息解密或认证标签校验失败"
        case .replayOrOutOfOrderNonce(let expected, let actual):
            return "消息序号异常（期望 \(expected)，收到 \(actual)）"
        }
    }
}

/// 对端操作系统平台标识
public enum PeerPlatform: String, Codable, Sendable, Equatable {
    case macos
    case windows

    public var displayName: String {
        switch self {
        case .macos: return "macOS"
        case .windows: return "Windows"
        }
    }
}

/// 握手初始消息（明文交换公钥与签名）
public struct HandshakeHello: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let deviceID: String
    public let deviceName: String
    public let platform: PeerPlatform
    public let identityPublicKeyBase64: String
    public let ephemeralPublicKeyBase64: String
    public let nonceBase64: String
    public let signatureBase64: String

    public init(
        protocolVersion: Int,
        deviceID: String,
        deviceName: String,
        platform: PeerPlatform = .macos,
        identityPublicKeyBase64: String,
        ephemeralPublicKeyBase64: String,
        nonceBase64: String,
        signatureBase64: String
    ) {
        self.protocolVersion = protocolVersion
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.platform = platform
        self.identityPublicKeyBase64 = identityPublicKeyBase64
        self.ephemeralPublicKeyBase64 = ephemeralPublicKeyBase64
        self.nonceBase64 = nonceBase64
        self.signatureBase64 = signatureBase64
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, deviceID, deviceName, platform
        case identityPublicKeyBase64, ephemeralPublicKeyBase64, nonceBase64, signatureBase64
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
        self.deviceID = try container.decode(String.self, forKey: .deviceID)
        self.deviceName = try container.decode(String.self, forKey: .deviceName)
        self.platform = try container.decodeIfPresent(PeerPlatform.self, forKey: .platform) ?? .macos
        self.identityPublicKeyBase64 = try container.decode(String.self, forKey: .identityPublicKeyBase64)
        self.ephemeralPublicKeyBase64 = try container.decode(String.self, forKey: .ephemeralPublicKeyBase64)
        self.nonceBase64 = try container.decode(String.self, forKey: .nonceBase64)
        self.signatureBase64 = try container.decode(String.self, forKey: .signatureBase64)
    }
}

/// 会话级端到端加密上下文（ECDH + HKDF-SHA256 + AES-GCM）
public final class SessionCrypto: @unchecked Sendable {
    public static let protocolVersion = 2

    private let localIdentity: LocalIdentity
    private let ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey
    private let localNonce: Data

    private let lock = NSLock()
    private var sessionKey: SymmetricKey?
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0
    private var sendDirectionSalt: UInt8 = 0
    private var recvDirectionSalt: UInt8 = 0

    public private(set) var pairingCode: String?
    public private(set) var remoteHello: HandshakeHello?

    public init(localIdentity: LocalIdentity) {
        self.localIdentity = localIdentity
        self.ephemeralPrivateKey = Curve25519.KeyAgreement.PrivateKey()
        var randomBytes = [UInt8](repeating: 0, count: 16)
        for idx in randomBytes.indices {
            randomBytes[idx] = UInt8.random(in: .min ... .max)
        }
        self.localNonce = Data(randomBytes)
    }

    /// 生成本端 Hello 握手包
    public func makeLocalHello() throws -> HandshakeHello {
        let ephemeralPub = ephemeralPrivateKey.publicKey.rawRepresentation
        let transcript = Self.signingTranscript(
            deviceID: localIdentity.deviceID,
            identityPub: localIdentity.identityPublicKeyData,
            ephemeralPub: ephemeralPub,
            nonce: localNonce
        )
        let signature = try localIdentity.signingPrivateKey.signature(for: transcript)
        return HandshakeHello(
            protocolVersion: Self.protocolVersion,
            deviceID: localIdentity.deviceID,
            deviceName: localIdentity.deviceName,
            platform: .macos,
            identityPublicKeyBase64: localIdentity.identityPublicKeyBase64,
            ephemeralPublicKeyBase64: ephemeralPub.base64EncodedString(),
            nonceBase64: localNonce.base64EncodedString(),
            signatureBase64: signature.base64EncodedString()
        )
    }

    /// 验证对端 Hello，派生会话密钥与 6 位双向一致性配对码
    @discardableResult
    public func processRemoteHello(_ hello: HandshakeHello) throws -> String {
        guard let remoteIdentityPubData = Data(base64Encoded: hello.identityPublicKeyBase64),
              let remoteEphemeralPubData = Data(base64Encoded: hello.ephemeralPublicKeyBase64),
              let remoteNonce = Data(base64Encoded: hello.nonceBase64),
              let signatureData = Data(base64Encoded: hello.signatureBase64)
        else {
            throw CryptoError.invalidPublicKey
        }

        let remoteSigningPub: Curve25519.Signing.PublicKey
        let remoteEphemeralPub: Curve25519.KeyAgreement.PublicKey
        do {
            remoteSigningPub = try Curve25519.Signing.PublicKey(rawRepresentation: remoteIdentityPubData)
            remoteEphemeralPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteEphemeralPubData)
        } catch {
            throw CryptoError.invalidPublicKey
        }

        let transcript = Self.signingTranscript(
            deviceID: hello.deviceID,
            identityPub: remoteIdentityPubData,
            ephemeralPub: remoteEphemeralPubData,
            nonce: remoteNonce
        )
        guard remoteSigningPub.isValidSignature(signatureData, for: transcript) else {
            throw CryptoError.invalidSignature
        }

        let sharedSecret = try ephemeralPrivateKey.sharedSecretFromKeyAgreement(with: remoteEphemeralPub)

        // 双方按字节序排序公钥与 nonce，保证双方派生出完全一致的盐值与配对码
        let localPub = localIdentity.identityPublicKeyData
        let localEph = ephemeralPrivateKey.publicKey.rawRepresentation
        let localIsSmaller = localPub.lexicographicallyPrecedes(remoteIdentityPubData)
            || (localPub == remoteIdentityPubData && localEph.lexicographicallyPrecedes(remoteEphemeralPubData))

        var sasInput = Data()
        var hkdfSalt = Data()
        if localIsSmaller {
            sasInput.append(localPub)
            sasInput.append(localEph)
            sasInput.append(remoteIdentityPubData)
            sasInput.append(remoteEphemeralPubData)
            hkdfSalt.append(localNonce)
            hkdfSalt.append(remoteNonce)
        } else {
            sasInput.append(remoteIdentityPubData)
            sasInput.append(remoteEphemeralPubData)
            sasInput.append(localPub)
            sasInput.append(localEph)
            hkdfSalt.append(remoteNonce)
            hkdfSalt.append(localNonce)
        }

        let derivedKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: hkdfSalt,
            sharedInfo: Data("MagicKVM-Session-v1".utf8),
            outputByteCount: 32
        )

        let digest = SHA256.hash(data: sasInput)
        let digestBytes = Array(digest)
        let rawNumber = (UInt32(digestBytes[0]) << 24)
            | (UInt32(digestBytes[1]) << 16)
            | (UInt32(digestBytes[2]) << 8)
            | UInt32(digestBytes[3])
        let codeInt = rawNumber % 1_000_000
        let formattedCode = String(format: "%03u %03u", codeInt / 1000, codeInt % 1000)

        lock.lock()
        defer { lock.unlock() }
        self.sessionKey = derivedKey
        self.sendCounter = 0
        self.recvCounter = 0
        self.sendDirectionSalt = localIsSmaller ? 0x01 : 0x02
        self.recvDirectionSalt = localIsSmaller ? 0x02 : 0x01
        self.pairingCode = formattedCode
        self.remoteHello = hello
        return formattedCode
    }

    public func encrypt(_ plaintext: Data) throws -> Data {
        lock.lock()
        guard let key = sessionKey else {
            lock.unlock()
            throw CryptoError.handshakeNotCompleted
        }
        let seq = sendCounter
        sendCounter &+= 1
        let dirSalt = sendDirectionSalt
        lock.unlock()

        let nonceData = makeGCMNonce(direction: dirSalt, sequence: seq)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        guard let combined = sealed.combined else {
            throw CryptoError.encryptionFailed
        }

        // 输出格式: [8字节大端序列号][AES-GCM combined(12字节nonce +密文 +16字节tag)]
        var output = Data(capacity: 8 + combined.count)
        var bigSeq = seq.bigEndian
        withUnsafeBytes(of: &bigSeq) { output.append(contentsOf: $0) }
        output.append(combined)
        return output
    }

    public func decrypt(_ packet: Data) throws -> Data {
        guard packet.count > 8 + 12 + 16 else {
            throw CryptoError.decryptionFailed
        }

        let seq: UInt64 = packet.prefix(8).withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt64.self).bigEndian
        }

        lock.lock()
        guard let key = sessionKey else {
            lock.unlock()
            throw CryptoError.handshakeNotCompleted
        }
        let expected = recvCounter
        guard seq == expected else {
            lock.unlock()
            throw CryptoError.replayOrOutOfOrderNonce(expected: expected, actual: seq)
        }
        let expectedNonceData = makeGCMNonce(direction: recvDirectionSalt, sequence: seq)
        recvCounter &+= 1
        lock.unlock()

        let combined = packet.dropFirst(8)
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.SealedBox(combined: combined)
        } catch {
            throw CryptoError.decryptionFailed
        }
        guard Data(sealedBox.nonce) == expectedNonceData else {
            throw CryptoError.decryptionFailed
        }

        do {
            return try AES.GCM.open(sealedBox, using: key)
        } catch {
            throw CryptoError.decryptionFailed
        }
    }

    private func makeGCMNonce(direction: UInt8, sequence: UInt64) -> Data {
        var data = Data(count: 12)
        data[0] = direction
        data[1] = 0x4D // 'M'
        data[2] = 0x4B // 'K'
        data[3] = 0x56 // 'V'
        var bigSeq = sequence.bigEndian
        withUnsafeBytes(of: &bigSeq) { bytes in
            data.replaceSubrange(4..<12, with: bytes)
        }
        return data
    }

    private static func signingTranscript(
        deviceID: String,
        identityPub: Data,
        ephemeralPub: Data,
        nonce: Data
    ) -> Data {
        var data = Data("MagicKVM-Identity-v1:".utf8)
        data.append(Data(deviceID.utf8))
        data.append(identityPub)
        data.append(ephemeralPub)
        data.append(nonce)
        return data
    }
}
