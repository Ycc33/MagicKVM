import AppKit
import MagicKVMCore
import SwiftUI
import UniformTypeIdentifiers

public struct MainView: View {
    @ObservedObject var coordinator: AppCoordinator

    @State private var manualHost: String = ""
    @State private var manualPort: String = String(NetworkManager.defaultPort)
    @State private var isDropTargeted: Bool = false

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerBanner
                if !coordinator.hasAccessibilityPermission {
                    accessibilityWarningCard
                }
                if !coordinator.hasScreenCapturePermission {
                    screenCaptureWarningCard
                }
                if case .awaitingPairing(let remoteID, let remoteName, let remotePlatform, _, let code, let localAccepted, let remoteAccepted) = coordinator.sessionState {
                    pairingCard(
                        remoteID: remoteID,
                        remoteName: remoteName,
                        remotePlatform: remotePlatform,
                        code: code,
                        localAccepted: localAccepted,
                        remoteAccepted: remoteAccepted
                    )
                }
                if let notice = coordinator.lastStatusNotice, !notice.isEmpty {
                    noticeBanner(notice)
                }

                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 16) {
                        localDeviceCard
                        discoveryAndConnectCard
                        trustedPeersCard
                    }
                    .frame(maxWidth: .infinity)

                    VStack(alignment: .leading, spacing: 16) {
                        screenLayoutCard
                        transferSectionCard
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(20)
        }
        .frame(minWidth: 880, minHeight: 620)
    }

    // MARK: - 顶部状态栏

    private var headerBanner: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(statusColor.opacity(0.15))
                    .frame(width: 44, height: 44)
                Image(systemName: statusIconName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(statusColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("MagicKVM")
                        .font(.title2.bold())
                    Text(statusTitle)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(statusColor.opacity(0.15))
                        .foregroundStyle(statusColor)
                        .clipShape(Capsule())
                }
                Text(statusSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if coordinator.kvmRole != .idle {
                Button("切回本机控制 (⌃⌥Esc)") {
                    coordinator.forceReturnLocalControl()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }

            if case .connected = coordinator.sessionState {
                Button("断开连接") {
                    coordinator.disconnect()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var accessibilityWarningCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .font(.title2)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("需要授予「辅助功能」权限")
                    .font(.headline)
                Text("跨屏捕获与注入键鼠事件需要开启系统辅助功能权限。授权完成后切回本窗口将自动生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("重新检测") {
                coordinator.refreshPermissionsAndNetworkInfo()
            }
            .buttonStyle(.bordered)
            Button("前往授权") {
                coordinator.requestAccessibilityPermission()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.orange.opacity(0.4), lineWidth: 1)
        )
    }

    private var screenCaptureWarningCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "camera.viewfinder")
                .font(.title2)
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("截图需要「屏幕录制」权限")
                    .font(.headline)
                Text("使用 Snipaste 风格区域截图标注与局域网贴图共享前，请允许屏幕录制权限。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("重新检测") {
                coordinator.refreshPermissionsAndNetworkInfo()
            }
            .buttonStyle(.bordered)
            Button("前往授权") {
                coordinator.requestScreenCapturePermission()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.blue.opacity(0.35), lineWidth: 1)
        )
    }

    private func pairingCard(
        remoteID: String,
        remoteName: String,
        remotePlatform: PeerPlatform,
        code: String,
        localAccepted: Bool,
        remoteAccepted: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("安全配对码确认 — \(remoteName) (\(remotePlatform.displayName))")
                        .font(.headline)
                    Text("请核对两台设备上显示的 6 位安全配对码是否完全一致（\(remoteID.prefix(8))）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(code)
                    .font(.system(size: 28, weight: .bold, design: .monospaced))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }

            HStack {
                if localAccepted && !remoteAccepted {
                    Label("本机已同意，正在等待对方确认…", systemImage: "hourglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text(remoteAccepted ? "对方已同意配对，请在本机确认：" : "确认后将建立端到端加密连接并记住该设备。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("拒绝") {
                    coordinator.respondToPairing(accepted: false)
                }
                .buttonStyle(.bordered)
                if !localAccepted {
                    Button("确认配对并记住此设备") {
                        coordinator.respondToPairing(accepted: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(14)
        .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.blue.opacity(0.4), lineWidth: 1)
        )
    }

    private func noticeBanner(_ text: String) -> some View {
        HStack {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)
            Text(text)
                .font(.subheadline)
            Spacer()
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 左侧：本机信息与设备发现

    private var localDeviceCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("设备名称")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(coordinator.localDeviceName)
                        .fontWeight(.medium)
                }

                HStack {
                    Text("监听端口")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(coordinator.listeningPort.map(String.init) ?? "未就绪")
                        .font(.system(.body, design: .monospaced))
                }

                Divider()

                HStack {
                    Text("局域网 IP（点击复制）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        coordinator.refreshPermissionsAndNetworkInfo()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("刷新本机局域网 IP 与权限状态")
                }

                if coordinator.localIPAddresses.isEmpty {
                    Text("未检测到活跃的局域网 IPv4 地址，请检查 Wi-Fi 或网线连接。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coordinator.localIPAddresses, id: \.self) { ip in
                        let portText = coordinator.listeningPort.map { ":\($0)" } ?? ""
                        HStack {
                            Text("\(ip)\(portText)")
                                .font(.system(.subheadline, design: .monospaced))
                            Spacer()
                            Button("复制") {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(ip, forType: .string)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(6)
        } label: {
            Label("本机网络信息", systemImage: "desktopcomputer")
                .font(.headline)
        }
    }

    private var discoveryAndConnectCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Text("局域网自动发现 (Bonjour)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if coordinator.discoveredPeers.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "bonjour")
                            .foregroundStyle(.secondary)
                        Text("正在搜索同局域网内打开 MagicKVM 的 Mac / Windows 设备…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else {
                    ForEach(coordinator.discoveredPeers) { peer in
                        HStack {
                            Image(systemName: peer.platform == .windows ? "pc" : "laptopcomputer")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(peer.deviceName)
                                        .fontWeight(.medium)
                                    Text(peer.platform.displayName)
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.15))
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                }
                                if let peerID = peer.deviceID,
                                   coordinator.trustedPeers.contains(where: { $0.deviceID == peerID }) {
                                    Text("已信任设备 · 可免确认自动重连")
                                        .font(.caption2)
                                        .foregroundStyle(.green)
                                }
                            }
                            Spacer()
                            Button("连接") {
                                coordinator.connect(to: peer)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isConnectingOrConnected)
                        }
                        .padding(.vertical, 3)
                    }
                }

                Divider()

                Text("手动 IP 直连（跨网段或禁用组播时使用）")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField("对方局域网 IP（如 192.168.1.20）", text: $manualHost)
                        .textFieldStyle(.roundedBorder)
                    TextField("端口", text: $manualPort)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                    Button("直连") {
                        coordinator.connectManual(host: manualHost, portString: manualPort)
                    }
                    .buttonStyle(.bordered)
                    .disabled(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isConnectingOrConnected)
                }
            }
            .padding(6)
        } label: {
            Label("连接其他设备 (Mac / Windows)", systemImage: "network")
                .font(.headline)
        }
    }

    private var trustedPeersCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if coordinator.trustedPeers.isEmpty {
                    Text("暂无已信任设备，首次配对确认后会自动记录在此处。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(coordinator.trustedPeers) { peer in
                        HStack {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(peer.deviceName)
                                    .fontWeight(.medium)
                                Text("ID: \(peer.deviceID.prefix(8))…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("移除信任") {
                                coordinator.removeTrustedPeer(peer)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(6)
        } label: {
            Label("已信任设备", systemImage: "person.2.badge.key.fill")
                .font(.headline)
        }
    }

    // MARK: - 右侧：跨屏方位与拖拽传输

    private var screenLayoutCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Text("选择另一台 Mac 位于本机屏幕的哪个方向（连接后对方自动设为相反方向）：")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    VStack(spacing: 8) {
                        edgeButton(.top)
                        HStack(spacing: 12) {
                            edgeButton(.left)
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.accentColor.opacity(0.14))
                                .overlay(
                                    VStack(spacing: 2) {
                                        Image(systemName: "macbook")
                                            .font(.title3)
                                        Text("本机")
                                            .font(.caption2.bold())
                                    }
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(Color.accentColor.opacity(0.5), lineWidth: 1.5)
                                )
                                .frame(width: 96, height: 60)
                            edgeButton(.right)
                        }
                        edgeButton(.bottom)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)

                Divider()

                Toggle("拖着文件靠近跨屏边缘时自动弹出投送条", isOn: $coordinator.isEdgeDropEnabled)
                Toggle("跨屏时自动同步剪贴板（支持文本、截图、文件 ⌘C/⌘V）", isOn: $coordinator.isClipboardSyncEnabled)
                Toggle("跨系统智能快捷键（Windows 控制本机时 Ctrl ↔ ⌘）", isOn: $coordinator.isSmartModifierMappingEnabled)
                Toggle("启用 F1 快捷键截图标注（默认快捷键 ⌃⌥A 始终可用）", isOn: $coordinator.isF1ScreenshotEnabled)
                Toggle("收到对端局域网截图时自动弹出置顶贴图", isOn: $coordinator.isAutoPinRemoteScreenshotEnabled)

                HStack(spacing: 8) {
                    Button("区域截图 (⌃⌥A)") {
                        coordinator.beginScreenshotCapture()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    if coordinator.pinnedScreenshotCount > 0 {
                        Button("关闭全部贴图 (\(coordinator.pinnedScreenshotCount))") {
                            coordinator.closeAllPinnedScreenshots()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button("同步剪贴板") {
                        coordinator.syncClipboardNow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!isConnected)

                    Spacer()
                    Text("切回热键：⌃⌥Esc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("文件接收保存目录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(coordinator.dropDirectoryURL.path)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("打开") {
                        coordinator.openDropDirectoryInFinder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("更改…") {
                        coordinator.chooseDropDirectory()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(6)
        } label: {
            Label("屏幕方位与协作设置", systemImage: "rectangle.split.2x1")
                .font(.headline)
        }
    }

    private func edgeButton(_ edge: ScreenEdge) -> some View {
        let selected = coordinator.edgeTowardsPeer == edge
        return Button {
            coordinator.edgeTowardsPeer = edge
        } label: {
            HStack(spacing: 4) {
                Image(systemName: edge.symbolName)
                Text("放\(edge.displayName)")
            }
            .frame(width: 78, height: 30)
        }
        .buttonStyle(.borderedProminent)
        .tint(selected ? .accentColor : .gray.opacity(0.35))
    }

    private var transferSectionCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                // 直接拖拽上传区
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                        )
                        .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.45))
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(isDropTargeted ? Color.accentColor.opacity(0.1) : Color.clear)
                        )
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.up.doc.on.clipboard")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("把文件或文件夹拖到这里，或拖向屏幕\(coordinator.edgeTowardsPeer.displayName)边缘")
                                .font(.subheadline.weight(.medium))
                            Text("接收后自动保存至对端下载目录并写入对端剪贴板（支持递归文件夹与 SHA-256 校验）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("选择文件…") {
                            coordinator.pickAndSendFiles()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!isConnected)
                    }
                    .padding(10)
                }
                .frame(minHeight: 62)
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleSwiftUIDrop(providers: providers)
                }

                if coordinator.transferRecords.isEmpty {
                    Text("暂无文件传输记录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 12)
                } else {
                    HStack {
                        Text("传输任务")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("清除已完成") {
                            coordinator.clearCompletedTransfers()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }

                    ForEach(coordinator.transferRecords) { record in
                        transferRow(record)
                    }
                }
            }
            .padding(6)
        } label: {
            Label("局域网文件传输", systemImage: "tray.and.arrow.up.fill")
                .font(.headline)
        }
    }

    private func transferRow(_ record: TransferProgressRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: record.direction == .sending ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(record.direction == .sending ? .blue : .green)
                Text(record.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text(byteCountString(record.completedBytes) + " / " + byteCountString(record.totalBytes))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            switch record.status {
            case .inProgress:
                ProgressView(value: record.fractionCompleted)
                    .progressViewStyle(.linear)
            case .completed:
                HStack {
                    Label("校验通过", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Spacer()
                    if record.direction == .receiving, let firstURL = record.savedURLs.first {
                        Button("在访达中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([firstURL])
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - 辅助计算属性

    private var isConnected: Bool {
        if case .connected = coordinator.sessionState { return true }
        return false
    }

    private var isConnectingOrConnected: Bool {
        switch coordinator.sessionState {
        case .connecting, .awaitingPairing, .connected:
            return true
        case .idle, .error:
            return false
        }
    }

    private var statusColor: Color {
        switch coordinator.kvmRole {
        case .controllingPeer:
            return .purple
        case .controlledByPeer:
            return .orange
        case .idle:
            switch coordinator.sessionState {
            case .connected: return .green
            case .connecting, .awaitingPairing: return .blue
            case .error: return .red
            case .idle: return .secondary
            }
        }
    }

    private var statusIconName: String {
        switch coordinator.kvmRole {
        case .controllingPeer: return "cursorarrow.motionlines"
        case .controlledByPeer: return "display.and.arrow.down"
        case .idle:
            switch coordinator.sessionState {
            case .connected: return "link.circle.fill"
            case .connecting, .awaitingPairing: return "lock.rotation"
            case .error: return "exclamationmark.triangle.fill"
            case .idle: return "keyboard.badge.ellipsis"
            }
        }
    }

    private var statusTitle: String {
        switch coordinator.kvmRole {
        case .controllingPeer(let name):
            return "正在控制 \(name)"
        case .controlledByPeer(let name):
            return "正被 \(name) 控制"
        case .idle:
            switch coordinator.sessionState {
            case .idle: return "等待连接"
            case .connecting(let target): return "正在连接 \(target)…"
            case .awaitingPairing(_, let name, let platform, _, _, _, _): return "等待配对：\(name) (\(platform.displayName))"
            case .connected(_, let name, let platform, _): return "已连接：\(name) (\(platform.displayName))"
            case .error: return "连接异常"
            }
        }
    }

    private var statusSubtitle: String {
        switch coordinator.sessionState {
        case .idle:
            return "在另一台 Mac 或 Windows PC 打开 MagicKVM 后即可从左侧列表一键配对连接"
        case .connecting:
            return "正在交换 Curve25519 会话密钥与身份签名…"
        case .awaitingPairing:
            return "请确认上方显示的 6 位安全配对码在两台设备上完全一致"
        case .connected(_, let name, _, _):
            return "鼠标移向屏幕\(coordinator.edgeTowardsPeer.displayName)即可切换至 \(name)；拖文件到边缘即可直传"
        case .error(let msg):
            return msg
        }
    }

    private func byteCountString(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    private func handleSwiftUIDrop(providers: [NSItemProvider]) -> Bool {
        let lock = NSLock()
        var urls: [URL] = []
        let group = DispatchGroup()

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                } else if let url = item as? URL, url.isFileURL {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            if !urls.isEmpty {
                coordinator.sendDroppedFiles(urls)
            }
        }
        return !providers.isEmpty
    }
}
