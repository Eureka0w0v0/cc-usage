import Foundation

/// Claude 额度接口（`/api/oauth/usage`）的查询闸门，纯值类型：两次查询至少隔 5 分钟（对齐 cc-switch 的 REFETCH_INTERVAL），
/// 成功失败都算一次；用户手动刷新不受限。
///
/// 被限流（HTTP 429）不另外暂停，下一个 5 分钟照常查（2026-12-07 起照抄 cc-switch）。实测限流锁在当时那份令牌上：
/// 过期令牌连撞几次 401 被锁 1 小时，Claude Code 一换新令牌立刻就能查；以前按 Retry-After 暂停（最长 6 小时），
/// 令牌换新以后还在干等。锁期内再请求也不会把锁拖长（2026-12-04 实测两个客户端的解封时刻相同）。
struct QuotaThrottle: Equatable {
    static let minInterval: TimeInterval = 5 * 60

    /// 上次发起查询的时刻。
    private(set) var lastAttempt: Date?

    init(lastAttempt: Date? = nil) {
        self.lastAttempt = lastAttempt
    }

    /// 这一刻能不能发起查询。`force` = 用户手动刷新：不受 5 分钟间隔限制。
    func mayFetch(now: Date, force: Bool) -> Bool {
        if force { return true }
        guard let lastAttempt else { return true }
        return now.timeIntervalSince(lastAttempt) >= Self.minInterval
    }

    mutating func recordAttempt(at now: Date) {
        lastAttempt = now
    }
}
