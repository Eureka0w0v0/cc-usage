import XCTest

// 额度缓存（QuotaCache）：5 分钟查询闸门、落盘与重启、失败分类（瞬时保留上次的数 / 确定性清掉并给出原因）、
// 电脑睡着时不查。被限流（429）不暂停，下一个 5 分钟照常查（2026-12-07 起照抄 cc-switch）。
// 时钟、存储、睡眠闸门都注入，不联网、不碰 UserDefaults。
final class QuotaCacheTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t: Date
        init(_ t: Date) { self.t = t }
        var now: Date { lock.withLock { t } }
        func advance(_ seconds: TimeInterval) { lock.withLock { t = t.addingTimeInterval(seconds) } }
    }

    private final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var value: QuotaSnapshot?
        var snapshot: QuotaSnapshot? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
        var store: QuotaSnapshotStore { QuotaSnapshotStore(load: { self.snapshot }, save: { self.snapshot = $0 }) }
    }

    /// 按顺序交出预设的结果，并记下被调了几次。
    private final class Fetcher: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [Result<[QuotaTier], QuotaStatus>]
        private var count = 0
        init(_ results: [Result<[QuotaTier], QuotaStatus>]) { self.results = results }
        var calls: Int { lock.withLock { count } }
        func next() -> Result<[QuotaTier], QuotaStatus> {
            lock.withLock {
                count += 1
                return results.isEmpty ? .failure(.failed("没有预设结果")) : results.removeFirst()
            }
        }
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func tier(_ pct: Double, name: String = "seven_day", resetIn: TimeInterval = 7 * 86_400) -> QuotaTier {
        QuotaTier(name: name, utilization: pct, resetsAt: t0.addingTimeInterval(resetIn))
    }

    // 429 不暂停（照抄 cc-switch）：保留上次的数，下一个 5 分钟照常查；手动刷新不等。限流锁只锁当时那份令牌，Claude Code
    // 一换新令牌就能查，按 Retry-After 干等只会在令牌换新以后还读不到（2026-12-07：新令牌 14:04 就能查，CC Usage 等到 14:56）。
    // 负责杀的变异体：429 又进了暂停（过了 5 分钟不查 / 手动刷新不查）/ 429 清空了上次的数。
    func testRateLimitDoesNotPauseFetching() async {
        let clock = Clock(t0), memory = Memory()
        let fetcher = Fetcher([.success([tier(40)]), .failure(.rateLimited(retryAfter: 3600)), .success([tier(50)]),
                               .success([tier(55)])])
        let cache = QuotaCache(store: memory.store, now: { clock.now })
        _ = await cache.read { fetcher.next() }
        clock.advance(300)
        var shown = await cache.read { fetcher.next() }             // 429
        XCTAssertEqual(shown.tiers.map(\.utilization), [40], "限流时保留上次的数")
        clock.advance(10)
        shown = await cache.forceRefresh { fetcher.next() }
        XCTAssertEqual(fetcher.calls, 3, "手动刷新不等 Retry-After")
        XCTAssertEqual(shown.tiers.map(\.utilization), [50])
        clock.advance(300)
        shown = await cache.read { fetcher.next() }
        XCTAssertEqual(fetcher.calls, 4, "下一个 5 分钟照常查")
        XCTAssertEqual(shown.tiers.map(\.utilization), [55])
    }

    // 重启（新实例、同一份存储）：先显示上次成功的数；上次查询时刻跟着落盘，满 5 分钟才再查。
    // 旧版落盘的「限流暂停到几点」（blockedUntil）读进来也不再生效。
    // 负责杀的变异体：额度不落盘（重启后码片空着）/ 旧快照里的暂停时刻还在拦（升级后照样干等）。
    func testRestartKeepsLastTiersAndIgnoresAnOldPause() async throws {
        let clock = Clock(t0), memory = Memory()
        let snapshot = QuotaSnapshot(tiers: [tier(40)], lastAttempt: t0)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.encoded()) as? [String: Any])
        json["blockedUntil"] = t0.addingTimeInterval(3600).timeIntervalSinceReferenceDate
        memory.snapshot = try QuotaSnapshot.decode(JSONSerialization.data(withJSONObject: json))
        let restarted = QuotaCache(store: memory.store, now: { clock.now })
        let fetcher = Fetcher([.success([tier(70)])])
        var shown = await restarted.read { fetcher.next() }
        XCTAssertEqual(shown.tiers.map(\.utilization), [40], "重启后先显示上次成功的数")
        XCTAssertEqual(fetcher.calls, 0, "上次查询还不到 5 分钟")
        clock.advance(300)
        shown = await restarted.read { fetcher.next() }
        XCTAssertEqual(fetcher.calls, 1, "旧版落盘的暂停时刻不再拦")
        XCTAssertEqual(shown.tiers.map(\.utilization), [70])
    }

    // 重启时上次查询还不到 5 分钟：不立刻再打（每次重启都多打一次，正是这次被限流的推手之一）。
    // 负责杀的变异体：上次查询时刻不落盘。
    func testRestartWithinTheIntervalDoesNotRefetch() async {
        let clock = Clock(t0), memory = Memory()
        let cache = QuotaCache(store: memory.store, now: { clock.now })
        _ = await cache.read { .success([self.tier(40)]) }
        clock.advance(120)
        let restarted = QuotaCache(store: memory.store, now: { clock.now })
        let fetcher = Fetcher([.success([tier(70)])])
        let shown = await restarted.read { fetcher.next() }
        XCTAssertEqual(fetcher.calls, 0)
        XCTAssertEqual(shown.tiers.map(\.utilization), [40])
    }

    // 查询失败后马上重启：上次查询时刻在发请求前就落了盘，照样不立刻再打。
    // 负责杀的变异体：只在成功 / 429 时落盘（失败的那次查询时刻丢了，重启后立刻再打）。
    func testRestartAfterAFailedAttemptStillWaits() async {
        let clock = Clock(t0), memory = Memory()
        let cache = QuotaCache(store: memory.store, now: { clock.now })
        _ = await cache.read { .failure(.unreachable("网络错误")) }
        clock.advance(60)
        let restarted = QuotaCache(store: memory.store, now: { clock.now })
        let fetcher = Fetcher([.success([tier(70)])])
        _ = await restarted.read { fetcher.next() }
        XCTAssertEqual(fetcher.calls, 0)
    }

    // 搭上一次在途请求、而那次请求瞬时失败：搭车方也拿上次成功的数，不是空数组（同一次刷新里菜单栏和主窗口要一致）。
    // 两个信号控制先后：第一次请求开始后才发第二次读取（它一定搭上在途的那次），等它搭上了再放行第一次请求。
    // 负责杀的变异体：搭车方失败时给空 / 搭车方另发一次请求。
    func testJoiningAFailedInflightRequestKeepsLastTiers() async throws {
        let (a, b, calls) = try await joinInflight(failingWith: .unreachable("网络错误"))
        XCTAssertEqual(a.tiers.map(\.utilization), [40])
        XCTAssertEqual(b.tiers.map(\.utilization), [40], "搭车方同样保留上次的数")
        XCTAssertEqual(calls, 0, "搭车，不另发请求")
    }

    // 搭上的那次是确定性失败（登录已失效）：搭车方同样拿到空和原因，不会一边清空、一边还显示旧数。
    // 负责杀的变异体：搭车方遇确定性失败仍给上次的数 / 搭车方拿不到原因。
    func testJoiningADeterministicFailureAlsoClears() async throws {
        let (a, b, calls) = try await joinInflight(failingWith: .signedOut)
        XCTAssertEqual(a, QuotaRead(tiers: [], problem: .signedOut))
        XCTAssertEqual(b, QuotaRead(tiers: [], problem: .signedOut))
        XCTAssertEqual(calls, 0)
    }

    /// 先成功一次（40%），5 分钟后发起一次会以 `status` 失败的慢请求，另一个读取在它途中搭车。返回两边读到的和搭车方另发的请求数。
    private func joinInflight(failingWith status: QuotaStatus) async throws -> (QuotaRead, QuotaRead, Int) {
        let clock = Clock(t0), memory = Memory()
        let cache = QuotaCache(store: memory.store, now: { clock.now })
        _ = await cache.read { .success([self.tier(40)]) }
        clock.advance(300)
        let (started, startedSignal) = AsyncStream<Void>.makeStream()
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        let slow: @Sendable () async -> Result<[QuotaTier], QuotaStatus> = {
            startedSignal.yield()
            for await _ in release { break }
            return .failure(status)
        }
        async let first = cache.read(fetch: slow)
        for await _ in started { break }
        let fetcher = Fetcher([.success([tier(70)])])
        async let second = cache.read { fetcher.next() }
        try await Task.sleep(nanoseconds: 200_000_000)
        releaseSignal.yield()
        let (a, b) = await (first, second)
        return (a, b, fetcher.calls)
    }

    // 过了重置时刻的档不再显示（那个窗口已经结束）；瞬时失败和空结果都保留上次成功的数，也不给出原因。
    // 负责杀的变异体：不按重置时刻过滤 / 空结果冲掉了上次的数 / 网络错误冲掉了上次的数。
    func testStaleTiersExpireAndTransientFailuresKeepTheRest() async {
        let clock = Clock(t0), memory = Memory()
        let fetcher = Fetcher([.success([tier(80, name: "five_hour", resetIn: 600), tier(40)]),
                               .failure(.unreachable("网络错误")), .success([])])
        let cache = QuotaCache(store: memory.store, now: { clock.now })
        _ = await cache.read { fetcher.next() }
        clock.advance(300)
        var shown = await cache.read { fetcher.next() }          // 网络错误
        XCTAssertEqual(shown.tiers.map(\.name), ["five_hour", "seven_day"])
        XCTAssertNil(shown.problem)
        clock.advance(600)                                       // five_hour 的重置时刻已过
        shown = await cache.read { fetcher.next() }              // 空结果
        XCTAssertEqual(shown.tiers.map(\.name), ["seven_day"])
        XCTAssertEqual(fetcher.calls, 3)
    }

    // 确定性失败（登录已失效、没登录、令牌过期且 Claude Code 没刷新成功、其它确定性错误）清掉上次的数并落盘，给出原因；
    // 之后成功了换回新数、原因消失。对齐 cc-switch resolveDisplayUsage：旧数已不可信，再显示会把「要重新登录」藏起来。
    // 负责杀的变异体：确定性失败保留上次的数（回到 12-02 之前）/ 清空不落盘（重启后旧数复活）/ 不给原因 / 成功后原因不消失。
    func testDeterministicFailuresClearTheLastTiersAndSayWhy() async {
        let cases: [(QuotaStatus, QuotaProblem)] = [
            (.signedOut, .signedOut), (.noCredential, .signedOut), (.expired, .loginExpired), (.failed("API 错误 (HTTP 404)"), .failed),
        ]
        for (status, problem) in cases {
            let clock = Clock(t0), memory = Memory()
            let fetcher = Fetcher([.success([tier(40)]), .failure(status), .success([tier(55)])])
            let cache = QuotaCache(store: memory.store, now: { clock.now })
            _ = await cache.read { fetcher.next() }
            clock.advance(300)
            var shown = await cache.read { fetcher.next() }
            XCTAssertEqual(shown, QuotaRead(tiers: [], problem: problem), "\(status)")
            let restarted = QuotaCache(store: memory.store, now: { clock.now })
            let afterRestart = await restarted.read { fetcher.next() }      // 5 分钟内，不查
            XCTAssertEqual(afterRestart.tiers, [], "清空要落盘：\(status)")
            clock.advance(300)
            shown = await cache.read { fetcher.next() }
            XCTAssertEqual(shown, QuotaRead(tiers: [tier(55)], problem: nil, queriedAt: t0.addingTimeInterval(600)), "\(status)")
        }
    }

    // 读数带着「什么时候读到的」：主窗口的节奏线按读到那一刻算时间过了多少，不能拿旧读数跟现在比（旧快照放着不动也会从
    // 「用快了」漂成「宽裕」）。瞬时失败、空结果保留上次的数，时刻跟着那份数走；确定性失败清空，时刻一起清；重启后还在；
    // 升级前落盘的快照没有这一项，当不知道。
    // 负责杀的变异体：时刻没落盘 / 失败或空结果也把时刻刷成现在 / 清空后还留着旧时刻 / 用发起查询的时刻而不是读到的时刻。
    func testReadsSayWhenTheNumbersWereRead() async throws {
        let clock = Clock(t0), memory = Memory()
        let fetcher = Fetcher([.failure(.unreachable("网络错误")), .success([]), .failure(.signedOut)])
        let cache = QuotaCache(store: memory.store, now: { clock.now })
        var shown = await cache.read {
            clock.advance(7)                                     // 查询本身花了 7 秒
            return .success([self.tier(40)])
        }
        let readAt = t0.addingTimeInterval(7)
        XCTAssertEqual(shown.queriedAt, readAt)
        for reason in ["网络错误", "空结果"] {
            clock.advance(300)
            shown = await cache.read { fetcher.next() }
            XCTAssertEqual(shown.tiers.map(\.utilization), [40], reason)
            XCTAssertEqual(shown.queriedAt, readAt, reason)
        }
        let restarted = QuotaCache(store: memory.store, now: { clock.now })
        shown = await restarted.read { fetcher.next() }          // 5 分钟内，不查
        XCTAssertEqual(shown.queriedAt, readAt, "重启后还知道是什么时候读到的")
        clock.advance(300)
        shown = await cache.read { fetcher.next() }              // 登录失效
        XCTAssertNil(shown.queriedAt)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: QuotaSnapshot(tiers: [tier(40)], lastAttempt: t0, queriedAt: t0)
            .encoded()) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "queriedAt"))
        let old = try QuotaSnapshot.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old, QuotaSnapshot(tiers: [tier(40)], lastAttempt: t0))
    }

    // 瞬时失败不抹掉上一次确定性失败的原因：还不知道恢复没有，提示照留，数也还是空的。
    // 负责杀的变异体：瞬时失败把原因抹掉（弹窗提示忽隐忽现）/ 瞬时失败把空的数换回更早的旧数。
    func testTransientFailureKeepsAnEarlierProblem() async {
        let clock = Clock(t0), memory = Memory()
        let fetcher = Fetcher([.success([tier(40)]), .failure(.signedOut), .failure(.unreachable("网络错误"))])
        let cache = QuotaCache(store: memory.store, now: { clock.now })
        _ = await cache.read { fetcher.next() }
        clock.advance(300)
        _ = await cache.read { fetcher.next() }
        clock.advance(300)
        let shown = await cache.read { fetcher.next() }
        XCTAssertEqual(fetcher.calls, 3)
        XCTAssertEqual(shown, QuotaRead(tiers: [], problem: .signedOut))
    }

    // 电脑睡着（系统睡眠中的维护唤醒、屏幕关着）时，定时读取和手动刷新都不打接口、不记查询时刻；醒来照常查。
    // 负责杀的变异体：read 不看闸门 / forceRefresh 不看闸门 / 闸门关着时仍记查询时刻（醒来后还得再等 5 分钟）。
    func testNoFetchingWhileAsleep() async {
        let clock = Clock(t0), memory = Memory(), wake = WakeGate()
        let fetcher = Fetcher([.success([tier(40)]), .success([tier(55)])])
        let cache = QuotaCache(store: memory.store, wake: wake, now: { clock.now })
        _ = await cache.read { fetcher.next() }
        wake.apply(.systemWillSleep)
        clock.advance(600)
        var shown = await cache.read { fetcher.next() }
        _ = await cache.forceRefresh { fetcher.next() }
        XCTAssertEqual(fetcher.calls, 1, "睡着时一次都不打")
        XCTAssertEqual(shown.tiers.map(\.utilization), [40])
        XCTAssertEqual(memory.snapshot?.lastAttempt, t0, "睡着时不记查询时刻")
        wake.apply(.systemDidWake)
        shown = await cache.read { fetcher.next() }
        XCTAssertEqual(fetcher.calls, 2)
        XCTAssertEqual(shown.tiers.map(\.utilization), [55])
    }
}
