import MagicKVMCore
import SwiftUI

/// macOS 菜单栏点击悬浮窗：采用 Apple Control Center / Bento 轻磨砂卡片美学，兼具高密度实用控制与克制视觉层次
public struct StatusMenuView: View {
    @ObservedObject var coordinator: AppCoordinator
    let onOpenMainWindow: () -> Void
    let onDismissPopover: () -> Void
    let onQuit: () -> Void

    @State private var isHoveringMainAction = false
    @State private var isHoveringConsole = false
    @State private var isHoveringExportLog = false
    @State private var isHoveringDisconnectAll = false
    @State private var isHoveringQuit = false

    public init(
        coordinator: AppCoordinator,
        onOpenMainWindow: @escaping () -> Void,
        onDismissPopover: @escaping () -> Void = {},
        onQuit: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        self.onOpenMainWindow = onOpenMainWindow
        self.onDismissPopover = onDismissPopover
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection

            if !coordinator.hasAccessibilityPermission {
                accessibilityBanner
            }

            if case .awaitingPairing(_, let remoteName, let remotePlatform, _, let code, let localAccepted, _) = coordinator.sessionState {
                pairingBanner(
                    remoteName: remoteName,
                    remotePlatform: remotePlatform,
                    code: code,
                    localAccepted: localAccepted
                )
            }

            if coordinator.kvmRole != .idle {
                activeRoleBanner
            }

            primaryScreenshotTile

            HStack(spacing: 8) {
                PopoverActionTile(
                    symbol: "paperplane.fill",
                    title: "发送文件",
                    subtitle: "直传文件与目录",
                    isEnabled: !coordinator.connectedPeers.isEmpty
                ) {
                    onDismissPopover()
                    coordinator.pickAndSendFiles()
                }

                PopoverActionTile(
                    symbol: "doc.on.clipboard.fill",
                    title: "同步剪贴板",
                    subtitle: "文本 · 图片 · 文件",
                    isEnabled: !coordinator.connectedPeers.isEmpty
                ) {
                    coordinator.syncClipboardNow()
                }
            }

            devicesCard

            if let notice = coordinator.lastStatusNotice, !notice.isEmpty {
                noticePill(notice)
            }

            Divider()
                .opacity(0.45)

            footerBar
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(width: 316)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.065))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    )
                Image(nsImage: StatusBarIconRenderer.image(state: coordinator.sessionState, role: coordinator.kvmRole))
                    .renderingMode(.template)
                    .foregroundStyle(.primary)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("MagicKVM")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(AppVersionInfo.shortVersionTag)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Text(endpointSubtitle)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                Circle()
                    .fill(statusTone)
                    .frame(width: 6, height: 6)
                Text(statusText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(statusTone)
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(statusTone.opacity(0.13), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(statusTone.opacity(0.26), lineWidth: 0.5)
            )
        }
    }

    // MARK: - Conditional Banners

    private var accessibilityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            Text("需授权“辅助功能”以启用跨屏控制")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("去授权") {
                onDismissPopover()
                coordinator.requestAccessibilityPermission()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.orange, in: Capsule())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.5)
        )
    }

    private func pairingBanner(
        remoteName: String,
        remotePlatform: PeerPlatform,
        code: String,
        localAccepted: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.rotation")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("配对验证 · \(remoteName) (\(remotePlatform.displayName))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                Spacer()
            }

            HStack(spacing: 8) {
                Text(code)
                    .font(.system(size: 16, weight: .bold, design: .monospaced))
                    .tracking(2.5)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                Spacer()

                if localAccepted {
                    Text("等待对方确认…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Button("拒绝") {
                        coordinator.respondToPairing(accepted: false)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.07), in: Capsule())

                    Button("信任连接") {
                        coordinator.respondToPairing(accepted: true)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.accentColor, in: Capsule())
                }
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.5)
        )
    }

    private var activeRoleBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: activeRoleSymbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.orange)

            Text(activeRoleDescription)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                coordinator.forceReturnLocalControl()
            } label: {
                HStack(spacing: 4) {
                    Text("切回本机")
                        .font(.system(size: 11, weight: .semibold))
                    Text("⌃⌥Esc")
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .opacity(0.85)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.orange, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.5)
        )
    }

    // MARK: - Primary Bento Screenshot Action

    private var primaryScreenshotTile: some View {
        VStack(spacing: 6) {
            Button {
                onDismissPopover()
                coordinator.beginScreenshotCapture(excludeAppWindows: true)
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.opacity(isHoveringMainAction ? 0.92 : 0.82))
                        Image(systemName: "camera.viewfinder")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 30, height: 30)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("区域截图标注")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(coordinator.isF1ScreenshotEnabled ? "自动识别窗口 · 支持 F1 触发" : "自动识别窗口 · 标注 · 贴图共享")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    KeycapBadge(text: "⌃⌥A")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    LinearGradient(
                        colors: [
                            Color.accentColor.opacity(isHoveringMainAction ? 0.24 : 0.16),
                            Color.accentColor.opacity(isHoveringMainAction ? 0.13 : 0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            Color.accentColor.opacity(isHoveringMainAction ? 0.45 : 0.28),
                            lineWidth: 0.6
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.14)) {
                    isHoveringMainAction = hovering
                }
            }

            if coordinator.pinnedScreenshotCount > 0 {
                Button {
                    coordinator.closeAllPinnedScreenshots()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "pin.slash")
                            .font(.system(size: 11, weight: .medium))
                        Text("关闭桌面全部贴图 (\(coordinator.pinnedScreenshotCount))")
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Devices Glass Card

    private var devicesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !coordinator.connectedPeers.isEmpty {
                HStack {
                    Text("在线设备 · \(coordinator.connectedPeers.count)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        coordinator.disconnect()
                    } label: {
                        Text("全部断开")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(isHoveringDisconnectAll ? .red : .secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                isHoveringDisconnectAll ? Color.red.opacity(0.12) : Color.primary.opacity(0.06),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        withAnimation(.easeOut(duration: 0.14)) {
                            isHoveringDisconnectAll = hovering
                        }
                    }
                }

                VStack(spacing: 6) {
                    ForEach(coordinator.connectedPeers) { peer in
                        ConnectedPeerPopoverRow(peer: peer) {
                            coordinator.disconnectPeer(id: peer.deviceID)
                        }
                    }
                }
            } else if !coordinator.discoveredPeers.isEmpty {
                HStack {
                    Text("局域网发现的设备")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                VStack(spacing: 6) {
                    ForEach(coordinator.discoveredPeers) { peer in
                        DiscoveredPeerPopoverRow(peer: peer) {
                            coordinator.connect(to: peer)
                        }
                    }
                }
            } else {
                HStack(spacing: 9) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("正在等待局域网设备连接…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                        Text("同一局域网打开 MagicKVM 即可自动发现")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func noticePill(_ notice: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor.opacity(0.85))
            Text(notice)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 8) {
            Button {
                onOpenMainWindow()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 12, weight: .medium))
                    Text("打开主控制台")
                        .font(.system(size: 12, weight: .medium))
                    KeycapBadge(text: "⌘0")
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5.5)
                .background(
                    isHoveringConsole ? Color.primary.opacity(0.085) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isHoveringConsole = hovering
                }
            }

            Spacer()

            Button {
                onDismissPopover()
                coordinator.exportDiagnosticLogs()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                    Text("导出日志")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 5.5)
                .background(
                    isHoveringExportLog ? Color.primary.opacity(0.085) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("导出诊断日志与性能摘要 (.zip)")
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isHoveringExportLog = hovering
                }
            }

            Button {
                onQuit()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .semibold))
                    Text("退出")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(isHoveringQuit ? .red : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5.5)
                .background(
                    isHoveringQuit ? Color.red.opacity(0.12) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isHoveringQuit = hovering
                }
            }
        }
    }

    // MARK: - Computed Helpers

    private var endpointSubtitle: String {
        if let ip = coordinator.localIPAddresses.first {
            if let port = coordinator.listeningPort {
                return "\(ip):\(port)"
            }
            return ip
        }
        return "局域网加密通道就绪"
    }

    private var statusText: String {
        switch coordinator.kvmRole {
        case .controllingPeer: return "跨屏控制中"
        case .controlledByPeer: return "被远端控制"
        case .idle:
            switch coordinator.sessionState {
            case .idle: return "等待连接"
            case .connecting: return "连接中"
            case .awaitingPairing: return "待配对"
            case .connected: return "已连接"
            case .error: return "异常"
            }
        }
    }

    private var statusTone: Color {
        switch coordinator.kvmRole {
        case .controllingPeer: return .blue
        case .controlledByPeer: return .purple
        case .idle:
            switch coordinator.sessionState {
            case .idle: return .secondary
            case .connecting, .awaitingPairing: return .orange
            case .connected: return .green
            case .error: return .red
            }
        }
    }

    private var activeRoleSymbol: String {
        switch coordinator.kvmRole {
        case .controllingPeer: return "arrow.up.right.and.arrow.down.left.rectangle.fill"
        case .controlledByPeer: return "display.and.arrow.down"
        case .idle: return "cursorarrow"
        }
    }

    private var activeRoleDescription: String {
        switch coordinator.kvmRole {
        case .controllingPeer(let name): return "正在控制「\(name)」"
        case .controlledByPeer(let name): return "正被「\(name)」控制"
        case .idle: return ""
        }
    }
}

// MARK: - Subcomponents

private struct PopoverActionTile: View {
    let symbol: String
    let title: String
    let subtitle: String
    let isEnabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary.opacity(0.6))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isEnabled ? .primary : .secondary)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.primary.opacity(isEnabled && isHovering ? 0.095 : 0.05),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(isEnabled && isHovering ? 0.16 : 0.08),
                        lineWidth: 0.5
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.52)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovering = hovering
            }
        }
    }
}

private struct ConnectedPeerPopoverRow: View {
    let peer: ConnectedPeerInfo
    let onDisconnect: () -> Void

    @State private var isHoveringDisconnect = false

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(Color.primary.opacity(0.065))
                    .frame(width: 26, height: 26)
                    .overlay(
                        Image(systemName: peer.platform == .windows ? "pc" : "desktopcomputer")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.85))
                    )
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2))
                    .offset(x: 2, y: 2)
            }

            VStack(alignment: .leading, spacing: 0.5) {
                Text(peer.deviceName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(peer.platform.displayName) · 已加密直连")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button(action: onDisconnect) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(isHoveringDisconnect ? .red : .secondary)
                    .frame(width: 20, height: 20)
                    .background(
                        isHoveringDisconnect ? Color.red.opacity(0.14) : Color.primary.opacity(0.05),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .help("断开 \(peer.deviceName)")
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isHoveringDisconnect = hovering
                }
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct DiscoveredPeerPopoverRow: View {
    let peer: DiscoveredPeer
    let onConnect: () -> Void

    @State private var isHoveringConnect = false

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(Color.primary.opacity(0.065))
                .frame(width: 26, height: 26)
                .overlay(
                    Image(systemName: peer.platform == .windows ? "pc" : "desktopcomputer")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                )

            VStack(alignment: .leading, spacing: 0.5) {
                Text(peer.deviceName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(peer.platform.displayName)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button(action: onConnect) {
                Text("连接")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isHoveringConnect ? .white : Color.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        isHoveringConnect ? Color.accentColor : Color.accentColor.opacity(0.14),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isHoveringConnect = hovering
                }
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct KeycapBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
    }
}
