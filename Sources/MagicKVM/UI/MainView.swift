import AppKit
import MagicKVMCore
import SwiftUI
import UniformTypeIdentifiers

public enum MainConsoleTab: String, CaseIterable, Identifiable {
    case layoutAndPeers = "屏幕布局与设备"
    case screenshot = "截图标注"
    case filesAndStorage = "文件传输与存储"
    case security = "安全与信任设备"

    public var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .layoutAndPeers: return "rectangle.3.group"
        case .screenshot: return "camera.viewfinder"
        case .filesAndStorage: return "folder.badge.gearshape"
        case .security: return "lock.shield"
        }
    }
}

public struct MainView: View {
    @ObservedObject var coordinator: AppCoordinator

    @State private var selectedTab: MainConsoleTab = .layoutAndPeers
    @State private var isDropTargeted: Bool = false

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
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

                // 顶部 4 大分页切换栏
                HStack(spacing: 8) {
                    ForEach(MainConsoleTab.allCases) { tab in
                        Button {
                            selectedTab = tab
                        } label: {
                            Label(tab.rawValue, systemImage: tab.symbolName)
                                .font(.subheadline.weight(selectedTab == tab ? .semibold : .regular))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    selectedTab == tab
                                        ? Color.accentColor.opacity(0.18)
                                        : Color.secondary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                                .foregroundStyle(selectedTab == tab ? Color.accentColor : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch selectedTab {
                    case .layoutAndPeers:
                        DeskflowGridView(coordinator: coordinator)
                    case .screenshot:
                        screenshotTabView
                    case .filesAndStorage:
                        filesAndStorageTabView
                    case .security:
                        securityAndTrustTabView
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
        }
        .frame(minWidth: 880, minHeight: 620)
    }

    // MARK: - 顶部全局状态与告警横幅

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

            Button("立即截图 (⌃⌥A)") {
                coordinator.beginScreenshotCapture(excludeAppWindows: true)
            }
            .buttonStyle(.bordered)

            if coordinator.kvmRole != .idle {
                Button("切回本机控制 (⌃⌥Esc)") {
                    coordinator.forceReturnLocalControl()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }

            if !coordinator.connectedPeers.isEmpty || isSessionConnecting {
                Button(coordinator.connectedPeers.isEmpty ? "取消连接" : "全部断开") {
                    coordinator.disconnect()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(10)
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
        .padding(12)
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
                Text("使用高清无损区域截图、标注与局域网贴图共享前，请允许屏幕录制权限。")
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
        .padding(12)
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
        .padding(12)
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

    // MARK: - 分页 2：截图标注与保存路径

    private var screenshotTabView: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("1:1 高清截图标注与局域网共享", systemImage: "camera.viewfinder")
                            .font(.headline)
                        Spacer()
                        Button("立即区域截图 (⌃⌥A)") {
                            coordinator.beginScreenshotCapture(excludeAppWindows: true)
                        }
                        .buttonStyle(.borderedProminent)

                        if coordinator.pinnedScreenshotCount > 0 {
                            Button("关闭全部贴图 (\(coordinator.pinnedScreenshotCount))") {
                                coordinator.closeAllPinnedScreenshots()
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    Text("全局按 ⌃ Control + ⌥ Option + A 冻屏框选（截图结束不会唤起本控制台窗口），支持 8 手柄调整、像素放大镜取色、矩形/椭圆/箭头/画笔/荧光笔/马赛克/文字/橡皮擦与撤销重做。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider()

                    Toggle("按 F1 一键触发区域截图", isOn: $coordinator.isF1ScreenshotEnabled)
                    Toggle("收到对端局域网直享截图时自动弹出桌面置顶贴图", isOn: $coordinator.isAutoPinRemoteScreenshotEnabled)
                    Toggle("收到对端共享截图时自动保存到下方截图目录", isOn: $coordinator.isArchiveIncomingScreenshotEnabled)
                }
                .padding(8)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Label("截图保存位置与保存方式", systemImage: "folder")
                        .font(.headline)

                    Toggle("点击保存 / 按 ⌘S 时直接一键自动保存到默认截图目录（不弹出保存框）", isOn: $coordinator.isAutoSaveScreenshotEnabled)

                    HStack {
                        Text("当前截图保存目录：")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(coordinator.screenshotSaveDirectoryURL.path)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("打开目录") {
                            coordinator.openScreenshotSaveDirectoryInFinder()
                        }
                        .buttonStyle(.bordered)
                        Button("恢复默认") {
                            coordinator.resetScreenshotDirectoryToDefault()
                        }
                        .buttonStyle(.bordered)
                        Button("更改目录…") {
                            coordinator.chooseScreenshotSaveDirectory()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(8)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Text("截图与贴图常用快捷键")
                        .font(.headline)
                    Text("• 选区与调色：`C` 复制当前像素 `#RRGGBB` 色值；方向键微调 1px 选区；右键可退出绘图工具或取消截图")
                    Text("• 桌面贴图：`T` 或 `F3` 置顶贴图，贴图窗口上滚轮缩放 `25%–300%`，右键调节透明度 `100%/80%/50%`，双击或 `Esc` 关闭")
                    Text("• 局域网直享：`⌘ + Enter`（Windows 为 `Ctrl + Enter`）直接推送到对端桌面并写入对端剪贴板")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - 分页 3：文件传输与存储设置

    private var filesAndStorageTabView: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Label("文件接收保存目录与拖拽投送设置", systemImage: "externaldrive.badge.checkmark")
                        .font(.headline)

                    HStack {
                        Text("接收文件保存目录：")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(coordinator.dropDirectoryURL.path)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("打开目录") {
                            coordinator.openDropDirectoryInFinder()
                        }
                        .buttonStyle(.bordered)
                        Button("恢复默认下载") {
                            coordinator.resetDropDirectoryToDefault()
                        }
                        .buttonStyle(.bordered)
                        Button("更改保存位置…") {
                            coordinator.chooseDropDirectory()
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Toggle("按发送设备名称自动分目录存放收到的文件", isOn: $coordinator.isSubfolderPerPeerEnabled)
                    Toggle("开启屏幕边缘拖拽热区浮窗投送（靠近已连接设备的屏幕边缘自动弹出）", isOn: $coordinator.isEdgeDropEnabled)
                }
                .padding(8)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("局域网极速文件传输", systemImage: "arrow.up.arrow.down.circle.fill")
                            .font(.headline)
                        Spacer()
                        if coordinator.connectedPeers.count > 1 {
                            Picker("目标设备", selection: Binding(
                                get: { coordinator.selectedTransferTargetPeerID ?? coordinator.connectedPeers.first?.deviceID ?? "" },
                                set: { coordinator.selectedTransferTargetPeerID = $0 }
                            )) {
                                ForEach(coordinator.connectedPeers) { peer in
                                    Text(peer.deviceName).tag(peer.deviceID)
                                }
                            }
                            .frame(width: 180)
                        }
                        Button("同步剪贴板") {
                            coordinator.syncClipboardNow()
                        }
                        .buttonStyle(.bordered)
                        .disabled(coordinator.connectedPeers.isEmpty)

                        Button("选择文件/文件夹发送…") {
                            coordinator.pickAndSendFiles()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(coordinator.connectedPeers.isEmpty)
                    }

                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(
                                isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                                style: StrokeStyle(lineWidth: 2, dash: [6, 4])
                            )
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(isDropTargeted ? Color.accentColor.opacity(0.1) : Color.secondary.opacity(0.05))
                            )
                        VStack(spacing: 5) {
                            Image(systemName: "tray.and.arrow.up.fill")
                                .font(.title2)
                                .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                            Text("可将文件或文件夹直接拖入此处，或直接拖向桌面任意已连设备的屏幕边缘")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                    }
                    .frame(height: 82)
                    .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted) { providers in
                        handleSwiftUIDrop(providers: providers)
                    }

                    if !coordinator.transferRecords.isEmpty {
                        HStack {
                            Text("传输记录")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("清空已完成") {
                                coordinator.clearCompletedTransfers()
                            }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(.blue)
                        }

                        VStack(spacing: 8) {
                            ForEach(coordinator.transferRecords.prefix(12)) { record in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Image(systemName: record.direction == .sending ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                            .foregroundStyle(record.direction == .sending ? .blue : .green)
                                        Text(record.title)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(byteCountString(record.completedBytes)) / \(byteCountString(record.totalBytes))")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    switch record.status {
                                    case .inProgress:
                                        ProgressView(value: record.fractionCompleted)
                                    case .completed:
                                        Text("传输完成（已写入剪贴板并完成 SHA-256 校验）")
                                            .font(.caption2)
                                            .foregroundStyle(.green)
                                    case .failed(let reason):
                                        Text("失败：\(reason)")
                                            .font(.caption2)
                                            .foregroundStyle(.red)
                                    }
                                }
                                .padding(8)
                                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    // MARK: - 分页 4：本机信息与已信任设备

    private var securityAndTrustTabView: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Label("本机网络信息与服务端口", systemImage: "desktopcomputer")
                        .font(.headline)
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
                        Text(coordinator.listeningPort.map(String.init) ?? "未启动")
                            .font(.system(.body, design: .monospaced))
                    }
                    HStack(alignment: .top) {
                        Text("局域网 IP")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(coordinator.localIPAddresses.isEmpty ? "无活跃局域网连接" : coordinator.localIPAddresses.joined(separator: " · "))
                            .font(.system(.caption, design: .monospaced))
                            .multilineTextAlignment(.trailing)
                    }
                }
                .padding(8)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Label("已信任的免确认自动连接设备（Curve25519 + Ed25519 公钥锁定）", systemImage: "checkmark.seal.fill")
                        .font(.headline)

                    if coordinator.trustedPeers.isEmpty {
                        Text("暂无已信任设备。首次配对通过 6 位安全确认码后会自动保存公钥指纹。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(coordinator.trustedPeers) { peer in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.deviceName)
                                        .font(.subheadline.weight(.medium))
                                    Text("ID: \(peer.deviceID.prefix(12))…")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("取消信任") {
                                    coordinator.removeTrustedPeer(peer)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(8)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    // MARK: - 状态指示

    private var isSessionConnecting: Bool {
        if case .connecting = coordinator.sessionState { return true }
        return false
    }

    private var statusColor: Color {
        switch coordinator.kvmRole {
        case .controllingPeer:
            return .purple
        case .controlledByPeer:
            return .orange
        case .idle:
            if !coordinator.connectedPeers.isEmpty {
                return .green
            }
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
            if !coordinator.connectedPeers.isEmpty {
                return "link.circle.fill"
            }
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
            if coordinator.connectedPeers.count > 1 {
                return "已连接 \(coordinator.connectedPeers.count) 台设备"
            }
            if let first = coordinator.connectedPeers.first {
                return "已连接：\(first.deviceName) (\(first.platform.displayName))"
            }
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
        if !coordinator.connectedPeers.isEmpty {
            let names = coordinator.connectedPeers.map(\.deviceName).joined(separator: "、")
            return "当前在线组网：\(names) — 拖放显示器摆好位置后把鼠标移向对应屏幕边缘即可丝滑跨屏"
        }
        switch coordinator.sessionState {
        case .idle:
            return "在多台 Mac 或 Windows PC 上打开 MagicKVM，点击下方设备一键配对即可同时组网"
        case .connecting:
            return "正在交换 Curve25519 会话密钥与身份签名…"
        case .awaitingPairing:
            return "请确认上方显示的 6 位安全配对码在两台设备上完全一致"
        case .connected:
            return "多设备局域网组网就绪"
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
