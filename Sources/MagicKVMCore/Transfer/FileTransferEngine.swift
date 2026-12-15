import CryptoKit
import Foundation

public enum TransferDirection: String, Sendable {
    case sending
    case receiving
}

public enum TransferStatus: Equatable, Sendable {
    case inProgress
    case completed
    case failed(String)
}

public struct TransferProgressRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let direction: TransferDirection
    public let purpose: TransferPurpose
    public let title: String
    public let totalBytes: UInt64
    public var completedBytes: UInt64
    public var status: TransferStatus
    public var savedURLs: [URL]

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, Double(completedBytes) / Double(totalBytes))
    }
}

public protocol FileTransferTransport: AnyObject {
    func sendControlMessage(_ message: WireMessage)
    func registerBulkProducer(_ producer: (() -> WireMessage?)?)
    func notifyBulkChunkReady()
    func notifyBulkChunkReady(forPeer peerID: String?)
}

public extension FileTransferTransport {
    func notifyBulkChunkReady(forPeer peerID: String?) {
        notifyBulkChunkReady()
    }
}

public enum FileTransferError: Error, LocalizedError {
    case emptySelection
    case unsafeRelativePath(String)
    case missingActiveBatch(String)
    case itemIndexOutOfRange(Int)
    case offsetMismatch(expected: UInt64, actual: UInt64)
    case sha256Mismatch(path: String)
    case fileWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptySelection:
            return "未选择任何可传输的文件或文件夹"
        case .unsafeRelativePath(let path):
            return "拒绝不安全的相对路径: \(path)"
        case .missingActiveBatch(let batchID):
            return "找不到对应的传输批次: \(batchID)"
        case .itemIndexOutOfRange(let idx):
            return "文件条目索引越界: \(idx)"
        case .offsetMismatch(let expected, let actual):
            return "文件偏移量不匹配（期望 \(expected)，收到 \(actual)）"
        case .sha256Mismatch(let path):
            return "文件 SHA-256 校验失败，已丢弃损坏文件: \(path)"
        case .fileWriteFailed(let reason):
            return "写入文件失败: \(reason)"
        }
    }
}

/// 流式多文件与递归文件夹传输引擎（32KB 分块 + SHA-256 校验 + 防重名 + 路径穿越防护）
public final class FileTransferEngine: @unchecked Sendable {
    public static let chunkSize = 64 * 1024

    public var onProgressUpdate: (@Sendable (TransferProgressRecord) -> Void)?
    public var onReceiveCompleted: (@Sendable (TransferPurpose, [URL]) -> Void)?

    private weak var transport: FileTransferTransport?
    private let queue = DispatchQueue(label: "com.magickvm.filetransfer", qos: .utility)

    // 发送状态（支持排队多个批次，串行或按目标设备拉取发送）
    private struct OutgoingJob {
        let targetPeerID: String?
        let manifest: TransferManifest
        let sourceFiles: [Int: URL] // itemIndex -> local file URL
        let cleanupDirectory: URL?
        var hasSentManifest: Bool = false
        var hasCompletedBatch: Bool = false
        var currentItemIndex: Int = 0
        var currentHandle: FileHandle?
        var currentSecurityScopedURL: URL?
        var currentHasher: SHA256?
        var currentOffset: UInt64 = 0
        var sentBytes: UInt64 = 0
    }

    // 接收状态
    private struct IncomingJob {
        let senderPeerID: String?
        let manifest: TransferManifest
        let rootDestinationDir: URL
        let topLevelMappedNames: [String: String] // 原始顶层名 -> 防重名后的名称
        let topLevelFinalURLs: [URL]
        var receivedBytes: UInt64 = 0
        var currentItemIndex: Int?
        var currentTempURL: URL?
        var currentFinalURL: URL?
        var currentHandle: FileHandle?
        var currentHasher: SHA256?
        var currentOffset: UInt64 = 0
    }

    private var outgoingQueue: [OutgoingJob] = []
    private var incomingJobs: [String: IncomingJob] = [:]
    private var dropDirectoryURL: URL
    private let clipboardCacheRootURL: URL

    public init(
        dropDirectoryURL: URL,
        clipboardCacheRootURL: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MagicKVM/Clipboard", isDirectory: true)
    ) {
        self.dropDirectoryURL = dropDirectoryURL
        self.clipboardCacheRootURL = clipboardCacheRootURL
    }

    public func attach(transport: FileTransferTransport) {
        queue.async { [self] in
            self.transport = transport
            transport.registerBulkProducer { [weak self] in
                self?.nextOutgoingChunkSync()
            }
        }
    }

    public func updateDropDirectory(_ url: URL) {
        queue.async {
            self.dropDirectoryURL = url
        }
    }

    /// 重置所有未完成传输（断连时调用并向上层报错）
    public func cancelAllActiveTransfers(reason: String) {
        queue.async {
            for job in self.outgoingQueue {
                try? job.currentHandle?.close()
                self.cleanupOutgoingJobLocked(job)
                self.emitProgress(
                    id: job.manifest.batchID,
                    direction: .sending,
                    purpose: job.manifest.purpose,
                    title: Self.formatTitle(job.manifest.topLevelNames),
                    totalBytes: job.manifest.totalBytes,
                    completedBytes: job.sentBytes,
                    status: .failed(reason),
                    savedURLs: []
                )
            }
            self.outgoingQueue.removeAll()

            for (_, job) in self.incomingJobs {
                try? job.currentHandle?.close()
                if let temp = job.currentTempURL {
                    try? FileManager.default.removeItem(at: temp)
                }
                self.emitProgress(
                    id: job.manifest.batchID,
                    direction: .receiving,
                    purpose: job.manifest.purpose,
                    title: Self.formatTitle(job.manifest.topLevelNames),
                    totalBytes: job.manifest.totalBytes,
                    completedBytes: job.receivedBytes,
                    status: .failed(reason),
                    savedURLs: []
                )
            }
            self.incomingJobs.removeAll()
        }
    }

    /// 仅取消指定对端的未完成收发传输，避免多机连接时误伤其他在线对端
    public func cancelTransfers(forPeer peerID: String, reason: String) {
        queue.async {
            var remainingOutgoing: [OutgoingJob] = []
            remainingOutgoing.reserveCapacity(self.outgoingQueue.count)
            for job in self.outgoingQueue {
                if job.targetPeerID == peerID {
                    try? job.currentHandle?.close()
                    self.cleanupOutgoingJobLocked(job)
                    self.emitProgress(
                        id: job.manifest.batchID,
                        direction: .sending,
                        purpose: job.manifest.purpose,
                        title: Self.formatTitle(job.manifest.topLevelNames),
                        totalBytes: job.manifest.totalBytes,
                        completedBytes: job.sentBytes,
                        status: .failed(reason),
                        savedURLs: []
                    )
                } else {
                    remainingOutgoing.append(job)
                }
            }
            self.outgoingQueue = remainingOutgoing

            let matchingIncomingIDs = self.incomingJobs.compactMap { batchID, job in
                job.senderPeerID == peerID ? batchID : nil
            }
            for batchID in matchingIncomingIDs {
                self.failIncomingJob(batchID: batchID, reason: reason)
            }
        }
    }

    /// 发起多文件/目录发送（targetPeerID 为 nil 时默认发送到当前主连接或任意拉取端）
    public func enqueueSend(
        urls: [URL],
        purpose: TransferPurpose,
        targetPeerID: String? = nil,
        cleanupDirectory: URL? = nil,
        batchID: String = UUID().uuidString
    ) throws -> TransferProgressRecord {
        let localURLs = urls.filter { $0.isFileURL }
        guard !localURLs.isEmpty else {
            if let cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
            throw FileTransferError.emptySelection
        }

        let scan: (manifest: TransferManifest, sourceFiles: [Int: URL])
        do {
            scan = try Self.buildManifest(batchID: batchID, purpose: purpose, urls: localURLs)
        } catch {
            if let cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanupDirectory)
            }
            throw error
        }
        let initialRecord = TransferProgressRecord(
            id: batchID,
            direction: .sending,
            purpose: purpose,
            title: Self.formatTitle(scan.manifest.topLevelNames),
            totalBytes: scan.manifest.totalBytes,
            completedBytes: 0,
            status: .inProgress,
            savedURLs: localURLs
        )

        queue.async {
            let job = OutgoingJob(
                targetPeerID: targetPeerID,
                manifest: scan.manifest,
                sourceFiles: scan.sourceFiles,
                cleanupDirectory: cleanupDirectory
            )
            let hasOtherForSameTarget = self.outgoingQueue.contains { $0.targetPeerID == targetPeerID }
            self.outgoingQueue.append(job)
            self.onProgressUpdate?(initialRecord)

            if !hasOtherForSameTarget {
                self.transport?.notifyBulkChunkReady(forPeer: targetPeerID)
            }
        }
        return initialRecord
    }

    /// 处理远端传来的传输相关控制/数据帧（可指定来源 peerID 与按设备名分类的子文件夹名）
    public func handleIncomingMessage(_ message: WireMessage, senderPeerID: String? = nil, senderSubfolder: String? = nil) {
        queue.async {
            switch message {
            case .transferManifest(let manifest):
                self.handleIncomingManifest(manifest, senderPeerID: senderPeerID, senderSubfolder: senderSubfolder)
            case .transferChunk(let batchID, let itemIndex, let offset, let data):
                self.handleIncomingChunk(batchID: batchID, itemIndex: itemIndex, offset: offset, data: data)
            case .transferItemFinish(let batchID, let itemIndex, let sha256Hex):
                self.handleIncomingItemFinish(batchID: batchID, itemIndex: itemIndex, sha256Hex: sha256Hex)
            case .transferBatchComplete(let batchID):
                self.handleIncomingBatchComplete(batchID: batchID)
            case .transferError(let batchID, let msg):
                self.failIncomingJob(batchID: batchID, reason: msg)
            default:
                break
            }
        }
    }

    // MARK: - 发送逻辑（在内部串行队列与 PeerConnection 拉取线程之间以 queue.sync 安全协调）

    private func nextOutgoingChunkSync() -> WireMessage? {
        queue.sync {
            produceNextOutgoingChunkLocked(forPeer: nil)
        }
    }

    public func nextOutgoingChunk(forPeer peerID: String) -> WireMessage? {
        queue.sync {
            produceNextOutgoingChunkLocked(forPeer: peerID)
        }
    }

    private func startNextOutgoingBatchLocked() {
        guard let first = outgoingQueue.first else { return }
        transport?.notifyBulkChunkReady(forPeer: first.targetPeerID)
    }

    private func produceNextOutgoingChunkLocked(forPeer peerID: String?) -> WireMessage? {
        while let jobIndex = outgoingQueue.firstIndex(where: { job in
            guard let peerID else { return true }
            return job.targetPeerID == nil || job.targetPeerID == peerID
        }) {
            var job = outgoingQueue[jobIndex]

            if !job.hasSentManifest {
                job.hasSentManifest = true
                outgoingQueue[jobIndex] = job
                return .transferManifest(job.manifest)
            }

            // 跳过目录条目
            while job.currentItemIndex < job.manifest.items.count,
                  job.manifest.items[job.currentItemIndex].isDirectory {
                job.currentItemIndex += 1
            }

            if job.currentItemIndex >= job.manifest.items.count {
                // 本批次所有文件全部发完：先有序发出 transferBatchComplete，再移出队列
                if !job.hasCompletedBatch {
                    job.hasCompletedBatch = true
                    outgoingQueue[jobIndex] = job
                    emitProgress(
                        id: job.manifest.batchID,
                        direction: .sending,
                        purpose: job.manifest.purpose,
                        title: Self.formatTitle(job.manifest.topLevelNames),
                        totalBytes: job.manifest.totalBytes,
                        completedBytes: job.sentBytes,
                        status: .completed,
                        savedURLs: []
                    )
                    return .transferBatchComplete(batchID: job.manifest.batchID)
                }
                let done = outgoingQueue.remove(at: jobIndex)
                cleanupOutgoingJobLocked(done)
                continue
            }

            let idx = job.currentItemIndex
            guard let fileURL = job.sourceFiles[idx] else {
                return failOutgoingJobLocked(at: jobIndex, reason: "找不到源文件索引 \(idx)")
            }

            do {
                if job.currentHandle == nil {
                    let accessed = fileURL.startAccessingSecurityScopedResource()
                    if accessed {
                        job.currentSecurityScopedURL = fileURL
                        outgoingQueue[jobIndex] = job
                    }
                    job.currentHandle = try FileHandle(forReadingFrom: fileURL)
                    job.currentHasher = SHA256()
                    job.currentOffset = 0
                }

                let data = try job.currentHandle?.read(upToCount: Self.chunkSize) ?? Data()
                if !data.isEmpty {
                    let offset = job.currentOffset
                    job.currentHasher?.update(data: data)
                    job.currentOffset += UInt64(data.count)
                    job.sentBytes += UInt64(data.count)
                    outgoingQueue[jobIndex] = job

                    emitProgress(
                        id: job.manifest.batchID,
                        direction: .sending,
                        purpose: job.manifest.purpose,
                        title: Self.formatTitle(job.manifest.topLevelNames),
                        totalBytes: job.manifest.totalBytes,
                        completedBytes: job.sentBytes,
                        status: .inProgress,
                        savedURLs: []
                    )

                    return .transferChunk(
                        batchID: job.manifest.batchID,
                        itemIndex: idx,
                        offset: offset,
                        data: data
                    )
                } else {
                    // 当前文件 EOF（包含 0 字节空文件场景）：直接有序返回 transferItemFinish
                    try job.currentHandle?.close()
                    job.currentSecurityScopedURL?.stopAccessingSecurityScopedResource()
                    let digest = job.currentHasher?.finalize() ?? SHA256.hash(data: Data())
                    let shaHex = digest.map { String(format: "%02x", $0) }.joined()

                    job.currentHandle = nil
                    job.currentSecurityScopedURL = nil
                    job.currentHasher = nil
                    job.currentOffset = 0
                    job.currentItemIndex += 1
                    outgoingQueue[jobIndex] = job

                    return .transferItemFinish(
                        batchID: job.manifest.batchID,
                        itemIndex: idx,
                        sha256Hex: shaHex
                    )
                }
            } catch {
                return failOutgoingJobLocked(at: jobIndex, reason: Self.describeReadError(error, fileURL: fileURL))
            }
        }
        return nil
    }

    private func cleanupOutgoingJobLocked(_ job: OutgoingJob) {
        job.currentSecurityScopedURL?.stopAccessingSecurityScopedResource()
        if let dir = job.cleanupDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func failOutgoingJobLocked(at index: Int, reason: String) -> WireMessage? {
        guard index >= 0, index < outgoingQueue.count else { return nil }
        let job = outgoingQueue.remove(at: index)
        try? job.currentHandle?.close()
        cleanupOutgoingJobLocked(job)
        emitProgress(
            id: job.manifest.batchID,
            direction: .sending,
            purpose: job.manifest.purpose,
            title: Self.formatTitle(job.manifest.topLevelNames),
            totalBytes: job.manifest.totalBytes,
            completedBytes: job.sentBytes,
            status: .failed(reason),
            savedURLs: []
        )
        return .transferError(batchID: job.manifest.batchID, message: reason)
    }

    // MARK: - 接收逻辑

    private func handleIncomingManifest(_ manifest: TransferManifest, senderPeerID: String?, senderSubfolder: String?) {
        do {
            let rootDir: URL
            switch manifest.purpose {
            case .dropZone, .dragRelay:
                if let sub = senderSubfolder?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !sub.isEmpty {
                    let safe = sub
                        .replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: "\\", with: "_")
                        .replacingOccurrences(of: "..", with: "_")
                    rootDir = Self.isSafeSingleComponent(safe)
                        ? dropDirectoryURL.appendingPathComponent(safe, isDirectory: true)
                        : dropDirectoryURL
                } else {
                    rootDir = dropDirectoryURL
                }
            case .clipboardSync:
                rootDir = clipboardCacheRootURL.appendingPathComponent(manifest.batchID, isDirectory: true)
            }
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

            // 验证所有相对路径无穿越风险，并为顶层目录/文件分配不冲突的目标名称
            var mappedNames: [String: String] = [:]
            var finalURLs: [URL] = []
            for name in manifest.topLevelNames {
                guard Self.isSafeSingleComponent(name) else {
                    throw FileTransferError.unsafeRelativePath(name)
                }
                let uniqueURL: URL
                if manifest.purpose == .dropZone || manifest.purpose == .dragRelay {
                    uniqueURL = Self.uniqueDestinationURL(in: rootDir, preferredName: name)
                } else {
                    uniqueURL = rootDir.appendingPathComponent(name)
                }
                mappedNames[name] = uniqueURL.lastPathComponent
                finalURLs.append(uniqueURL)
            }

            // 预先创建所有目录条目
            for item in manifest.items {
                let targetURL = try resolveTargetURL(
                    relativePath: item.relativePath,
                    rootDir: rootDir,
                    mappedTopLevelNames: mappedNames
                )
                if item.isDirectory {
                    try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
                    if item.posixPermissions != 0 {
                        try? FileManager.default.setAttributes(
                            [.posixPermissions: NSNumber(value: item.posixPermissions)],
                            ofItemAtPath: targetURL.path
                        )
                    }
                } else {
                    try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                }
            }

            let job = IncomingJob(
                senderPeerID: senderPeerID,
                manifest: manifest,
                rootDestinationDir: rootDir,
                topLevelMappedNames: mappedNames,
                topLevelFinalURLs: finalURLs
            )
            incomingJobs[manifest.batchID] = job

            emitProgress(
                id: manifest.batchID,
                direction: .receiving,
                purpose: manifest.purpose,
                title: Self.formatTitle(manifest.topLevelNames),
                totalBytes: manifest.totalBytes,
                completedBytes: 0,
                status: .inProgress,
                savedURLs: finalURLs
            )
        } catch {
            emitProgress(
                id: manifest.batchID,
                direction: .receiving,
                purpose: manifest.purpose,
                title: Self.formatTitle(manifest.topLevelNames),
                totalBytes: manifest.totalBytes,
                completedBytes: 0,
                status: .failed(error.localizedDescription),
                savedURLs: []
            )
        }
    }

    private func handleIncomingChunk(batchID: String, itemIndex: Int, offset: UInt64, data: Data) {
        guard var job = incomingJobs[batchID] else { return }
        guard itemIndex >= 0, itemIndex < job.manifest.items.count else {
            failIncomingJob(batchID: batchID, reason: FileTransferError.itemIndexOutOfRange(itemIndex).localizedDescription)
            return
        }

        do {
            if job.currentItemIndex != itemIndex {
                // 打开新文件的 .part 临时文件
                let item = job.manifest.items[itemIndex]
                let finalURL = try resolveTargetURL(
                    relativePath: item.relativePath,
                    rootDir: job.rootDestinationDir,
                    mappedTopLevelNames: job.topLevelMappedNames
                )
                let parentDir = finalURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

                let tempURL = parentDir.appendingPathComponent(".\(finalURL.lastPathComponent).\(batchID).part")
                if FileManager.default.fileExists(atPath: tempURL.path) {
                    try FileManager.default.removeItem(at: tempURL)
                }
                FileManager.default.createFile(atPath: tempURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: tempURL)

                job.currentItemIndex = itemIndex
                job.currentTempURL = tempURL
                job.currentFinalURL = finalURL
                job.currentHandle = handle
                job.currentHasher = SHA256()
                job.currentOffset = 0
            }

            guard offset == job.currentOffset else {
                throw FileTransferError.offsetMismatch(expected: job.currentOffset, actual: offset)
            }

            try job.currentHandle?.write(contentsOf: data)
            job.currentHasher?.update(data: data)
            job.currentOffset += UInt64(data.count)
            job.receivedBytes += UInt64(data.count)
            incomingJobs[batchID] = job

            emitProgress(
                id: batchID,
                direction: .receiving,
                purpose: job.manifest.purpose,
                title: Self.formatTitle(job.manifest.topLevelNames),
                totalBytes: job.manifest.totalBytes,
                completedBytes: job.receivedBytes,
                status: .inProgress,
                savedURLs: job.topLevelFinalURLs
            )
        } catch {
            failIncomingJob(batchID: batchID, reason: error.localizedDescription)
        }
    }

    private func handleIncomingItemFinish(batchID: String, itemIndex: Int, sha256Hex: String) {
        guard var job = incomingJobs[batchID] else { return }
        guard itemIndex >= 0, itemIndex < job.manifest.items.count else {
            failIncomingJob(batchID: batchID, reason: FileTransferError.itemIndexOutOfRange(itemIndex).localizedDescription)
            return
        }
        let item = job.manifest.items[itemIndex]

        do {
            if job.currentItemIndex == nil && item.byteSize == 0 {
                // 0 字节空文件没有发出过 chunk，直接创建空文件并比对空数据 SHA256
                let emptyHash = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
                guard emptyHash == sha256Hex else {
                    throw FileTransferError.sha256Mismatch(path: item.relativePath)
                }
                let finalURL = try resolveTargetURL(
                    relativePath: item.relativePath,
                    rootDir: job.rootDestinationDir,
                    mappedTopLevelNames: job.topLevelMappedNames
                )
                try FileManager.default.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: finalURL.path, contents: nil)
                if item.posixPermissions != 0 {
                    try? FileManager.default.setAttributes(
                        [.posixPermissions: NSNumber(value: item.posixPermissions)],
                        ofItemAtPath: finalURL.path
                    )
                }
                return
            }

            guard job.currentItemIndex == itemIndex,
                  let handle = job.currentHandle,
                  let tempURL = job.currentTempURL,
                  let finalURL = job.currentFinalURL,
                  let hasher = job.currentHasher
            else {
                throw FileTransferError.itemIndexOutOfRange(itemIndex)
            }

            try handle.synchronize()
            try handle.close()

            let actualHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard actualHex == sha256Hex else {
                try? FileManager.default.removeItem(at: tempURL)
                throw FileTransferError.sha256Mismatch(path: item.relativePath)
            }

            if FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: finalURL)
            if item.posixPermissions != 0 {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: item.posixPermissions)],
                    ofItemAtPath: finalURL.path
                )
            }

            job.currentItemIndex = nil
            job.currentHandle = nil
            job.currentTempURL = nil
            job.currentFinalURL = nil
            job.currentHasher = nil
            job.currentOffset = 0
            incomingJobs[batchID] = job
        } catch {
            failIncomingJob(batchID: batchID, reason: error.localizedDescription)
        }
    }

    private func handleIncomingBatchComplete(batchID: String) {
        guard let job = incomingJobs.removeValue(forKey: batchID) else { return }
        emitProgress(
            id: batchID,
            direction: .receiving,
            purpose: job.manifest.purpose,
            title: Self.formatTitle(job.manifest.topLevelNames),
            totalBytes: job.manifest.totalBytes,
            completedBytes: job.receivedBytes,
            status: .completed,
            savedURLs: job.topLevelFinalURLs
        )
        onReceiveCompleted?(job.manifest.purpose, job.topLevelFinalURLs)
    }

    private func failIncomingJob(batchID: String, reason: String) {
        guard let job = incomingJobs.removeValue(forKey: batchID) else { return }
        try? job.currentHandle?.close()
        if let tempURL = job.currentTempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        emitProgress(
            id: batchID,
            direction: .receiving,
            purpose: job.manifest.purpose,
            title: Self.formatTitle(job.manifest.topLevelNames),
            totalBytes: job.manifest.totalBytes,
            completedBytes: job.receivedBytes,
            status: .failed(reason),
            savedURLs: []
        )
    }

    // MARK: - 跨应用临时拖拽文件暂存与权限错误诊断

    public static func needsImmediateStaging(url: URL) -> Bool {
        let std = url.standardizedFileURL
        let path = std.path
        if path.contains("/Library/Containers/")
            || path.contains("/Library/Group Containers/")
            || path.hasPrefix("/var/folders/")
            || path.hasPrefix("/private/var/folders/")
            || path.hasPrefix("/tmp/")
            || path.hasPrefix("/private/tmp/")
        {
            return true
        }
        let parentComponents = std.deletingLastPathComponent().pathComponents
        return parentComponents.contains { $0.caseInsensitiveCompare("drag") == .orderedSame }
    }

    public static func stageTransientURLIfNeeded(_ url: URL, into stagingDirectory: URL) -> URL {
        guard url.isFileURL, needsImmediateStaging(url: url) else {
            return url
        }
        let fm = FileManager.default
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            let rawName = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
            let target = uniqueDestinationURL(in: stagingDirectory, preferredName: rawName)
            try fm.copyItem(at: url, to: target)
            return target
        } catch {
            return url
        }
    }

    public static func describeReadError(_ error: Error, fileURL: URL) -> String {
        let nsErr = error as NSError
        let isPerm = (nsErr.domain == NSCocoaErrorDomain && (nsErr.code == NSFileWriteNoPermissionError || nsErr.code == NSFileReadNoPermissionError))
            || (nsErr.domain == NSPOSIXErrorDomain && (nsErr.code == Int(EPERM) || nsErr.code == Int(EACCES)))
            || ((nsErr.userInfo[NSUnderlyingErrorKey] as? NSError).map {
                $0.domain == NSPOSIXErrorDomain && ($0.code == Int(EPERM) || $0.code == Int(EACCES))
            } ?? false)
        if isPerm {
            let parentName = fileURL.deletingLastPathComponent().lastPathComponent
            let dirHint = parentName.isEmpty ? "源目录" : "文件夹“\(parentName)”"
            return "macOS 拦截了对\(dirHint)中“\(fileURL.lastPathComponent)”的读取权限（请在「系统设置 → 隐私与安全性」授予对应 App 数据/完全磁盘访问权限，或先保存至桌面/下载后再拖放）"
        }
        return "读取文件 \(fileURL.lastPathComponent) 失败: \(error.localizedDescription)"
    }

    // MARK: - 扫描、防重名与路径安全校验

    private static func buildManifest(
        batchID: String,
        purpose: TransferPurpose,
        urls: [URL]
    ) throws -> (manifest: TransferManifest, sourceFiles: [Int: URL]) {
        let fm = FileManager.default
        var items: [TransferItemDescriptor] = []
        var sourceFiles: [Int: URL] = [:]
        var topLevelNames: [String] = []
        var totalBytes: UInt64 = 0
        var usedTopNames = Set<String>()

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                continue
            }

            // 同一批次内避免不同目录的同名文件碰撞
            var topName = url.lastPathComponent
            if usedTopNames.contains(topName) {
                var counter = 2
                let ext = url.pathExtension
                let stem = ext.isEmpty ? topName : url.deletingPathExtension().lastPathComponent
                while usedTopNames.contains(topName) {
                    topName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
                    counter += 1
                }
            }
            usedTopNames.insert(topName)
            topLevelNames.append(topName)

            let perms = (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644

            if !isDir.boolValue {
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
                let idx = items.count
                items.append(TransferItemDescriptor(
                    relativePath: topName,
                    isDirectory: false,
                    byteSize: size,
                    posixPermissions: perms
                ))
                // 保留 rawURL 以维持沙盒/拖拽安全作用域访问令牌
                sourceFiles[idx] = rawURL
                totalBytes += size
            } else {
                items.append(TransferItemDescriptor(
                    relativePath: topName,
                    isDirectory: true,
                    byteSize: 0,
                    posixPermissions: perms
                ))
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey],
                    options: []
                ) {
                    let basePath = url.path
                    while let childURL = enumerator.nextObject() as? URL {
                        let resourceValues = try? childURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey])
                        // 跳过符号链接，防止目录逃逸或循环链接
                        if resourceValues?.isSymbolicLink == true {
                            continue
                        }
                        let childPath = childURL.standardizedFileURL.path
                        guard childPath.hasPrefix(basePath + "/") else { continue }
                        let subRel = String(childPath.dropFirst(basePath.count + 1))
                        let relPath = "\(topName)/\(subRel)"
                        let childPerms = (try? fm.attributesOfItem(atPath: childPath)[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644

                        if resourceValues?.isDirectory == true {
                            items.append(TransferItemDescriptor(
                                relativePath: relPath,
                                isDirectory: true,
                                byteSize: 0,
                                posixPermissions: childPerms
                            ))
                        } else {
                            let size = UInt64(resourceValues?.fileSize ?? 0)
                            let idx = items.count
                            items.append(TransferItemDescriptor(
                                relativePath: relPath,
                                isDirectory: false,
                                byteSize: size,
                                posixPermissions: childPerms
                            ))
                            sourceFiles[idx] = childURL
                            totalBytes += size
                        }
                    }
                }
            }
        }

        guard !items.isEmpty else {
            throw FileTransferError.emptySelection
        }

        let manifest = TransferManifest(
            batchID: batchID,
            purpose: purpose,
            topLevelNames: topLevelNames,
            items: items,
            totalBytes: totalBytes
        )
        return (manifest, sourceFiles)
    }

    private func resolveTargetURL(
        relativePath: String,
        rootDir: URL,
        mappedTopLevelNames: [String: String]
    ) throws -> URL {
        guard !relativePath.hasPrefix("/") else {
            throw FileTransferError.unsafeRelativePath(relativePath)
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw FileTransferError.unsafeRelativePath(relativePath)
        }
        for comp in components {
            guard Self.isSafeSingleComponent(comp) else {
                throw FileTransferError.unsafeRelativePath(relativePath)
            }
        }
        var mappedComponents = components
        if let mappedTop = mappedTopLevelNames[components[0]] {
            mappedComponents[0] = mappedTop
        }
        var target = rootDir
        for comp in mappedComponents {
            target.appendPathComponent(comp)
        }
        let standardizedRoot = rootDir.standardizedFileURL.path
        let standardizedTarget = target.standardizedFileURL.path
        guard standardizedTarget.hasPrefix(standardizedRoot + "/") else {
            throw FileTransferError.unsafeRelativePath(relativePath)
        }
        return target
    }

    private static func isSafeSingleComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && !component.contains("/") && !component.contains("\\")
    }

    public static func uniqueDestinationURL(in directory: URL, preferredName: String) -> URL {
        let fm = FileManager.default
        let initial = directory.appendingPathComponent(preferredName)
        if !fm.fileExists(atPath: initial.path) {
            return initial
        }
        let ext = initial.pathExtension
        let stem = ext.isEmpty ? preferredName : initial.deletingPathExtension().lastPathComponent
        var counter = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
    }

    private static func formatTitle(_ names: [String]) -> String {
        if names.count == 1 {
            return names[0]
        }
        if let first = names.first {
            return "\(first) 等 \(names.count) 项"
        }
        return "文件传输"
    }

    private func emitProgress(
        id: String,
        direction: TransferDirection,
        purpose: TransferPurpose,
        title: String,
        totalBytes: UInt64,
        completedBytes: UInt64,
        status: TransferStatus,
        savedURLs: [URL]
    ) {
        let record = TransferProgressRecord(
            id: id,
            direction: direction,
            purpose: purpose,
            title: title,
            totalBytes: totalBytes,
            completedBytes: completedBytes,
            status: status,
            savedURLs: savedURLs
        )
        onProgressUpdate?(record)
    }
}
