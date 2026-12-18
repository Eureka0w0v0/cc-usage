import XCTest

// 电脑是不是真醒着（WakeState / WakeGate）：额度查询和请 Claude Code 刷新令牌，只在系统和屏幕都醒着时做。
final class WakeGateTests: XCTestCase {
    private func state(after events: [WakeEvent]) -> WakeState {
        var state = WakeState()
        for event in events { state.apply(event) }
        return state
    }

    // 负责杀的变异体：一开始当成睡着（启动后永远不查）。
    func testStartsAwake() {
        XCTAssertTrue(WakeState().isAwake)
        XCTAssertTrue(WakeGate().isAwake)
    }

    // 系统睡眠中的维护唤醒（DarkWake）：只收到过入睡，之后没有任何唤醒通知 → 一直关着。
    // 负责杀的变异体：入睡不关闸门。
    func testSleepClosesTheGateUntilAWake() {
        XCTAssertFalse(state(after: [.systemWillSleep]).isAwake)
        XCTAssertFalse(state(after: [.screensDidSleep, .systemWillSleep]).isAwake)
    }

    // 系统醒了、屏幕没亮（万一 DarkWake 也发系统唤醒）仍关着；屏幕也亮了才放行。两个唤醒的先后无关。
    // 负责杀的变异体：只看系统睡眠 / 只看屏幕睡眠 / 任一唤醒就放行。
    func testBothSystemAndScreensMustBeAwake() {
        XCTAssertFalse(state(after: [.screensDidSleep, .systemWillSleep, .systemDidWake]).isAwake)
        XCTAssertFalse(state(after: [.screensDidSleep, .systemWillSleep, .screensDidWake]).isAwake)
        XCTAssertTrue(state(after: [.screensDidSleep, .systemWillSleep, .systemDidWake, .screensDidWake]).isAwake)
        XCTAssertTrue(state(after: [.screensDidSleep, .systemWillSleep, .screensDidWake, .systemDidWake]).isAwake)
    }

    // 只关屏幕（系统还醒着，比如接着电源、只让显示器睡）也暂停：没人看，而且随时可能接着入睡。
    // 负责杀的变异体：屏幕睡眠不算数。
    func testScreensOffAloneAlsoPauses() {
        XCTAssertFalse(state(after: [.screensDidSleep]).isAwake)
        XCTAssertTrue(state(after: [.screensDidSleep, .screensDidWake]).isAwake)
    }

    // WakeGate 交回事件前后是否醒着：App 层只在放行 / 暂停切换时记日志。
    // 负责杀的变异体：前后状态取反 / 交回的不是这次事件后的状态。
    func testGateReportsTransitions() {
        let gate = WakeGate()
        let sleep = gate.apply(.systemWillSleep)
        XCTAssertTrue(sleep.wasAwake)
        XCTAssertFalse(sleep.isAwake)
        let screens = gate.apply(.screensDidSleep)
        XCTAssertFalse(screens.wasAwake)
        XCTAssertFalse(screens.isAwake)
        _ = gate.apply(.systemDidWake)
        let wake = gate.apply(.screensDidWake)
        XCTAssertFalse(wake.wasAwake)
        XCTAssertTrue(wake.isAwake)
        XCTAssertTrue(gate.isAwake)
    }
}
