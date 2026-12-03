import Foundation

/// 跟踪网络快路径提前开启的入向远控会话与主线程激活决策之间的并发顺序，
/// 防止快速进出边缘时迟到的主线程 `activateIncomingControlSession` 错误地二次重启已退出的从机光标。
public struct IncomingSessionTracker: Sendable {
    public enum MainActorActivationDecision: Equatable, Sendable {
        /// 快路径已提前开启会话且尚未退出，主线程只需更新 UI 角色即可，不再重复重置光标。
        case alreadyStartedOnFastPath
        /// 快路径开启的会话在主线程执行激活前就已经退出，必须直接丢弃此过期激活，绝不重启光标。
        case cancelledBeforeMainActor
        /// 尚未由快路径启动（如常规慢路径入向或无快路径），按正常流程开启远控会话。
        case startNormally
    }

    private var pendingFastEnters: [String: Int] = [:]
    private var cancelledBeforeMainActor: [String: Int] = [:]

    public init() {}

    /// 网络快路径收到 `enterRemote*` 并启动注入会话时调用。
    public mutating func recordFastEnter(peerID: String) {
        pendingFastEnters[peerID, default: 0] += 1
    }

    /// 当入向会话在 `injector` 线程或快路径提前结束时调用；
    /// 若该 `peerID` 仍有尚未被主线程消费的快路径入向记录，则将其标记为“激活前已取消”。
    public mutating func recordExit(peerID: String?) {
        guard let peerID else { return }
        if let pending = pendingFastEnters[peerID], pending > 0 {
            if pending == 1 {
                pendingFastEnters.removeValue(forKey: peerID)
            } else {
                pendingFastEnters[peerID] = pending - 1
            }
            cancelledBeforeMainActor[peerID, default: 0] += 1
        }
    }

    /// 主线程执行 `activateIncomingControlSession` 时消费一个入向事件决策。
    public mutating func consumeForMainActorActivation(peerID: String) -> MainActorActivationDecision {
        if let cancelled = cancelledBeforeMainActor[peerID], cancelled > 0 {
            if cancelled == 1 {
                cancelledBeforeMainActor.removeValue(forKey: peerID)
            } else {
                cancelledBeforeMainActor[peerID] = cancelled - 1
            }
            return .cancelledBeforeMainActor
        }
        if let pending = pendingFastEnters[peerID], pending > 0 {
            if pending == 1 {
                pendingFastEnters.removeValue(forKey: peerID)
            } else {
                pendingFastEnters[peerID] = pending - 1
            }
            return .alreadyStartedOnFastPath
        }
        return .startNormally
    }

    /// 断线或整体重置状态时清空记录。
    public mutating func reset() {
        pendingFastEnters.removeAll()
        cancelledBeforeMainActor.removeAll()
    }
}
