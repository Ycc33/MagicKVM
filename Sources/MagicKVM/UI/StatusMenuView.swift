import MagicKVMCore
import SwiftUI

public struct StatusMenuView: View {
    @ObservedObject var coordinator: AppCoordinator
    let onOpenMainWindow: () -> Void
    let onQuit: () -> Void

    public init(
        coordinator: AppCoordinator,
        onOpenMainWindow: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        self.onOpenMainWindow = onOpenMainWindow
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(nsImage: StatusBarIconRenderer.image(state: coordinator.sessionState, role: coordinator.kvmRole))
                Text("MagicKVM")
                    .font(.headline)
                Spacer()
                Text(connectionLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            if !coordinator.hasAccessibilityPermission {
                Button("授权辅助功能权限…") {
                    coordinator.requestAccessibilityPermission()
                }
                .buttonStyle(.borderedProminent)
            }

            HStack {
                Button("区域截图 (⌃⌥A)") {
                    coordinator.beginScreenshotCapture(excludeAppWindows: true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if coordinator.pinnedScreenshotCount > 0 {
                    Button("关闭贴图 (\(coordinator.pinnedScreenshotCount))") {
                        coordinator.closeAllPinnedScreenshots()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if coordinator.kvmRole != .idle {
                Button("切回本机控制 (⌃⌥Esc)") {
                    coordinator.forceReturnLocalControl()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }

            if !coordinator.connectedPeers.isEmpty {
                Text("已连接 \(coordinator.connectedPeers.count) 台设备：\(coordinator.connectedPeers.map(\.deviceName).joined(separator: "、"))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                HStack {
                    Button("发送文件…") {
                        coordinator.pickAndSendFiles()
                    }
                    Button("同步剪贴板") {
                        coordinator.syncClipboardNow()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("全部断开连接") {
                    coordinator.disconnect()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if !coordinator.discoveredPeers.isEmpty {
                Text("局域网发现的设备")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(coordinator.discoveredPeers) { peer in
                    HStack {
                        Text(peer.deviceName)
                            .lineLimit(1)
                        Spacer()
                        Button("连接") {
                            coordinator.connect(to: peer)
                        }
                        .controlSize(.small)
                    }
                }
            } else {
                Text("正在等待局域网设备连接…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack {
                Button("打开主控制台") {
                    onOpenMainWindow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Spacer()

                Button("退出") {
                    onQuit()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private var connectionLabel: String {
        switch coordinator.sessionState {
        case .idle: return "未连接"
        case .connecting: return "连接中"
        case .awaitingPairing: return "待配对"
        case .connected: return "已连接"
        case .error: return "异常"
        }
    }
}
