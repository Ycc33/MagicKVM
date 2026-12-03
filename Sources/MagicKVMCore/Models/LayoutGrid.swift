import Foundation

public extension ScreenEdge {
    /// 用于协议 v2 `exitEdgesMask` 的 4 向边缘位掩码
    var bitMask: UInt8 {
        switch self {
        case .left: return 1 << 0
        case .right: return 1 << 1
        case .top: return 1 << 2
        case .bottom: return 1 << 3
        }
    }

    /// 紧凑二进制协议编码值（0=left, 1=right, 2=top, 3=bottom）
    var u8Code: UInt8 {
        switch self {
        case .left: return 0
        case .right: return 1
        case .top: return 2
        case .bottom: return 3
        }
    }

    init?(u8Code: UInt8) {
        switch u8Code {
        case 0: self = .left
        case 1: self = .right
        case 2: self = .top
        case 3: self = .bottom
        default: return nil
        }
    }
}

/// 5×3 Deskflow 风格多设备屏幕拓扑中的单个显示器节点
public struct GridScreenNode: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var displayName: String
    public var platform: PeerPlatform
    public var col: Int
    public var row: Int
    public var manualHost: String?
    public var manualPort: UInt16?

    public init(
        id: String,
        displayName: String,
        platform: PeerPlatform,
        col: Int,
        row: Int,
        manualHost: String? = nil,
        manualPort: UInt16? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.platform = platform
        self.col = col
        self.row = row
        self.manualHost = manualHost
        self.manualPort = manualPort
    }
}

/// 5 列 × 3 行多设备屏幕拓扑布局配置
public struct LayoutGridConfiguration: Codable, Equatable, Sendable {
    public static let columns = 5
    public static let rows = 3
    public static let localNodeID = "local"

    public var nodes: [GridScreenNode]

    public init(nodes: [GridScreenNode]) {
        self.nodes = nodes
    }

    public static func defaultConfig(
        localName: String,
        localPlatform: PeerPlatform = .macos
    ) -> LayoutGridConfiguration {
        LayoutGridConfiguration(nodes: [
            GridScreenNode(
                id: localNodeID,
                displayName: localName.isEmpty ? "本机 Mac" : localName,
                platform: localPlatform,
                col: 2,
                row: 1
            )
        ])
    }

    public func node(atCol col: Int, row: Int) -> GridScreenNode? {
        nodes.first { $0.col == col && $0.row == row }
    }

    public func node(withID id: String) -> GridScreenNode? {
        nodes.first { $0.id == id }
    }

    /// 查找指定节点在某方向上的第一个可达邻居（沿该行/列依次向外探测，支持隔格对齐）
    public func neighbor(of nodeID: String, towards edge: ScreenEdge) -> GridScreenNode? {
        guard let origin = node(withID: nodeID) else { return nil }
        let (dc, dr): (Int, Int)
        switch edge {
        case .left: (dc, dr) = (-1, 0)
        case .right: (dc, dr) = (1, 0)
        case .top: (dc, dr) = (0, -1)
        case .bottom: (dc, dr) = (0, 1)
        }

        var c = origin.col + dc
        var r = origin.row + dr
        while c >= 0 && c < Self.columns && r >= 0 && r < Self.rows {
            if let hit = node(atCol: c, row: r) {
                return hit
            }
            c += dc
            r += dr
        }
        return nil
    }

    /// 计算某节点在当前在线集合下的四向可穿越出口掩码
    public func exitEdgesMask(for nodeID: String, activeIDs: Set<String>) -> UInt8 {
        var mask: UInt8 = 0
        for edge in ScreenEdge.allCases {
            if let nb = neighbor(of: nodeID, towards: edge),
               nb.id == Self.localNodeID || activeIDs.contains(nb.id) {
                mask |= edge.bitMask
            }
        }
        return mask
    }

    /// 将节点移动或交换到指定格位
    public mutating func moveNode(id: String, toCol targetCol: Int, row targetRow: Int) {
        guard (0..<Self.columns).contains(targetCol),
              (0..<Self.rows).contains(targetRow),
              let srcIdx = nodes.firstIndex(where: { $0.id == id })
        else { return }

        let oldCol = nodes[srcIdx].col
        let oldRow = nodes[srcIdx].row
        if let dstIdx = nodes.firstIndex(where: { $0.col == targetCol && $0.row == targetRow }) {
            if dstIdx == srcIdx { return }
            nodes[dstIdx].col = oldCol
            nodes[dstIdx].row = oldRow
        }
        nodes[srcIdx].col = targetCol
        nodes[srcIdx].row = targetRow
    }

    /// 自动将已发现/已连入的设备放入网格（若尚未入格则放在紧邻本机的空位）
    public mutating func upsertPeerNode(
        deviceID: String,
        name: String,
        platform: PeerPlatform,
        preferredEdge: ScreenEdge? = nil,
        manualHost: String? = nil,
        manualPort: UInt16? = nil
    ) {
        if let idx = nodes.firstIndex(where: { $0.id == deviceID }) {
            if !name.isEmpty { nodes[idx].displayName = name }
            nodes[idx].platform = platform
            if let h = manualHost, !h.isEmpty { nodes[idx].manualHost = h }
            if let p = manualPort { nodes[idx].manualPort = p }
            return
        }

        let local = node(withID: Self.localNodeID)
        let lc = local?.col ?? 2
        let lr = local?.row ?? 1

        var candidates: [(Int, Int)] = []
        if let edge = preferredEdge {
            switch edge {
            case .left: candidates.append((lc - 1, lr))
            case .right: candidates.append((lc + 1, lr))
            case .top: candidates.append((lc, lr - 1))
            case .bottom: candidates.append((lc, lr + 1))
            }
        }
        candidates.append(contentsOf: [
            (lc + 1, lr), (lc - 1, lr), (lc, lr - 1), (lc, lr + 1),
            (lc + 2, lr), (lc - 2, lr),
            (3, 1), (1, 1), (4, 1), (0, 1),
            (2, 0), (3, 0), (1, 0), (2, 2), (3, 2), (1, 2)
        ])
        for r in 0..<Self.rows {
            for c in 0..<Self.columns {
                candidates.append((c, r))
            }
        }

        if let slot = candidates.first(where: { c, r in
            (0..<Self.columns).contains(c) && (0..<Self.rows).contains(r) && node(atCol: c, row: r) == nil
        }) {
            nodes.append(GridScreenNode(
                id: deviceID,
                displayName: name,
                platform: platform,
                col: slot.0,
                row: slot.1,
                manualHost: manualHost,
                manualPort: manualPort
            ))
        }
    }

    /// 按主机指定的方向实时校准对端在本机网格中的相对格位，确保从机边缘投送与返回边缘严格一致
    public mutating func placePeer(
        _ deviceID: String,
        name: String,
        platform: PeerPlatform,
        onEdgeOfLocal edge: ScreenEdge
    ) {
        upsertPeerNode(deviceID: deviceID, name: name, platform: platform, preferredEdge: edge)
        let local = node(withID: Self.localNodeID)
        let lc = local?.col ?? 2
        let lr = local?.row ?? 1
        let (dc, dr): (Int, Int)
        switch edge {
        case .left: (dc, dr) = (-1, 0)
        case .right: (dc, dr) = (1, 0)
        case .top: (dc, dr) = (0, -1)
        case .bottom: (dc, dr) = (0, 1)
        }
        let targetCol = lc + dc
        let targetRow = lr + dr
        if (0..<Self.columns).contains(targetCol), (0..<Self.rows).contains(targetRow) {
            moveNode(id: deviceID, toCol: targetCol, row: targetRow)
        }
    }

    public mutating func removeNode(id: String) {
        guard id != Self.localNodeID else { return }
        nodes.removeAll { $0.id == id }
    }
}
