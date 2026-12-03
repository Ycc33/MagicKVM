import Darwin
import Foundation

public enum DiagnosticLogLevel: String, Sendable {
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"
    case perf = "PERF"
}

public struct HIDPerfSnapshot: Sendable, Equatable {
    public var mouseMoveSent: UInt64 = 0
    public var mouseMoveCoalescedSent: UInt64 = 0
    public var mouseMoveRecv: UInt64 = 0
    public var mouseMoveInjected: UInt64 = 0
    public var mouseMoveCoalescedRecv: UInt64 = 0
    public var mouseButtonRecv: UInt64 = 0
    public var keyRecv: UInt64 = 0
    public var scrollRecv: UInt64 = 0
    public var injectCount: UInt64 = 0
    public var maxInjectDurationUs: UInt64 = 0
    public var sumInjectDurationUs: UInt64 = 0
    public var slowInjectCount: UInt64 = 0
    public var tapDisabledByTimeoutCount: UInt64 = 0
    public var tapDisabledByUserInputCount: UInt64 = 0
    public var maxSendQueueDepth: UInt64 = 0
    public var maxFrameBatchCount: UInt64 = 0
    public var clipboardSyncCount: UInt64 = 0
    public var clipboardMaxBytes: UInt64 = 0
    public var droppedLines: UInt64 = 0

    public var avgInjectDurationUs: UInt64 {
        injectCount > 0 ? (sumInjectDurationUs / injectCount) : 0
    }

    public func formattedSummary() -> String {
        "txMove=\(mouseMoveSent)(coal=\(mouseMoveCoalescedSent)) rxMove=\(mouseMoveRecv)(coal=\(mouseMoveCoalescedRecv),inj=\(mouseMoveInjected)) " +
        "btn=\(mouseButtonRecv) key=\(keyRecv) scr=\(scrollRecv) " +
        "injUs(avg=\(avgInjectDurationUs),max=\(maxInjectDurationUs),slow>20ms=\(slowInjectCount)) " +
        "tapDis(timeout=\(tapDisabledByTimeoutCount),user=\(tapDisabledByUserInputCount)) " +
        "maxQ=\(maxSendQueueDepth) maxBatch=\(maxFrameBatchCount) " +
        "clip=\(clipboardSyncCount)(maxB=\(clipboardMaxBytes)) dropLog=\(droppedLines)"
    }
}

public struct ProcessResourceSnapshot: Sendable {
    public let rssMB: Double
    public let threadCount: Int
    public let uptimeSeconds: Int

    public static func capture(startTime: Date) -> ProcessResourceSnapshot {
        var rssBytes: UInt64 = 0
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            rssBytes = UInt64(info.resident_size)
        }

        var threadsCount = 0
        var threadList: thread_act_array_t?
        var rawThreadCount: mach_msg_type_number_t = 0
        if task_threads(mach_task_self_, &threadList, &rawThreadCount) == KERN_SUCCESS,
           let list = threadList {
            threadsCount = Int(rawThreadCount)
            vm_deallocate(
                mach_task_self_,
                vm_address_t(bitPattern: list),
                vm_size_t(Int(rawThreadCount) * MemoryLayout<thread_act_t>.stride)
            )
        }

        let rssMB = Double(rssBytes) / (1024.0 * 1024.0)
        let uptime = max(0, Int(Date().timeIntervalSince(startTime)))
        return ProcessResourceSnapshot(rssMB: rssMB, threadCount: threadsCount, uptimeSeconds: uptime)
    }
}

private struct QueuedLogEntry {
    let timestamp: Date
    let level: DiagnosticLogLevel
    let category: String
    let message: String
}

/// 线程安全、无阻塞异步诊断日志器：
/// - 独立 `.utility` 串行写盘队列，带 2048 条有界缓冲，永不阻塞 HID/网络/UI 热路径
/// - 按本地自然日文件命名（`magickvm-YYYY-MM-DD.log`），单文件 5MB 自动轮转，每日自动清理 24 小时前历史日志
/// - 内置 HID 原子级聚合指标与 60s 低频性能/资源采样器，支持一键导出 `.zip` 诊断包
public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared = DiagnosticLogger()

    public static let defaultMaxFileBytes: UInt64 = 5 * 1024 * 1024
    public static let defaultMaxSegmentsPerDay: Int = 3
    public static let defaultRetentionSeconds: TimeInterval = 24 * 3600
    private static let maxPendingQueueDepth = 2048
    private static let slowInjectThresholdUs: UInt64 = 20_000

    public let logDirectoryURL: URL

    private let maxFileBytes: UInt64
    private let maxSegmentsPerDay: Int
    private let retentionSeconds: TimeInterval
    private let startTime = Date()

    private let enabledLock = NSLock()
    private var _isEnabled: Bool

    private let writeQueue = DispatchQueue(label: "com.magickvm.diagnostic.logger", qos: .utility)
    private let bufferLock = NSLock()
    private var pendingEntries: [QueuedLogEntry] = []
    private var flushScheduled = false

    private let metricsLock = NSLock()
    private var metrics = HIDPerfSnapshot()
    private var lastSlowInjectWarnNs: UInt64 = 0
    private var lastTapDisableWarnNs: UInt64 = 0

    // 仅在 writeQueue 访问
    private var currentDateString: String = ""
    private var samplerTimer: DispatchSourceTimer?
    private var samplerContextProvider: (@Sendable () -> String)?

    public var isEnabled: Bool {
        enabledLock.withLock { _isEnabled }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static let zipNameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    public convenience init() {
        let fm = FileManager.default
        let libraryURL = fm.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        let dir = libraryURL
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("MagicKVM", isDirectory: true)
        self.init(
            logDirectory: dir,
            maxFileBytes: Self.defaultMaxFileBytes,
            maxSegmentsPerDay: Self.defaultMaxSegmentsPerDay,
            retentionSeconds: Self.defaultRetentionSeconds,
            initiallyEnabled: false
        )
    }

    public init(
        logDirectory: URL,
        maxFileBytes: UInt64 = defaultMaxFileBytes,
        maxSegmentsPerDay: Int = defaultMaxSegmentsPerDay,
        retentionSeconds: TimeInterval = defaultRetentionSeconds,
        initiallyEnabled: Bool = false
    ) {
        self._isEnabled = initiallyEnabled
        self.logDirectoryURL = logDirectory
        self.maxFileBytes = max(1024, maxFileBytes)
        self.maxSegmentsPerDay = max(1, maxSegmentsPerDay)
        self.retentionSeconds = max(1, retentionSeconds)
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        writeQueue.async { [self] in
            let now = Date()
            self.currentDateString = Self.dayFormatter.string(from: now)
            self.cleanupExpiredLogsLocked(now: now)
        }
    }

    // MARK: - 开关控制（关闭状态下零写盘、零采样定时器）

    public func setEnabled(
        _ enabled: Bool,
        samplerIntervalSeconds: TimeInterval = 60,
        samplerContextProvider: (@Sendable () -> String)? = nil,
        onStateNote: String? = nil
    ) {
        let wasEnabled = enabledLock.withLock { () -> Bool in
            let prev = _isEnabled
            if enabled {
                _isEnabled = true
            }
            return prev
        }

        if enabled {
            if !wasEnabled {
                _ = snapshotMetrics(reset: true)
                metricsLock.withLock {
                    lastSlowInjectWarnNs = 0
                    lastTapDisableWarnNs = 0
                }
            }
            let now = Date()
            writeQueue.async { [self] in
                self.cleanupExpiredLogsLocked(now: now)
                if let ctx = samplerContextProvider {
                    self.samplerContextProvider = ctx
                }
                if !wasEnabled || samplerContextProvider != nil {
                    let note = onStateNote ?? "诊断日志已开启"
                    self.appendDirectLineLocked(date: now, level: .info, category: "diag", message: note)
                }
                let effectiveCtx = samplerContextProvider ?? self.samplerContextProvider
                if let ctx = effectiveCtx {
                    self.startSamplerTimerOnQueueLocked(intervalSeconds: samplerIntervalSeconds, contextProvider: ctx)
                }
            }
        } else {
            if wasEnabled {
                let now = Date()
                let note = onStateNote ?? "诊断日志已关闭"
                writeQueue.sync {
                    self.samplerTimer?.cancel()
                    self.samplerTimer = nil
                    self.samplerContextProvider = nil
                    self.drainPendingLocked()
                    self.appendDirectLineLocked(date: now, level: .info, category: "diag", message: note)
                }
            } else {
                writeQueue.async { [self] in
                    self.samplerTimer?.cancel()
                    self.samplerTimer = nil
                    self.samplerContextProvider = nil
                }
            }
            enabledLock.withLock {
                _isEnabled = false
            }
            bufferLock.withLock {
                pendingEntries.removeAll(keepingCapacity: false)
                flushScheduled = false
            }
        }
    }

    // MARK: - 写入接口（无阻塞）

    public func log(_ level: DiagnosticLogLevel, category: String, _ message: String) {
        guard isEnabled else { return }
        let entry = QueuedLogEntry(
            timestamp: Date(),
            level: level,
            category: category,
            message: message
        )
        let shouldSchedule = bufferLock.withLock { () -> Bool in
            if pendingEntries.count >= Self.maxPendingQueueDepth {
                if let dropIdx = pendingEntries.firstIndex(where: { $0.level != .error }) {
                    pendingEntries.remove(at: dropIdx)
                } else {
                    pendingEntries.removeFirst()
                }
                metricsLock.withLock {
                    metrics.droppedLines &+= 1
                }
            }
            pendingEntries.append(entry)
            if flushScheduled {
                return false
            }
            flushScheduled = true
            return true
        }
        if shouldSchedule {
            writeQueue.async { [self] in
                self.drainPendingLocked()
            }
        }
    }

    public func info(_ category: String, _ message: String) {
        log(.info, category: category, message)
    }

    public func warn(_ category: String, _ message: String) {
        log(.warn, category: category, message)
    }

    public func error(_ category: String, _ message: String) {
        log(.error, category: category, message)
    }

    public func perf(_ category: String, _ message: String) {
        log(.perf, category: category, message)
    }

    public func flushSync() {
        writeQueue.sync {
            self.drainPendingLocked()
        }
    }

    // MARK: - 热路径无阻塞原子指标

    public func recordMouseMoveSent() {
        guard isEnabled else { return }
        metricsLock.withLock {
            metrics.mouseMoveSent &+= 1
        }
    }

    public func recordMouseMoveCoalescedSent() {
        guard isEnabled else { return }
        metricsLock.withLock {
            metrics.mouseMoveCoalescedSent &+= 1
        }
    }

    public func recordMouseMoveRecv() {
        guard isEnabled else { return }
        metricsLock.withLock {
            metrics.mouseMoveRecv &+= 1
        }
    }

    public func recordMouseMoveCoalescedRecv() {
        guard isEnabled else { return }
        metricsLock.withLock {
            metrics.mouseMoveCoalescedRecv &+= 1
        }
    }

    public func recordMouseButtonRecv() {
        guard isEnabled else { return }
        metricsLock.withLock {
            metrics.mouseButtonRecv &+= 1
        }
    }

    public func recordKeyRecv() {
        guard isEnabled else { return }
        metricsLock.withLock {
            metrics.keyRecv &+= 1
        }
    }

    public func recordScrollRecv() {
        guard isEnabled else { return }
        metricsLock.withLock {
            metrics.scrollRecv &+= 1
        }
    }

    public func recordSendQueueDepth(_ depth: Int) {
        guard isEnabled, depth > 0 else { return }
        let d = UInt64(depth)
        metricsLock.withLock {
            if d > metrics.maxSendQueueDepth {
                metrics.maxSendQueueDepth = d
            }
        }
    }

    public func recordFrameBatchCount(_ count: Int) {
        guard isEnabled, count > 0 else { return }
        let c = UInt64(count)
        metricsLock.withLock {
            if c > metrics.maxFrameBatchCount {
                metrics.maxFrameBatchCount = c
            }
        }
    }

    public func recordClipboardSync(bytes: Int) {
        guard isEnabled else { return }
        let b = UInt64(max(0, bytes))
        metricsLock.withLock {
            metrics.clipboardSyncCount &+= 1
            if b > metrics.clipboardMaxBytes {
                metrics.clipboardMaxBytes = b
            }
        }
    }

    public func recordHIDInject(durationUs: UInt64) {
        guard isEnabled else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let shouldWarnSlow = metricsLock.withLock { () -> Bool in
            metrics.mouseMoveInjected &+= 1
            metrics.injectCount &+= 1
            metrics.sumInjectDurationUs &+= durationUs
            if durationUs > metrics.maxInjectDurationUs {
                metrics.maxInjectDurationUs = durationUs
            }
            if durationUs > Self.slowInjectThresholdUs {
                metrics.slowInjectCount &+= 1
                if nowNs &- lastSlowInjectWarnNs >= 10_000_000_000 {
                    lastSlowInjectWarnNs = nowNs
                    return true
                }
            }
            return false
        }
        if shouldWarnSlow {
            warn("hid.inject", "从机鼠标注入单帧耗时过长: \(durationUs)us (>20ms)")
        }
    }

    public func recordTapDisabled(byTimeout: Bool) {
        guard isEnabled else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let shouldWarn = metricsLock.withLock { () -> Bool in
            if byTimeout {
                metrics.tapDisabledByTimeoutCount &+= 1
            } else {
                metrics.tapDisabledByUserInputCount &+= 1
            }
            if nowNs &- lastTapDisableWarnNs >= 5_000_000_000 {
                lastTapDisableWarnNs = nowNs
                return true
            }
            return false
        }
        if shouldWarn {
            warn(
                "hid.tap",
                "CGEventTap 被系统禁用并自动重启用: reason=\(byTimeout ? "timeout" : "userInput")"
            )
        }
    }

    public func snapshotMetrics(reset: Bool = false) -> HIDPerfSnapshot {
        metricsLock.withLock {
            let snap = metrics
            if reset {
                metrics = HIDPerfSnapshot()
            }
            return snap
        }
    }

    // MARK: - 60 秒低频性能采样器

    public func startPeriodicSampler(
        intervalSeconds: TimeInterval = 60,
        contextProvider: @escaping @Sendable () -> String
    ) {
        guard isEnabled else { return }
        writeQueue.async { [self] in
            self.samplerContextProvider = contextProvider
            self.startSamplerTimerOnQueueLocked(intervalSeconds: intervalSeconds, contextProvider: contextProvider)
        }
    }

    private func startSamplerTimerOnQueueLocked(
        intervalSeconds: TimeInterval,
        contextProvider: @escaping @Sendable () -> String
    ) {
        let interval = max(1, intervalSeconds)
        samplerTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: writeQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, self.isEnabled else { return }
            let now = Date()
            self.cleanupExpiredLogsLocked(now: now)
            let res = ProcessResourceSnapshot.capture(startTime: self.startTime)
            let hid = self.snapshotMetrics(reset: true)
            let ctx = contextProvider()
            let line = String(
                format: "rss=%.1fMB threads=%d uptime=%ds %@ | %@",
                res.rssMB,
                res.threadCount,
                res.uptimeSeconds,
                ctx,
                hid.formattedSummary()
            )
            self.appendDirectLineLocked(date: now, level: .perf, category: "sampler", message: line)
        }
        samplerTimer = timer
        timer.resume()
    }

    public func stopPeriodicSampler() {
        writeQueue.sync {
            self.samplerTimer?.cancel()
            self.samplerTimer = nil
            self.samplerContextProvider = nil
            self.drainPendingLocked()
        }
    }

    // MARK: - 一键导出 .zip 诊断包

    public func exportDiagnosticArchive(
        to destinationZipURL: URL? = nil,
        runtimeSummary: String
    ) throws -> URL {
        flushSync()
        let now = Date()
        writeQueue.sync {
            self.cleanupExpiredLogsLocked(now: now)
        }

        let fm = FileManager.default
        let targetZip: URL
        if let destinationZipURL {
            targetZip = destinationZipURL
        } else {
            let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
            try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
            let stamp = Self.zipNameFormatter.string(from: now)
            targetZip = downloads.appendingPathComponent("MagicKVM-diag-macOS-\(stamp).zip")
        }
        try fm.createDirectory(at: targetZip.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: targetZip.path) {
            try fm.removeItem(at: targetZip)
        }

        let stagingRoot = fm.temporaryDirectory.appendingPathComponent("MagicKVM-diag-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: stagingRoot)
        }

        let res = ProcessResourceSnapshot.capture(startTime: startTime)
        let hid = snapshotMetrics(reset: false)
        let infoDict = Bundle.main.infoDictionary ?? [:]
        let shortVer = (infoDict["CFBundleShortVersionString"] as? String) ?? "unknown"
        let buildVer = (infoDict["CFBundleVersion"] as? String) ?? "unknown"
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif

        let envText = """
        MagicKVM macOS Diagnostic Snapshot
        ExportedAt: \(Self.timestampFormatter.string(from: now))
        LoggingEnabled: \(isEnabled)
        AppVersion: \(shortVer) (\(buildVer))
        OSVersion: \(osVer) [\(arch)]
        ProcessRSS: \(String(format: "%.1f", res.rssMB)) MB
        ThreadCount: \(res.threadCount)
        UptimeSeconds: \(res.uptimeSeconds)
        LogDirectory: \(logDirectoryURL.path)
        PendingHIDSnapshot: \(hid.formattedSummary())

        --- Runtime Summary ---
        \(runtimeSummary)
        """
        let snapshotURL = stagingRoot.appendingPathComponent("environment_snapshot.txt")
        try envText.write(to: snapshotURL, atomically: true, encoding: .utf8)

        let existingLogs = listLogFiles()
        for logFile in existingLogs {
            let dest = stagingRoot.appendingPathComponent(logFile.lastPathComponent)
            try? fm.copyItem(at: logFile, to: dest)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--norsrc", stagingRoot.path, targetZip.path]
        var env = ProcessInfo.processInfo.environment
        env["COPYFILE_DISABLE"] = "1"
        proc.environment = env
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8) ?? "exit \(proc.terminationStatus)"
            throw NSError(
                domain: "DiagnosticLogger",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "打包诊断日志失败: \(errMsg)"]
            )
        }

        if isEnabled {
            info("diag", "已导出诊断日志包: \(targetZip.lastPathComponent) (含 \(existingLogs.count) 个日志文件)")
        }
        return targetZip
    }

    public func listLogFiles() -> [URL] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: logDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("magickvm-") && name.hasSuffix(".log")
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func cleanupExpiredLogsSync(now: Date = Date()) {
        writeQueue.sync {
            self.cleanupExpiredLogsLocked(now: now)
        }
    }

    // MARK: - 内部文件读写、按天分片与每日清理（仅在 writeQueue 执行）

    private func drainPendingLocked() {
        let batch = bufferLock.withLock { () -> [QueuedLogEntry] in
            flushScheduled = false
            guard !pendingEntries.isEmpty else { return [] }
            let out = pendingEntries
            pendingEntries.removeAll(keepingCapacity: true)
            return out
        }
        guard !batch.isEmpty else { return }

        var payload = ""
        payload.reserveCapacity(batch.count * 96)
        var lastEntryDate = batch[0].timestamp
        for entry in batch {
            lastEntryDate = entry.timestamp
            let dayStr = Self.dayFormatter.string(from: entry.timestamp)
            if dayStr != currentDateString {
                if !payload.isEmpty {
                    writeStringLocked(payload, forDate: currentDateString, now: entry.timestamp)
                    payload.removeAll(keepingCapacity: true)
                }
                currentDateString = dayStr
                cleanupExpiredLogsLocked(now: entry.timestamp)
            }
            let ts = Self.timestampFormatter.string(from: entry.timestamp)
            let sanitizedMsg = entry.message.replacingOccurrences(of: "\n", with: " ")
            payload.append("\(ts) [\(entry.level.rawValue)] [\(entry.category)] \(sanitizedMsg)\n")
        }
        if !payload.isEmpty {
            writeStringLocked(payload, forDate: currentDateString, now: lastEntryDate)
        }
    }

    private func appendDirectLineLocked(date: Date, level: DiagnosticLogLevel, category: String, message: String) {
        drainPendingLocked()
        let dayStr = Self.dayFormatter.string(from: date)
        if dayStr != currentDateString {
            currentDateString = dayStr
            cleanupExpiredLogsLocked(now: date)
        }
        let ts = Self.timestampFormatter.string(from: date)
        let sanitized = message.replacingOccurrences(of: "\n", with: " ")
        let line = "\(ts) [\(level.rawValue)] [\(category)] \(sanitized)\n"
        writeStringLocked(line, forDate: dayStr, now: date)
    }

    private func writeStringLocked(_ text: String, forDate dateStr: String, now: Date) {
        let fm = FileManager.default
        try? fm.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)

        let baseURL = logDirectoryURL.appendingPathComponent("magickvm-\(dateStr).log")
        if let attrs = try? fm.attributesOfItem(atPath: baseURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxFileBytes {
            rotateSegmentsLocked(dateStr: dateStr)
        }

        guard let data = text.data(using: .utf8) else { return }
        if !fm.fileExists(atPath: baseURL.path) {
            _ = fm.createFile(atPath: baseURL.path, contents: data, attributes: nil)
            cleanupExpiredLogsLocked(now: now)
            return
        }
        if let handle = try? FileHandle(forWritingTo: baseURL) {
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                // 忽略单次写盘异常，防止递归写入
            }
        }
    }

    private func rotateSegmentsLocked(dateStr: String) {
        let fm = FileManager.default
        let maxArchiveIdx = max(0, maxSegmentsPerDay - 1)
        if maxArchiveIdx == 0 {
            let base = logDirectoryURL.appendingPathComponent("magickvm-\(dateStr).log")
            try? fm.removeItem(at: base)
            return
        }

        let oldest = logDirectoryURL.appendingPathComponent("magickvm-\(dateStr).\(maxArchiveIdx).log")
        try? fm.removeItem(at: oldest)

        if maxArchiveIdx >= 2 {
            for idx in stride(from: maxArchiveIdx - 1, through: 1, by: -1) {
                let src = logDirectoryURL.appendingPathComponent("magickvm-\(dateStr).\(idx).log")
                let dst = logDirectoryURL.appendingPathComponent("magickvm-\(dateStr).\(idx + 1).log")
                if fm.fileExists(atPath: src.path) {
                    try? fm.removeItem(at: dst)
                    try? fm.moveItem(at: src, to: dst)
                }
            }
        }

        let base = logDirectoryURL.appendingPathComponent("magickvm-\(dateStr).log")
        let firstArchive = logDirectoryURL.appendingPathComponent("magickvm-\(dateStr).1.log")
        if fm.fileExists(atPath: base.path) {
            try? fm.removeItem(at: firstArchive)
            try? fm.moveItem(at: base, to: firstArchive)
        }
    }

    private func cleanupExpiredLogsLocked(now: Date) {
        let fm = FileManager.default
        let todayStr = Self.dayFormatter.string(from: now)
        let cutoff = now.addingTimeInterval(-retentionSeconds)
        guard let urls = try? fm.contentsOfDirectory(
            at: logDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for url in urls {
            let name = url.lastPathComponent
            guard name.hasPrefix("magickvm-"), name.hasSuffix(".log") else { continue }
            // 仅保留当天日志及最近 24 小时内的跨日日志，自动清理更早日期的历史日志
            if name.contains("magickvm-\(todayStr)") {
                continue
            }
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let mtime = values.contentModificationDate,
               mtime < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }
}
