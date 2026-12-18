import Foundation

/// 系统和屏幕的睡眠 / 唤醒通知（App 层由 NSWorkspace 转过来，见 WakeMonitor）。
enum WakeEvent: Sendable {
    case systemWillSleep
    case systemDidWake
    case screensDidSleep
    case screensDidWake
}

/// 电脑是不是真醒着：系统和屏幕都醒着才算。
///
/// 额度查询、尤其是请 Claude Code 刷新令牌（`claude -p /usage`），只在醒着时做。系统睡眠期间的维护唤醒
/// （DarkWake）只有几秒、屏幕不亮，菜单栏的定时器却照样会跑；这时候刷新令牌，请求会被紧接着的睡眠扯断——
/// 服务端已经换发了新的刷新令牌、本机没收到，下次刷新被拒，Claude Code 就把登录清空（2026-12-02 实查）。
/// DarkWake 时屏幕不亮、不会发屏幕唤醒，所以不论系统唤醒在 DarkWake 里发不发，这里都还关着。
/// 只关屏幕（系统还醒着）也算睡着：没人看，而且随时可能接着入睡。cc-switch 没有这一层。
struct WakeState: Equatable, Sendable {
    private(set) var systemAsleep = false
    private(set) var screensAsleep = false

    var isAwake: Bool { !systemAsleep && !screensAsleep }

    mutating func apply(_ event: WakeEvent) {
        switch event {
        case .systemWillSleep: systemAsleep = true
        case .systemDidWake: systemAsleep = false
        case .screensDidSleep: screensAsleep = true
        case .screensDidWake: screensAsleep = false
        }
    }
}

/// WakeState 加一把锁：通知在主线程到，读取在额度缓存的 actor 里和查询途中。
final class WakeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var state = WakeState()

    var isAwake: Bool { lock.withLock { state.isAwake } }

    /// 应用一个事件，交回应用前后是否醒着（App 层只在放行 / 暂停切换时记日志）。
    @discardableResult
    func apply(_ event: WakeEvent) -> (wasAwake: Bool, isAwake: Bool) {
        lock.withLock {
            let before = state.isAwake
            state.apply(event)
            return (before, state.isAwake)
        }
    }
}
