import MagicKVMCore
import SwiftUI
import UniformTypeIdentifiers

private enum DeskflowSubTab: String, CaseIterable {
    case computers = "显示器拓扑"
    case hotkeys = "热键配置"
    case advanced = "协同高级"

    var symbolName: String {
        switch self {
        case .computers: return "display.2"
        case .hotkeys: return "command"
        case .advanced: return "slider.horizontal.3"
        }
    }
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

/// 现代多设备 5×3 空间拓扑舞台、热键配置与高级协同面板
public struct DeskflowGridView: View {
    @ObservedObject var coordinator: AppCoordinator

    @State private var subTab: DeskflowSubTab = .computers
    @State private var targetedCellKey: String?
    @State private var hoveredCellKey: String?
    @State private var isTrashTargeted: Bool = false
    @State private var isHoveringNewMonitor: Bool = false
    @State private var editingDraft: NodeEditDraft?
    @State private var quickManualHost: String = ""
    @State private var quickManualPort: String = String(NetworkManager.defaultPort)

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(spacing: 14) {
            topSubTabBar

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

    // MARK: - 整合式子分页与快捷拓扑操控栏

    private var topSubTabBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                ForEach(DeskflowSubTab.allCases, id: \.self) { tab in
                    let isSelected = (subTab == tab)
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            subTab = tab
                        }
                    } label: {
                        HStack(spacing: 5.5) {
                            Image(systemName: tab.symbolName)
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(tab.rawValue)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        }
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(
                            isSelected ? Color.primary.opacity(0.11) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                .strokeBorder(isSelected ? Color.primary.opacity(0.14) : Color.clear, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3.5)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )

            Spacer()

            if subTab == .computers {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(coordinator.connectedPeers.isEmpty ? Color.secondary.opacity(0.6) : Color.green)
                            .frame(width: 6.5, height: 6.5)
                        Text("在线 \(coordinator.connectedPeers.count) 台")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.045), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))

                    ConsolePillButton("重置网格", systemImage: "arrow.counterclockwise", compact: true) {
                        coordinator.resetGridLayout()
                    }

                    ConsolePillButton("自动对齐", systemImage: "sparkles", compact: true) {
                        coordinator.restoreDefaultGridLayout()
                    }
                }
            }
        }
    }

    // MARK: - 1. 显示器空间拓扑舞台（5×3 矩阵）

    private var computersConfigSection: some View {
        VStack(spacing: 12) {
            VStack(spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    trashDropBox

                    Spacer()

                    VStack(spacing: 3) {
                        Text("拖动显示器排布多机桌面空间方位")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.94))
                        Text("鼠标划过相邻边缘即可无感穿梭 · 双击空格位或从下方拖入局域网设备")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .multilineTextAlignment(.center)

                    Spacer()

                    newMonitorDragSource
                }

                // 5 列 × 3 行独立圆角槽位矩阵（取代生硬表格黑框）
                VStack(spacing: 6) {
                    ForEach(0..<LayoutGridConfiguration.rows, id: \.self) { row in
                        HStack(spacing: 6) {
                            ForEach(0..<LayoutGridConfiguration.columns, id: \.self) { col in
                                gridCell(col: col, row: row)
                            }
                        }
                    }
                }
                .padding(8)
                .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.7)
                )
            }
            .padding(14)
            .background(
                LinearGradient(
                    colors: [
                        Color(red: 0.115, green: 0.128, blue: 0.165),
                        Color(red: 0.086, green: 0.095, blue: 0.124)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.16), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
            )

            lanDiscoveryStrip
        }
    }

    private var trashDropBox: some View {
        VStack(spacing: 4) {
            Image(systemName: isTrashTargeted ? "trash.fill" : "trash")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isTrashTargeted ? .red : .white.opacity(0.68))
            Text("拖此移除")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isTrashTargeted ? .red.opacity(0.95) : .white.opacity(0.55))
        }
        .frame(width: 74, height: 54)
        .background(
            isTrashTargeted ? Color.red.opacity(0.20) : Color.white.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isTrashTargeted ? Color.red.opacity(0.75) : Color.white.opacity(0.12),
                    lineWidth: isTrashTargeted ? 1.2 : 0.7
                )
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
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    StudioDisplayIllustration(
                        platform: .macos,
                        seed: 3,
                        isOnline: true,
                        isLocal: false,
                        width: 32
                    )
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor, Color.white)
                        .offset(x: 4, y: -3)
                }
                Text("新增屏幕")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
            }
            .frame(width: 74, height: 54)
            .background(
                Color.white.opacity(isHoveringNewMonitor ? 0.11 : 0.05),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(isHoveringNewMonitor ? 0.28 : 0.13),
                        lineWidth: 0.7
                    )
            )
        }
        .buttonStyle(.plain)
        .help("拖动到下方网格格位中，或点击直接新增一台设备")
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.13)) {
                isHoveringNewMonitor = hovering
            }
        }
        .onDrag {
            NSItemProvider(object: "new-monitor" as NSString)
        }
    }

    @ViewBuilder
    private func gridCell(col: Int, row: Int) -> some View {
        let key = "\(col)-\(row)"
        let node = coordinator.layoutGrid.node(atCol: col, row: row)
        let isTargeted = targetedCellKey == key
        let isHovered = hoveredCellKey == key
        let isLocal = node?.id == LayoutGridConfiguration.localNodeID
        let isOnline = node.map { coordinator.isNodeConnected($0) } ?? false

        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(cellBackground(hasNode: node != nil, isLocal: isLocal, isOnline: isOnline, isTargeted: isTargeted, isHovered: isHovered))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            cellBorderColor(hasNode: node != nil, isLocal: isLocal, isOnline: isOnline, isTargeted: isTargeted, isHovered: isHovered),
                            lineWidth: isTargeted ? 1.5 : (node != nil ? 0.9 : 0.6)
                        )
                )

            if let node {
                gridNodeTile(node, isHovered: isHovered)
                    .onDrag {
                        NSItemProvider(object: "grid-node:\(node.id)" as NSString)
                    }
            } else {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(isTargeted ? 0.85 : (isHovered ? 0.35 : 0.08)))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 98)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.13)) {
                hoveredCellKey = inside ? key : (hoveredCellKey == key ? nil : hoveredCellKey)
            }
        }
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

    private func cellBackground(hasNode: Bool, isLocal: Bool, isOnline: Bool, isTargeted: Bool, isHovered: Bool) -> Color {
        if isTargeted {
            return Color.accentColor.opacity(0.24)
        }
        if isLocal {
            return Color.accentColor.opacity(isHovered ? 0.16 : 0.11)
        }
        if hasNode && isOnline {
            return Color.green.opacity(isHovered ? 0.12 : 0.075)
        }
        if hasNode {
            return Color.white.opacity(isHovered ? 0.085 : 0.055)
        }
        return Color.white.opacity(isHovered ? 0.045 : 0.022)
    }

    private func cellBorderColor(hasNode: Bool, isLocal: Bool, isOnline: Bool, isTargeted: Bool, isHovered: Bool) -> Color {
        if isTargeted {
            return Color.accentColor
        }
        if isLocal {
            return Color.accentColor.opacity(isHovered ? 0.65 : 0.42)
        }
        if hasNode && isOnline {
            return Color.green.opacity(isHovered ? 0.55 : 0.34)
        }
        if hasNode {
            return Color.white.opacity(isHovered ? 0.28 : 0.14)
        }
        return Color.white.opacity(isHovered ? 0.14 : 0.055)
    }

    @ViewBuilder
    private func gridNodeTile(_ node: GridScreenNode, isHovered: Bool) -> some View {
        let isLocal = node.id == LayoutGridConfiguration.localNodeID
        let connected = coordinator.isNodeConnected(node)

        VStack(spacing: 5) {
            ZStack(alignment: .topTrailing) {
                StudioDisplayIllustration(
                    platform: node.platform,
                    seed: abs(node.id.hashValue),
                    isOnline: connected,
                    isLocal: isLocal,
                    width: 52
                )
                Circle()
                    .fill(connected ? Color.green : Color(white: 0.45))
                    .frame(width: 8.5, height: 8.5)
                    .overlay(Circle().stroke(Color(red: 0.09, green: 0.10, blue: 0.13), lineWidth: 1.5))
                    .offset(x: 4, y: -3)
            }

            Text(node.displayName)
                .font(.system(size: 11.5, weight: isLocal ? .semibold : .medium))
                .foregroundStyle(.white.opacity(0.94))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 6)

            if isLocal {
                Text("本机主控")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.75), in: Capsule())
            } else if connected {
                if isHovered {
                    Button {
                        coordinator.disconnectPeer(id: node.id)
                    } label: {
                        Text("断开连接")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.52, blue: 0.48))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.red.opacity(0.22), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 5, height: 5)
                        Text("在线 · \(node.platform.displayName)")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.78))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.18), in: Capsule())
                }
            } else {
                Button {
                    coordinator.connectGridNode(node)
                } label: {
                    HStack(spacing: 3) {
                        Text(node.platform.displayName)
                            .foregroundStyle(.white.opacity(0.55))
                        Text("·")
                            .foregroundStyle(.white.opacity(0.35))
                        Text("点击连接")
                            .fontWeight(.semibold)
                            .foregroundStyle(Color(red: 0.42, green: 0.78, blue: 1.0))
                    }
                    .font(.system(size: 9.5))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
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

    // MARK: - 局域网发现与手动 IP 直连坞

    private var lanDiscoveryStrip: some View {
        ConsoleGlassCard(cornerRadius: 14, padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    ConsoleSectionHeader(
                        symbol: "dot.radiowaves.left.and.right",
                        tint: .blue,
                        title: "局域网发现设备",
                        subtitle: "点击即可快速配对接入，或直接拖入上方任意空间格位"
                    )
                    Spacer()
                    if !coordinator.discoveredPeers.isEmpty {
                        Text("发现 \(coordinator.discoveredPeers.count) 台")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(0.05), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                    }
                }

                if coordinator.discoveredPeers.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Text("暂未扫描到其他在线 MagicKVM 设备，请确认同一局域网并放行端口，或使用下方手动 IP 直连。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                } else {
                    let columns = [GridItem(.adaptive(minimum: 230, maximum: 340), spacing: 9)]
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 9) {
                        ForEach(coordinator.discoveredPeers) { peer in
                            let pid = peer.deviceID ?? peer.id
                            let isConn = coordinator.connectedPeers.contains { $0.deviceID == pid }
                            DiscoveredPeerDeckChip(peer: peer, isConnected: isConn) {
                                coordinator.connect(to: peer)
                            }
                            .onDrag {
                                NSItemProvider(object: "discovered-peer:\(peer.id)" as NSString)
                            }
                        }
                    }
                }

                Divider()
                    .opacity(0.45)

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "network")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text("手动 IP 直连")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 6) {
                        TextField("对方局域网 IP（如 192.168.1.25）", text: $quickManualHost)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(width: 240)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
                            )

                        Text(":")
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)

                        TextField("端口", text: $quickManualPort)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(width: 72)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
                            )
                    }

                    let hostEmpty = quickManualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ConsolePillButton(
                        "连接设备",
                        systemImage: "bolt.horizontal.fill",
                        tone: hostEmpty ? .subtle : .accent,
                        compact: true,
                        isDisabled: hostEmpty
                    ) {
                        coordinator.connectManual(host: quickManualHost, portString: quickManualPort)
                    }

                    Spacer()
                }
            }
        }
    }

    // MARK: - 2. 热键配置

    private var hotkeysSection: some View {
        VStack(spacing: 12) {
            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 14) {
                    ConsoleSectionHeader(
                        symbol: "command.square.fill",
                        tint: .purple,
                        title: "全局热键与截屏触发",
                        subtitle: "在主机与受控从机上均保持一致的快捷键行为"
                    )

                    Divider().opacity(0.45)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("紧急切回本机控制")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("在任意被控屏上按下即可立刻中断跨屏并返回本机桌面")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            ConsoleKeycap(text: "⌃ Control")
                            ConsoleKeycap(text: "⌥ Option")
                            ConsoleKeycap(text: "Esc")
                        }
                    }

                    Divider().opacity(0.45)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("默认区域截图标注热键")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("默认启用 ⌃⌥A，亦可下方追加备用触发快捷键")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ConsoleKeycap(text: "⌃⌥A")
                    }

                    ConsoleToggleRow(
                        "同时启用 ⌘ + ⇧ + A 触发截图",
                        subtitle: "适合习惯 macOS 原生截图组合键的用户",
                        isOn: $coordinator.isCmdShiftAScreenshotEnabled
                    )

                    ConsoleToggleRow(
                        "同时启用 F1 一键快速截图",
                        subtitle: "主机与受控从机按下 F1 均可直接在当前鼠标所在设备截图",
                        isOn: $coordinator.isF1ScreenshotEnabled
                    )
                }
            }

            ConsoleGlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    ConsoleSectionHeader(
                        symbol: "keyboard",
                        tint: .blue,
                        title: "截图标注画布操作速查"
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        hotkeyGuideRow("方向键 ↑↓←→", "1px 微调选区位置（Shift 步进 10px，Option 调整选区尺寸）")
                        hotkeyGuideRow("Shift 拖拽 / 滚轮", "Shift 画严格水平/垂直/45° 直线与正方形；输入文字时滚轮实时调节字号")
                        hotkeyGuideRow("C / 右键", "C 复制像素 #RRGGBB 色值；右键退出当前工具或取消截图")
                        hotkeyGuideRow("T 或 F3 / ⌘Enter", "T 置顶贴图（贴图上滚轮缩放 25%–300%）；⌘Enter 直享截图到对端桌面")
                    }
                }
            }
        }
    }

    private func hotkeyGuideRow(_ key: String, _ desc: String) -> some View {
        HStack(spacing: 10) {
            ConsoleKeycap(text: key)
                .frame(width: 120, alignment: .leading)
            Text(desc)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    // MARK: - 3. 协同高级设置

    private var advancedSection: some View {
        ConsoleGlassCard {
            VStack(alignment: .leading, spacing: 14) {
                ConsoleSectionHeader(
                    symbol: "slider.horizontal.3",
                    tint: .teal,
                    title: "跨屏协同与系统行为",
                    subtitle: "调优多机切换灵敏度、剪贴板互通与按键智能映射"
                )

                Divider().opacity(0.45)

                ConsoleToggleRow(
                    "自动同步剪贴板（文本 / 高清截图 / 文件）",
                    subtitle: "复制或切换屏幕时自动同步最新剪贴板内容，内置 SHA-256 防回环",
                    isOn: $coordinator.isClipboardSyncEnabled
                )
                ConsoleToggleRow(
                    "Mac ↔ Windows 自动互映 ⌘ Command 与 Ctrl 快捷键",
                    subtitle: "跨平台操控时保持熟悉的复制/粘贴/撤销肌肉记忆",
                    isOn: $coordinator.isSmartModifierMappingEnabled
                )
                ConsoleToggleRow(
                    "断线后自动重连",
                    subtitle: "网络波动恢复或对端设备重新唤醒上线时按退避策略自动拉回",
                    isOn: $coordinator.isAutoReconnectEnabled
                )

                Divider().opacity(0.45)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("屏幕边缘穿越灵敏容差")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Text("\(String(format: "%.1f", coordinator.edgeTolerance)) pt")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $coordinator.edgeTolerance, in: 0.5...8.0, step: 0.5)
                    Text("数值越大越容易跨越屏幕边缘；若担心误触邻近屏幕，建议设置为 1.0–1.5 pt。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Divider().opacity(0.45)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("双机快捷方位预设")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("单对端直连未自定义网格时的默认跨出方位")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $coordinator.edgeTowardsPeer) {
                        ForEach(ScreenEdge.allCases, id: \.self) { edge in
                            Text(edge.displayName).tag(edge)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                }
            }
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

private struct DiscoveredPeerDeckChip: View {
    let peer: DiscoveredPeer
    let isConnected: Bool
    let onConnect: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill((isConnected ? Color.green : Color.accentColor).opacity(0.14))
                Image(systemName: peer.platform == .windows ? "pc" : "desktopcomputer")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(isConnected ? .green : Color.accentColor)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(peer.deviceName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(peer.platform.displayName)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isConnected {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 5.5, height: 5.5)
                    Text("已连接")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.green)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.green.opacity(0.12), in: Capsule())
                .fixedSize()
            } else {
                ConsolePillButton("连入", tone: .accent, compact: true, action: onConnect)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.primary.opacity(isHovering ? 0.08 : 0.045),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    (isConnected ? Color.green : Color.primary).opacity(isHovering ? 0.25 : 0.10),
                    lineWidth: 0.6
                )
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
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
