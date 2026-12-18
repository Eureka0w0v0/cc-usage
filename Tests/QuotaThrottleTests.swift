import XCTest

// Claude 额度接口的查询闸门（QuotaThrottle：5 分钟一次，手动刷新不受限）、Retry-After 解析（只进日志）、落盘快照（QuotaSnapshot）。
// 2026-11-20 起额度落盘（重启后先显示上次的数）；2026-12-07 起 429 不再暂停（照抄 cc-switch，见 QuotaCacheTests）。
final class QuotaThrottleTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // 负责杀的变异体：间隔判断写成 >（正好 5 分钟不放行）/ 从没查过也不放行 / 手动刷新也受 5 分钟限制。
    func testFiveMinuteSpacing() {
        var throttle = QuotaThrottle()
        XCTAssertTrue(throttle.mayFetch(now: t0, force: false), "从没查过")
        throttle.recordAttempt(at: t0)
        XCTAssertFalse(throttle.mayFetch(now: t0.addingTimeInterval(299), force: false))
        XCTAssertTrue(throttle.mayFetch(now: t0.addingTimeInterval(300), force: false))
        XCTAssertTrue(throttle.mayFetch(now: t0.addingTimeInterval(1), force: true), "手动刷新不受间隔限制")
    }

    // 负责杀的变异体：不认整数秒 / 不去空白 / 认了负数、小数或带单位的写法 / 不认 HTTP 日期 / 过去的日期给出负数。
    func testRetryAfterParsesSecondsAndHTTPDates() {
        let now = Date(timeIntervalSince1970: 1_795_150_200)   // 2026-11-20 04:50:00 GMT
        XCTAssertEqual(RetryAfter.seconds("3135", now: now), 3135)
        XCTAssertEqual(RetryAfter.seconds("  120 ", now: now), 120)
        XCTAssertEqual(RetryAfter.seconds("0", now: now), 0)
        XCTAssertEqual(RetryAfter.seconds("Fri, 20 Nov 2026 05:00:00 GMT", now: now), 600)
        XCTAssertEqual(RetryAfter.seconds("Fri, 20 Nov 2026 04:40:00 GMT", now: now), 0)
        for bad in [nil, "", "   ", "-5", "1.5", "abc", "120s", "20 Nov 2026"] as [String?] {
            XCTAssertNil(RetryAfter.seconds(bad, now: now), String(describing: bad))
        }
    }

    // 负责杀的变异体：过了重置时刻的档照留（挂着过期百分比）/ 没有重置时刻的档被丢掉 / 正好到点算没过。
    func testSnapshotDropsTiersPastTheirReset() {
        let tiers = [
            QuotaTier(name: "five_hour", utilization: 80, resetsAt: t0.addingTimeInterval(-1)),
            QuotaTier(name: "seven_day", utilization: 40, resetsAt: t0.addingTimeInterval(3600)),
            QuotaTier(name: "seven_day_opus", utilization: 10, resetsAt: nil),
            QuotaTier(name: "seven_day_fable", utilization: 5, resetsAt: t0),
        ]
        XCTAssertEqual(QuotaSnapshot.live(tiers, now: t0).map(\.name), ["seven_day", "seven_day_opus"])
    }

    // 负责杀的变异体：落盘丢字段（套餐名、上次查询时刻、读到的时刻）/ 坏数据不报错而是读成空快照。
    func testSnapshotRoundTripsThroughData() throws {
        let snapshot = QuotaSnapshot(
            tiers: [QuotaTier(name: "seven_day", utilization: 42.5, resetsAt: t0, planLabel: "Ultra")],
            lastAttempt: t0, queriedAt: t0.addingTimeInterval(-300))
        XCTAssertEqual(try QuotaSnapshot.decode(snapshot.encoded()), snapshot)
        XCTAssertThrowsError(try QuotaSnapshot.decode(Data("not json".utf8)))
    }
}
