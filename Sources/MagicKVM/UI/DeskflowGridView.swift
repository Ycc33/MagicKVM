import MagicKVMCore
import SwiftUI
import UniformTypeIdentifiers

private enum DeskflowSubTab: String, CaseIterable {
    case computers = "计算机"
    case hotkeys = "热键"
    case advanced = "高级"
}

private struct NodeEditDraft: Identifiable {
    let id = UUID()
    let existingNodeID: String?
    let col: Int
    let row: Int
    var displayName: String
    var platform: PeerPlatform
    var manualHost: String
    var manualPort: String
}

/// 仿 Deskflow 服务器配置风格的多设备 5×3 网格拓扑、热键与高级设置面板
public struct DeskflowGridView: View {
    @ObservedObject var coordinator: AppCoordinator

    @State private var subTab: DeskflowSubTab = .computers
    @State private var targetedCellKey: String?
    @State private var isTrashTargeted: Bool = false
    @State private var editingDraft: NodeEditDraft?
    @State private var quickManualHost: String = ""
    @State private var quickManualPort: String = String(NetworkManager.defaultPort)

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(spacing: 14) {
            Picker("", selection: $subTab) {
                ForEach(DeskflowSubTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 240)

            switch subTab {
            case .computers:
                computersConfigSection
            case .hotkeys:
                hotkeysSection
            case .advanced:
                advancedSection
            }
        }
        .sheet(item: $editingDraft) { draft in
            nodeEditorSheet(draft: draft)
        }
    }

    // MARK: - 1. 计算机（5×3 Deskflow 网格布局器）

    private var computersConfigSection: some View {
        VStack(spacing: 12) {
            // 主布局画布框（仿图 2 深色容器）
            VStack(spacing: 12) {
                // 顶栏：左侧垃圾桶拖放框 | 中央说明文字 | 右侧新显示器拖放源
                HStack(alignment: .center) {
                    trashDropBox
                    Spacer()
                    VStack(spacing: 4) {
                        Text("通过将计算机显示器拖动到所需位置来配置布局。")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.92))
                        Text("双击任意格位或直接拖入下方局域网设备，支持 Mac ↔ Mac ↔ Windows 多机连穿")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Spacer()
                    newMonitorDragSource
                }

                // 5 列 × 3 行深色网格画布
                VStack(spacing: 0) {
                    ForEach(0..<LayoutGridConfiguration.rows, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(0..<LayoutGridConfiguration.columns, id: \.self) { col in
                                gridCell(col: col, row: row)
                            }
                        }
                    }
                }
                .background(Color(red: 0.082, green: 0.082, blue: 0.090))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )

                // 底栏：重置 / 恢复默认值
                HStack {
                    Button("重置") {
                        coordinator.resetGridLayout()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("恢复默认值") {
                        coordinator.restoreDefaultGridLayout()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Text("在线已连接：\(coordinator.connectedPeers.count) 台")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.68))
                }
            }
            .padding(14)
            .background(Color(red: 0.145, green: 0.145, blue: 0.157), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
            )

            // 局域网发现与快捷手动 IP 连接条
            lanDiscoveryStrip
        }
    }

    private var trashDropBox: some View {
        VStack(spacing: 4) {
            Image(systemName: "trash")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(isTrashTargeted ? .red : .white.opacity(0.75))
            Text("拖至此移除")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.55))
        }
        .frame(width: 68, height: 64)
        .background(isTrashTargeted ? Color.red.opacity(0.22) : Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isTrashTargeted ? Color.red : Color.white.opacity(0.18), lineWidth: 1)
        )
        .onDrop(of: [UTType.text.identifier], isTargeted: $isTrashTargeted) { providers in
            handleDropToTrash(providers: providers)
        }
    }

    private var newMonitorDragSource: some View {
        Button {
            if let free = firstFreeGridSlot() {
                editingDraft = NodeEditDraft(
                    existingNodeID: nil,
                    col: free.0,
                    row: free.1,
                    displayName: "",
                    platform: .macos,
                    manualHost: "",
                    manualPort: String(NetworkManager.defaultPort)
                )
            }
        } label: {
            VStack(spacing: 4) {
                DeskflowMonitorIcon(seed: 3, isOnline: false, isLocal: false, size: 36)
                Text("新增屏幕")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.70))
            }
            .frame(width: 68, height: 64)
            .background(Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("拖动到下方网格格位中，或点击直接新增一台设备")
        .onDrag {
            NSItemProvider(object: "new-monitor" as NSString)
        }
    }

    @ViewBuilder
    private func gridCell(col: Int, row: Int) -> some View {
        let key = "\(col)-\(row)"
        let node = coordinator.layoutGrid.node(atCol: col, row: row)
        let isTargeted = targetedCellKey == key

        ZStack {
            Rectangle()
                .fill(isTargeted ? Color.accentColor.opacity(0.22) : Color.clear)
                .overlay(
                    Rectangle()
                        .stroke(
                            isTargeted ? Color.accentColor : Color.white.opacity(0.08),
                            lineWidth: isTargeted ? 1.5 : 0.75
                        )
                )

            if let node {
                gridNodeTile(node)
                    .onDrag {
                        NSItemProvider(object: "grid-node:\(node.id)" as NSString)
                    }
            } else {
                Text("")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 110)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if let node {
                if node.id != LayoutGridConfiguration.localNodeID {
                    editingDraft = NodeEditDraft(
                        existingNodeID: node.id,
                        col: node.col,
                        row: node.row,
                        displayName: node.displayName,
                        platform: node.platform,
                        manualHost: node.manualHost ?? "",
                        manualPort: String(node.manualPort ?? NetworkManager.defaultPort)
                    )
                }
            } else {
                editingDraft = NodeEditDraft(
                    existingNodeID: nil,
                    col: col,
                    row: row,
                    displayName: "",
                    platform: .macos,
                    manualHost: "",
                    manualPort: String(NetworkManager.defaultPort)
                )
            }
        }
        .onDrop(of: [UTType.text.identifier], isTargeted: Binding(
            get: { targetedCellKey == key },
            set: { inside in targetedCellKey = inside ? key : (targetedCellKey == key ? nil : targetedCellKey) }
        )) { providers in
            handleDropToCell(providers: providers, col: col, row: row)
        }
    }

    @ViewBuilder
    private func gridNodeTile(_ node: GridScreenNode) -> some View {
        let isLocal = node.id == LayoutGridConfiguration.localNodeID
        let connected = coordinator.isNodeConnected(node)

        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                DeskflowMonitorIcon(
                    seed: abs(node.id.hashValue),
                    isOnline: connected,
                    isLocal: isLocal,
                    size: 56
                )
                Circle()
                    .fill(connected ? Color.green : Color.gray.opacity(0.6))
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1))
                    .offset(x: 4, y: -2)
            }

            Text(node.displayName)
                .font(.system(size: 11, weight: isLocal ? .semibold : .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 6)

            if isLocal {
                Text("本机")
                    .font(.system(size: 9))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.32), in: Capsule())
                    .foregroundStyle(.white)
            } else {
                HStack(spacing: 4) {
                    Text(node.platform.displayName)
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.55))
                    if connected {
                        Button("断开") {
                            coordinator.disconnectPeer(id: node.id)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.orange)
                    } else {
                        Button("连接") {
                            coordinator.connectGridNode(node)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color(red: 0.35, green: 0.72, blue: 1.0))
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            if !isLocal {
                Button(connected ? "断开此设备" : "连接此设备") {
                    if connected {
                        coordinator.disconnectPeer(id: node.id)
                    } else {
                        coordinator.connectGridNode(node)
                    }
                }
                Button("编辑名称 / IP…") {
                    editingDraft = NodeEditDraft(
                        existingNodeID: node.id,
                        col: node.col,
                        row: node.row,
                        displayName: node.displayName,
                        platform: node.platform,
                        manualHost: node.manualHost ?? "",
                        manualPort: String(node.manualPort ?? NetworkManager.defaultPort)
                    )
                }
                Divider()
                Button("从网格移除", role: .destructive) {
                    coordinator.removeGridNode(id: node.id)
                }
            }
        }
    }

    private var lanDiscoveryStrip: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("局域网发现的设备（可点击直接连入，或拖至上方网格任意位置）", systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                if coordinator.discoveredPeers.isEmpty {
                    Text("暂未扫描到其他开机中的 MagicKVM 设备，请确认同一局域网并已放行端口；也可用下方 IP 直连。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(coordinator.discoveredPeers) { peer in
                                let pid = peer.deviceID ?? peer.id
                                let isConn = coordinator.connectedPeers.contains { $0.deviceID == pid }
                                HStack(spacing: 8) {
                                    Image(systemName: peer.platform == .windows ? "pc" : "desktopcomputer")
                                        .foregroundStyle(isConn ? .green : .blue)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(peer.deviceName)
                                            .font(.caption.weight(.medium))
                                        Text(peer.platform.displayName)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                    if isConn {
                                        Text("已连接")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.green)
                                    } else {
                                        Button("连接") {
                                            coordinator.connect(to: peer)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.mini)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                                .onDrag {
                                    NSItemProvider(object: "discovered-peer:\(peer.id)" as NSString)
                                }
                            }
                        }
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    Text("手动 IP 直连")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("对方局域网 IP（如 192.168.1.25）", text: $quickManualHost)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260)
                    TextField("端口", text: $quickManualPort)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                    Button("连接设备") {
                        coordinator.connectManual(host: quickManualHost, portString: quickManualPort)
                    }
                    .buttonStyle(.bordered)
                    .disabled(quickManualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                }
            }
            .padding(4)
        }
    }

    // MARK: - 2. 热键

    private var hotkeysSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                Text("快捷键与截屏触发配置")
                    .font(.headline)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("紧急切回本机控制")
                            .font(.subheadline.weight(.medium))
                        Text("在任意被控屏上按下即可立刻中断控制并返回本机桌面")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("⌃ Control + ⌥ Option + Esc")
                        .font(.system(.caption, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全局区域截图热键")
                            .font(.subheadline.weight(.medium))
                        Text("默认启用 ⌃ Control + ⌥ Option + A，可按习惯追加备用快捷方式")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("⌃⌥A")
                        .font(.system(.caption, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                }

                Toggle("同时启用 ⌘ + ⇧ + A 触发截图", isOn: $coordinator.isCmdShiftAScreenshotEnabled)
                Toggle("同时启用 F1 一键快速截图", isOn: $coordinator.isF1ScreenshotEnabled)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("截图窗口内部按键说明")
                        .font(.subheadline.weight(.medium))
                    Text("• 方向键 ↑↓←→：1px 微调选区位置（Shift 10px，Option 调整尺寸）")
                    Text("• C：复制指针所在像素 #RRGGBB 色值   • 右键：退出当前工具 / 取消截图")
                    Text("• T 或 F3：将选区贴在桌面置顶显示   • ⌘Enter：直接共享截图到对端桌面")
                    Text("• Enter / 双击选区：复制高清截图到剪贴板   • ⌘S：保存 PNG   • ⌘Z / ⌘⇧Z：撤销 / 重做")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 3. 高级

    private var advancedSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                Text("跨屏协同与系统行为设置")
                    .font(.headline)

                Toggle("自动同步剪贴板（文本 / 高清截图 / 复制的文件）", isOn: $coordinator.isClipboardSyncEnabled)
                Toggle("Mac ↔ Windows 自动互映 ⌘ Command 与 Ctrl 快捷键", isOn: $coordinator.isSmartModifierMappingEnabled)
                Toggle("断线后自动重连（网络恢复或设备上线时自动拉回）", isOn: $coordinator.isAutoReconnectEnabled)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("屏幕边缘穿越灵敏容差")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(String(format: "%.1f", coordinator.edgeTolerance)) pt")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $coordinator.edgeTolerance, in: 0.5...8.0, step: 0.5)
                    Text("数值越大越容易跨越屏幕边缘；若担心误触其他屏幕，可适当调小到 1.0–1.5 pt。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                HStack {
                    Text("仅双机兼容方位快捷切换：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $coordinator.edgeTowardsPeer) {
                        ForEach(ScreenEdge.allCases, id: \.self) { edge in
                            Text(edge.displayName).tag(edge)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 拖放与弹窗编辑

    private func firstFreeGridSlot() -> (Int, Int)? {
        for r in 0..<LayoutGridConfiguration.rows {
            for c in 0..<LayoutGridConfiguration.columns {
                if coordinator.layoutGrid.node(atCol: c, row: r) == nil {
                    return (c, r)
                }
            }
        }
        return nil
    }

    private func handleDropToCell(providers: [NSItemProvider], col: Int, row: Int) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.text.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.text.identifier, options: nil) { item, _ in
            let str: String?
            if let s = item as? String {
                str = s
            } else if let data = item as? Data {
                str = String(data: data, encoding: .utf8)
            } else if let ns = item as? NSString {
                str = ns as String
            } else {
                str = nil
            }
            guard let payload = str else { return }
            Task { @MainActor in
                if payload == "new-monitor" {
                    editingDraft = NodeEditDraft(
                        existingNodeID: nil,
                        col: col,
                        row: row,
                        displayName: "",
                        platform: .macos,
                        manualHost: "",
                        manualPort: String(NetworkManager.defaultPort)
                    )
                } else if payload.hasPrefix("grid-node:") {
                    let id = String(payload.dropFirst("grid-node:".count))
                    coordinator.moveGridNode(id: id, toCol: col, row: row)
                } else if payload.hasPrefix("discovered-peer:") {
                    let pid = String(payload.dropFirst("discovered-peer:".count))
                    if let peer = coordinator.discoveredPeers.first(where: { $0.id == pid }) {
                        coordinator.placeDiscoveredPeer(peer, atCol: col, row: row)
                    }
                }
            }
        }
        return true
    }

    private func handleDropToTrash(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.text.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.text.identifier, options: nil) { item, _ in
            let str: String?
            if let s = item as? String {
                str = s
            } else if let data = item as? Data {
                str = String(data: data, encoding: .utf8)
            } else if let ns = item as? NSString {
                str = ns as String
            } else {
                str = nil
            }
            guard let payload = str, payload.hasPrefix("grid-node:") else { return }
            let id = String(payload.dropFirst("grid-node:".count))
            Task { @MainActor in
                coordinator.removeGridNode(id: id)
            }
        }
        return true
    }

    @ViewBuilder
    private func nodeEditorSheet(draft initialDraft: NodeEditDraft) -> some View {
        NodeEditorSheetView(
            coordinator: coordinator,
            draft: initialDraft,
            onDismiss: { editingDraft = nil }
        )
    }
}

private struct NodeEditorSheetView: View {
    @ObservedObject var coordinator: AppCoordinator
    @State var draft: NodeEditDraft
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(draft.existingNodeID == nil ? "在网格 (\(draft.col + 1), \(draft.row + 1)) 添加设备" : "编辑网格设备")
                .font(.headline)

            if !coordinator.discoveredPeers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("从局域网已发现设备快速绑定：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(coordinator.discoveredPeers) { peer in
                                Button(peer.deviceName) {
                                    coordinator.placeDiscoveredPeer(peer, atCol: draft.col, row: draft.row)
                                    coordinator.connect(to: peer)
                                    onDismiss()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
                Divider()
            }

            HStack {
                Text("显示名称")
                    .frame(width: 70, alignment: .leading)
                TextField("如 elejos-Mac-mini 或 win-cc", text: $draft.displayName)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Text("系统平台")
                    .frame(width: 70, alignment: .leading)
                Picker("", selection: $draft.platform) {
                    Text("macOS").tag(PeerPlatform.macos)
                    Text("Windows").tag(PeerPlatform.windows)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }

            HStack {
                Text("IP 地址")
                    .frame(width: 70, alignment: .leading)
                TextField("可选（如 192.168.1.25）", text: $draft.manualHost)
                    .textFieldStyle(.roundedBorder)
                TextField("端口", text: $draft.manualPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
            }

            HStack {
                if let eid = draft.existingNodeID, eid != LayoutGridConfiguration.localNodeID {
                    Button("移除", role: .destructive) {
                        coordinator.removeGridNode(id: eid)
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("取消") {
                    onDismiss()
                }
                .buttonStyle(.bordered)

                Button("保存") {
                    coordinator.addOrUpdateManualGridNode(
                        existingID: draft.existingNodeID,
                        displayName: draft.displayName,
                        platform: draft.platform,
                        host: draft.manualHost,
                        portString: draft.manualPort,
                        col: draft.col,
                        row: draft.row
                    )
                    onDismiss()
                }
                .buttonStyle(.bordered)

                Button("保存并连接") {
                    coordinator.addOrUpdateManualGridNode(
                        existingID: draft.existingNodeID,
                        displayName: draft.displayName,
                        platform: draft.platform,
                        host: draft.manualHost,
                        portString: draft.manualPort,
                        col: draft.col,
                        row: draft.row
                    )
                    let trimmedHost = draft.manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedHost.isEmpty {
                        coordinator.connectManual(host: trimmedHost, portString: draft.manualPort)
                    } else if let peer = coordinator.discoveredPeers.first(where: {
                        $0.deviceName.caseInsensitiveCompare(draft.displayName.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
                    }) {
                        coordinator.connect(to: peer)
                    }
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// 高颜值 Deskflow 风格彩色几何屏图标
private struct DeskflowMonitorIcon: View {
    let seed: Int
    let isOnline: Bool
    let isLocal: Bool
    let size: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(red: 0.16, green: 0.18, blue: 0.22))
                    .frame(width: size, height: size * 0.68)

                // 低多边形几何彩屏壁纸渐变
                LinearGradient(
                    colors: isLocal
                        ? [Color(red: 0.18, green: 0.72, blue: 0.85), Color(red: 0.28, green: 0.42, blue: 0.92)]
                        : (seed % 2 == 0
                            ? [Color(red: 0.36, green: 0.76, blue: 0.65), Color(red: 0.30, green: 0.48, blue: 0.84)]
                            : [Color(red: 0.48, green: 0.68, blue: 0.90), Color(red: 0.56, green: 0.42, blue: 0.86)]),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .frame(width: size - 6, height: size * 0.68 - 6)
                .clipShape(RoundedRectangle(cornerRadius: 2))
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(isOnline ? Color.white.opacity(0.45) : Color.clear, lineWidth: 1)
                )
            }

            Rectangle()
                .fill(Color(white: 0.78))
                .frame(width: size * 0.16, height: size * 0.10)
            RoundedRectangle(cornerRadius: 1)
                .fill(Color(white: 0.84))
                .frame(width: size * 0.42, height: max(3, size * 0.06))
        }
    }
}
