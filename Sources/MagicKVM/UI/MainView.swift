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
        case .layoutAndPeers: return "display.2"
        case .screenshot: return "camera.viewfinder"
        case .filesAndStorage: return "paperplane"
        case .security: return "checkmark.shield"
        }
    }
}

public struct MainView: View {
    @ObservedObject var coordinator: AppCoordinator

    @State private var selectedTab: MainConsoleTab = .layoutAndPeers
    @State private var isDropTargeted: Bool = false
    @State private var didCopyLocalIP: Bool = false

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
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

                // 一体式轻磨砂主分页轨道
                HStack(spacing: 4) {
                    ForEach(MainConsoleTab.allCases) { tab in
                        let isSelected = (selectedTab == tab)
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                selectedTab = tab
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: tab.symbolName)
                                    .font(.system(size: 12, weight: .semibold))
                                Text(tab.rawValue)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                            }
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor.opacity(0.32) : Color.clear,
                                        lineWidth: 0.6
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(4)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()
                .opacity(0.45)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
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
                .padding(.vertical, 14)
            }
        }
        .frame(minWidth: 880, minHeight: 620)
    }

    // MARK: - 顶部全局状态与告警横幅

    private var headerBanner: some View {
        HStack(spacing: 14) {
            BrandHeroEmblem(
                visualState: StatusBarVisualState(sessionState: coordinator.sessionState, role: coordinator.kvmRole),
                accentColor: statusColor
            )

            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 8) {
                    Text("MagicKVM")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.primary)

                    Text(AppVersionInfo.shortVersionTag)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.primary.opacity(0.065), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.5)
                        )

                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6.5, height: 6.5)
                        Text(statusTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(statusColor)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(statusColor.opacity(0.14), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(statusColor.opacity(0.28), lineWidth: 0.5)
                    )
                }

                Text(statusSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                ConsolePillButton(
                    "立即截图",
                    systemImage: "camera.viewfinder",
                    keycap: "⌃⌥A",
                    tone: .accent
                ) {
                    coordinator.beginScreenshotCapture(excludeAppWindows: true)
                }

                if coordinator.kvmRole != .idle {
                    ConsolePillButton(
                        "切回本机",
                        systemImage: "arrow.uturn.backward.circle.fill",
                        keycap: "⌃⌥Esc",
                        tone: .orange
                    ) {
                        coordinator.forceReturnLocalControl()
                    }
                }

                if !coordinator.connectedPeers.isEmpty || isSessionConnecting {
                    ConsolePillButton(
                        coordinator.connectedPeers.isEmpty ? "取消连接" : "全部断开",
                        systemImage: "power",
                        tone: .dangerSubtle
                    ) {
                        coordinator.disconnect()
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.primary.opacity(0.042), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.085), lineWidth: 0.6)
        )
    }

    private var accessibilityWarningCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.orange.opacity(0.18))
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("需要授予「辅助功能」权限")
                    .font(.system(size: 13, weight: .semibold))
                Text("跨屏捕获与注入键鼠事件需要开启系统辅助功能权限。授权完成后切回本窗口将自动生效。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ConsolePillButton("重新检测", compact: true) {
                coordinator.refreshPermissionsAndNetworkInfo()
            }
            ConsolePillButton("前往授权", tone: .orange, compact: true) {
                coordinator.requestAccessibilityPermission()
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.7)
        )
    }

    private var screenCaptureWarningCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.blue.opacity(0.18))
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.blue)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("截图需要「屏幕录制」权限")
                    .font(.system(size: 13, weight: .semibold))
                Text("使用高清无损区域截图、标注与局域网贴图共享前，请允许屏幕录制权限。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ConsolePillButton("重新检测", compact: true) {
                coordinator.refreshPermissionsAndNetworkInfo()
            }
            ConsolePillButton("前往授权", tone: .accent, compact: true) {
                coordinator.requestScreenCapturePermission()
            }
        }
        .padding(12)
        .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.blue.opacity(0.30), lineWidth: 0.7)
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
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.accentColor.opacity(0.18))
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 2) {
                    Text("安全配对码确认 — \(remoteName) (\(remotePlatform.displayName))")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("请核对两台设备上显示的 6 位安全配对码是否完全一致（\(remoteID.prefix(8))）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(code)
                    .font(.system(size: 26, weight: .bold, design: .monospaced))
                    .tracking(3)
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 0.6)
                    )
            }

            HStack {
                if localAccepted && !remoteAccepted {
                    Label("本机已同意，正在等待对方确认…", systemImage: "hourglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    Text(remoteAccepted ? "对方已同意配对，请在本机确认：" : "确认后将建立端到端加密连接并记住该设备。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ConsolePillButton("拒绝", tone: .dangerSubtle, compact: true) {
                    coordinator.respondToPairing(accepted: false)
                }
                if !localAccepted {
                    ConsolePillButton("确认配对并记住此设备", tone: .accent, compact: true) {
                        coordinator.respondToPairing(accepted: true)
                    }
                }
            }
        }
        .padding(13)
        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 0.7)
        )
    }

    private func noticeBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(Color.accentColor)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.9))
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.5)
        )
    }

    // MARK: - 分页 2：截图标注与保存路径

    private var screenshotTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 14) {
                    ConsoleSectionHeader(
                        symbol: "camera.viewfinder",
                        tint: .accentColor,
                        title: "1:1 高清截图标注与局域网共享",
                        subtitle: "冻屏自动捕获应用窗口 · 结束标注不会打断当前前台应用"
                    ) {
                        HStack(spacing: 8) {
                            if coordinator.pinnedScreenshotCount > 0 {
                                ConsolePillButton("关闭贴图 (\(coordinator.pinnedScreenshotCount))", systemImage: "pin.slash", compact: true) {
                                    coordinator.closeAllPinnedScreenshots()
                                }
                            }
                            ConsolePillButton("立即区域截图", systemImage: "camera.viewfinder", keycap: "⌃⌥A", tone: .accent, compact: true) {
                                coordinator.beginScreenshotCapture(excludeAppWindows: true)
                            }
                        }
                    }

                    Divider().opacity(0.45)

                    ConsoleToggleRow(
                        "按 F1 一键触发区域截图",
                        subtitle: "在主机与受控从机上按下 F1 均可直接在当前屏幕开启冻屏截图标注",
                        isOn: $coordinator.isF1ScreenshotEnabled
                    )
                    ConsoleToggleRow(
                        "收到对端局域网直享截图时自动弹出桌面置顶贴图",
                        subtitle: "贴图支持滚轮 25%–300% 缩放、右键调节透明度与一键复制保存",
                        isOn: $coordinator.isAutoPinRemoteScreenshotEnabled
                    )
                    ConsoleToggleRow(
                        "收到对端共享截图时自动归档保存到截图目录",
                        subtitle: "同时自动写入本机系统剪贴板，可直接 ⌘V 粘贴",
                        isOn: $coordinator.isArchiveIncomingScreenshotEnabled
                    )
                }
            }

            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    ConsoleSectionHeader(
                        symbol: "folder.fill",
                        tint: .blue,
                        title: "截图保存位置与存储方式"
                    )

                    ConsoleToggleRow(
                        "点击保存 / 按 ⌘S 时直接一键自动保存到默认截图目录",
                        subtitle: "关闭时每次保存都会弹出系统路径选择框",
                        isOn: $coordinator.isAutoSaveScreenshotEnabled
                    )

                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "externaldrive")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Text(coordinator.screenshotSaveDirectoryURL.path)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.85))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )

                        ConsolePillButton("打开目录", compact: true) {
                            coordinator.openScreenshotSaveDirectoryInFinder()
                        }
                        ConsolePillButton("恢复默认", compact: true) {
                            coordinator.resetScreenshotDirectoryToDefault()
                        }
                        ConsolePillButton("更改目录…", tone: .accent, compact: true) {
                            coordinator.chooseScreenshotSaveDirectory()
                        }
                    }
                }
            }

            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    ConsoleSectionHeader(
                        symbol: "sparkles.rectangle.stack",
                        tint: .indigo,
                        title: "截图与贴图常用快捷键"
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        screenshotTipRow("选区与调色", "C 复制当前像素 #RRGGBB 色值；方向键微调 1px；右键退出工具或取消截图")
                        screenshotTipRow("标注增强", "直线/箭头按 Shift 画 45° 直线；文字输入时鼠标滚轮实时调节字号")
                        screenshotTipRow("桌面贴图", "T 或 F3 置顶贴图，滚轮缩放 25%–300%，右键切透明度 100%/80%/50%")
                        screenshotTipRow("局域网直享", "⌘ + Enter（Windows 为 Ctrl + Enter）直享到对端桌面与剪贴板")
                    }
                }
            }
        }
    }

    private func screenshotTipRow(_ label: String, _ desc: String) -> some View {
        HStack(spacing: 10) {
            ConsoleKeycap(text: label)
                .frame(width: 88, alignment: .leading)
            Text(desc)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    // MARK: - 分页 3：文件传输与存储设置

    private var filesAndStorageTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    ConsoleSectionHeader(
                        symbol: "externaldrive.badge.checkmark",
                        tint: .teal,
                        title: "文件接收目录与边缘投送设置"
                    )

                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Text(coordinator.dropDirectoryURL.path)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.85))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )

                        ConsolePillButton("打开目录", compact: true) {
                            coordinator.openDropDirectoryInFinder()
                        }
                        ConsolePillButton("恢复默认", compact: true) {
                            coordinator.resetDropDirectoryToDefault()
                        }
                        ConsolePillButton("更改位置…", tone: .accent, compact: true) {
                            coordinator.chooseDropDirectory()
                        }
                    }

                    Divider().opacity(0.45)

                    ConsoleToggleRow(
                        "按发送设备名称自动分目录存放收到的文件",
                        subtitle: "多机协同传文件时便于区分来源设备",
                        isOn: $coordinator.isSubfolderPerPeerEnabled
                    )
                    ConsoleToggleRow(
                        "跨屏无缝接力拖拽文件",
                        subtitle: "拖着文件穿过边缘自动传至对端，浮出随手拖拽卡片并写入剪贴板 ⌘V（同时保留副本到接收目录）",
                        isOn: $coordinator.isSeamlessDragRelayEnabled
                    )
                    ConsoleToggleRow(
                        "开启屏幕边缘拖拽热区浮窗投送",
                        subtitle: "关闭无缝接力或连接旧版设备时，拖着文件靠近边缘自动浮出投送窗口",
                        isOn: $coordinator.isEdgeDropEnabled
                    )
                }
            }

            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    ConsoleSectionHeader(
                        symbol: "paperplane.fill",
                        tint: .accentColor,
                        title: "局域网极速文件传输",
                        subtitle: "SHA-256 逐文件完整性校验 · 支持文件夹递归与断点安全清理"
                    ) {
                        HStack(spacing: 8) {
                            if coordinator.connectedPeers.count > 1 {
                                Picker("目标设备", selection: Binding(
                                    get: { coordinator.selectedTransferTargetPeerID ?? coordinator.connectedPeers.first?.deviceID ?? "" },
                                    set: { coordinator.selectedTransferTargetPeerID = $0 }
                                )) {
                                    ForEach(coordinator.connectedPeers) { peer in
                                        Text(peer.deviceName).tag(peer.deviceID)
                                    }
                                }
                                .frame(width: 170)
                            }
                            ConsolePillButton(
                                "同步剪贴板",
                                systemImage: "doc.on.clipboard",
                                compact: true,
                                isDisabled: coordinator.connectedPeers.isEmpty
                            ) {
                                coordinator.syncClipboardNow()
                            }

                            ConsolePillButton(
                                "选择文件发送…",
                                systemImage: "plus",
                                tone: .accent,
                                compact: true,
                                isDisabled: coordinator.connectedPeers.isEmpty
                            ) {
                                coordinator.pickAndSendFiles()
                            }
                        }
                    }

                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                isDropTargeted ? Color.accentColor : Color.primary.opacity(0.18),
                                style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                            )
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(isDropTargeted ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.025))
                            )
                        VStack(spacing: 6) {
                            ZStack {
                                Circle()
                                    .fill((isDropTargeted ? Color.accentColor : Color.secondary).opacity(0.14))
                                    .frame(width: 34, height: 34)
                                Image(systemName: "tray.and.arrow.up.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                            }
                            Text("将文件或文件夹拖入此处，或直接拖向桌面任意已连设备的屏幕边缘")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                    }
                    .frame(height: 92)
                    .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted) { providers in
                        handleSwiftUIDrop(providers: providers)
                    }

                    if !coordinator.transferRecords.isEmpty {
                        HStack {
                            Text("传输记录")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            ConsolePillButton("清空已完成", compact: true) {
                                coordinator.clearCompletedTransfers()
                            }
                        }

                        VStack(spacing: 7) {
                            ForEach(coordinator.transferRecords.prefix(12)) { record in
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 8) {
                                        Image(systemName: record.direction == .sending ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                            .font(.system(size: 13.5))
                                            .foregroundStyle(record.direction == .sending ? .blue : .green)
                                        Text(record.title)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(byteCountString(record.completedBytes)) / \(byteCountString(record.totalBytes))")
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    switch record.status {
                                    case .inProgress:
                                        ProgressView(value: record.fractionCompleted)
                                    case .completed:
                                        Text("传输完成（已写入剪贴板并完成 SHA-256 校验）")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.green)
                                    case .failed(let reason):
                                        Text("失败：\(reason)")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.red)
                                    }
                                }
                                .padding(10)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.5)
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 分页 4：本机信息与已信任设备

    private var securityAndTrustTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    ConsoleSectionHeader(
                        symbol: "desktopcomputer",
                        tint: .blue,
                        title: "本机网络节点信息",
                        subtitle: "供同一局域网设备发现或手动直连输入"
                    ) {
                        if let firstIP = coordinator.localIPAddresses.first {
                            ConsolePillButton(
                                didCopyLocalIP ? "已复制 IP" : "复制地址",
                                systemImage: didCopyLocalIP ? "checkmark" : "doc.on.doc",
                                compact: true
                            ) {
                                let portSuffix = coordinator.listeningPort.map { ":\($0)" } ?? ""
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("\(firstIP)\(portSuffix)", forType: .string)
                                didCopyLocalIP = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    didCopyLocalIP = false
                                }
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        infoMetricTile(
                            title: "本机名称",
                            value: coordinator.localDeviceName,
                            monospaced: false
                        )
                        infoMetricTile(
                            title: "TCP 监听端口",
                            value: coordinator.listeningPort.map(String.init) ?? "未启动",
                            monospaced: true
                        )
                        infoMetricTile(
                            title: "局域网 IPv4 地址",
                            value: coordinator.localIPAddresses.isEmpty ? "无活跃局域网" : coordinator.localIPAddresses.joined(separator: " · "),
                            monospaced: true
                        )
                    }
                }
            }

            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    ConsoleSectionHeader(
                        symbol: "doc.text.magnifyingglass",
                        tint: .blue,
                        title: "诊断日志与性能排查",
                        subtitle: "默认关闭 · 排查从机卡顿或断连时开启，每 60 秒记录轻量性能摘要，自动清理 24 小时前旧日志"
                    )

                    Toggle("启用诊断日志记录（不记录按键明文与剪贴板内容）", isOn: $coordinator.isDiagnosticLoggingEnabled)
                        .toggleStyle(.switch)
                        .font(.system(size: 12.5, weight: .medium))

                    HStack(spacing: 10) {
                        ConsolePillButton("导出诊断日志 (.zip)", systemImage: "square.and.arrow.up", tone: .accent, compact: true) {
                            coordinator.exportDiagnosticLogs()
                        }
                        ConsolePillButton("打开日志目录", systemImage: "folder", compact: true) {
                            coordinator.openLogsDirectoryInFinder()
                        }
                        Spacer()
                        Text(coordinator.isDiagnosticLoggingEnabled ? "记录中（每天自动清理）" : "已关闭（零后台开销）")
                            .font(.system(size: 11))
                            .foregroundStyle(coordinator.isDiagnosticLoggingEnabled ? .green : .secondary)
                    }
                }
            }

            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    ConsoleSectionHeader(
                        symbol: "checkmark.seal.fill",
                        tint: .green,
                        title: "已信任设备列表",
                        subtitle: "Curve25519 + Ed25519 双向公钥指纹锁定 · 下次发现免确认自动直连"
                    )

                    if coordinator.trustedPeers.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "shield.lefthalf.filled")
                                .foregroundStyle(.secondary)
                            Text("暂无已信任设备。首次配对通过 6 位安全确认码后会自动保存公钥指纹。")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    } else {
                        VStack(spacing: 7) {
                            ForEach(coordinator.trustedPeers) { peer in
                                HStack(spacing: 10) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.green.opacity(0.14))
                                        Image(systemName: "key.fill")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(.green)
                                    }
                                    .frame(width: 28, height: 28)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.deviceName)
                                            .font(.system(size: 12.5, weight: .semibold))
                                        Text("指纹 ID: \(peer.deviceID.prefix(12))…")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    ConsolePillButton("取消信任", tone: .dangerSubtle, compact: true) {
                                        coordinator.removeTrustedPeer(peer)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private func infoMetricTile(title: String, value: String, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .system(size: 13, weight: .semibold, design: .monospaced) : .system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    // MARK: - 状态指示

    private var isSessionConnecting: Bool {
        if case .connecting = coordinator.sessionState { return true }
        return false
    }

    private var statusColor: Color {
        switch coordinator.kvmRole {
        case .controllingPeer:
            return .blue
        case .controlledByPeer:
            return .purple
        case .idle:
            if !coordinator.connectedPeers.isEmpty {
                return .green
            }
            switch coordinator.sessionState {
            case .connected: return .green
            case .connecting, .awaitingPairing: return .orange
            case .error: return .red
            case .idle: return .secondary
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
        let baseCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let stagingDir = baseCache
            .appendingPathComponent("MagicKVM/OutgoingStaging", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        let lock = NSLock()
        var urls: [URL] = []
        var usedStaging = false
        let group = DispatchGroup()
        var handledAny = false

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handledAny = true
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let rawURL: URL?
                    if let data = item as? Data, let u = URL(dataRepresentation: data, relativeTo: nil), u.isFileURL {
                        rawURL = u
                    } else if let u = item as? URL, u.isFileURL {
                        rawURL = u
                    } else {
                        rawURL = nil
                    }

                    guard let fileURL = rawURL else {
                        group.leave()
                        return
                    }

                    if FileTransferEngine.needsImmediateStaging(url: fileURL) {
                        let staged = FileTransferEngine.stageTransientURLIfNeeded(fileURL, into: stagingDir)
                        if staged != fileURL {
                            lock.lock()
                            usedStaging = true
                            urls.append(staged)
                            lock.unlock()
                            group.leave()
                            return
                        }
                        if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
                            provider.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { tempURL, _ in
                                defer { group.leave() }
                                if let tempURL {
                                    let copied = Self.copyRepresentation(tempURL, preferredName: fileURL.lastPathComponent, into: stagingDir)
                                    lock.lock()
                                    if let copied {
                                        usedStaging = true
                                        urls.append(copied)
                                    } else {
                                        urls.append(fileURL)
                                    }
                                    lock.unlock()
                                } else {
                                    lock.lock()
                                    urls.append(fileURL)
                                    lock.unlock()
                                }
                            }
                            return
                        }
                    }

                    lock.lock()
                    urls.append(fileURL)
                    lock.unlock()
                    group.leave()
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier) {
                handledAny = true
                group.enter()
                let suggested = provider.suggestedName
                provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { tempURL, _ in
                    defer { group.leave() }
                    guard let tempURL else { return }
                    let name = suggested?.isEmpty == false ? suggested! : tempURL.lastPathComponent
                    if let copied = Self.copyRepresentation(tempURL, preferredName: name, into: stagingDir) {
                        lock.lock()
                        usedStaging = true
                        urls.append(copied)
                        lock.unlock()
                    }
                }
            }
        }

        group.notify(queue: .main) {
            let cleanup = usedStaging ? stagingDir : nil
            if !urls.isEmpty {
                coordinator.sendDroppedFiles(urls, cleanupDirectory: cleanup)
            } else if usedStaging {
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }
        return handledAny
    }

    private static func copyRepresentation(_ src: URL, preferredName: String, into stagingDir: URL) -> URL? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let safeName = (preferredName as NSString).lastPathComponent
            let baseName = safeName.isEmpty ? "dropped-file" : safeName
            let target = FileTransferEngine.uniqueDestinationURL(in: stagingDir, preferredName: baseName)
            try fm.copyItem(at: src, to: target)
            return target
        } catch {
            return nil
        }
    }
}
