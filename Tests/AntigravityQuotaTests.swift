import XCTest

// Antigravity 官方额度怎么取，照抄 cc-switch v4.0.50（get_agy_subscription_quota + query_live_with_cache）：
// 网关在用、没装 agy、钥匙串里没有可用登录时都不跑 agy；否则跑 `agy --print /usage`，结果短时复用（界面 20 秒、
// 菜单栏定时 5 分钟，失败最多 20 秒），同时来的查询共用一次运行。CC Usage 不再自己拿令牌问 Google（上游 9f387c2e9）。
// 定位、钥匙串、agy 进程、时钟、睡眠闸门全换成假的。
final class AntigravityQuotaTests: XCTestCase {
    /// 外部世界：agy 在不在、网关开没开、钥匙串里的登录、agy 跑一次的结果。
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date(timeIntervalSince1970: 1_800_000_000)
        private var _runs = 0, _logins = 0
        private var _reports: [AntigravityQuota.Failure] = []
        var bin: URL? = URL(fileURLWithPath: "/opt/homebrew/bin/agy")
        var gateway = false
        var skipsKeychain = false
        var awake = true
        var login: AntigravityQuota.LoginRead = .found(#"{"token":{"refresh_token":"r"}}"#)
        var run: AntigravityQuota.AgyRun = .finished(status: 0, stdout: Data(AntigravityQuotaParsingTests.sample.utf8))
        /// agy 跑的时候做什么（比如卡住等信号）。
        var onRun: @Sendable () -> Void = {}

        var now: Date { lock.withLock { _now } }
        func advance(_ seconds: TimeInterval) { lock.withLock { _now = _now.addingTimeInterval(seconds) } }
        var runs: Int { lock.withLock { _runs } }
        var logins: Int { lock.withLock { _logins } }
        var reports: [AntigravityQuota.Failure] { lock.withLock { _reports } }

        func environment() -> AntigravityQuota.Environment {
            AntigravityQuota.Environment(
                locate: { self.bin },
                gatewayInUse: { self.gateway },
                skipsKeychainCheck: { self.skipsKeychain },
                readLogin: { self.lock.withLock { self._logins += 1 }; return self.login },
                runUsage: { bin in
                    XCTAssertEqual(bin, self.bin)
                    self.lock.withLock { self._runs += 1 }
                    self.onRun()
                    return self.run
                },
                isAwake: { self.awake },
                now: { self.now },
                onFailure: { failure in self.lock.withLock { self._reports.append(failure) } })
        }
    }

    private func ids(_ tiers: [AntigravityTier]?) -> [String]? { tiers?.map(\.bucketId) }

    // 正常：跑一次 agy，拿到五档，不报失败。
    func testHappyPath() async {
        let world = World()
        let quota = AntigravityQuota(world.environment())
        let tiers = await quota.latest(interactive: true)
        XCTAssertEqual(ids(tiers), ["gemini-5h", "gemini-weekly", "gemini-argon-wtu-weekly", "3p-5h", "3p-weekly"])
        XCTAssertEqual(world.runs, 1)
        XCTAssertEqual(world.reports, [])
    }

    // 网关在用、没装 agy：不跑 agy、不读钥匙串，什么都不显示（上游 not_found）。
    // 负责杀的变异体：网关在用也去跑 agy（返回空的额度组被当成没登录）/ 没装还去读钥匙串。
    func testGatewayOrNoAgyShowsNothingWithoutRunning() async {
        let gateway = World()
        gateway.gateway = true
        let shown = await AntigravityQuota(gateway.environment()).latest(interactive: true)
        XCTAssertEqual(shown, [])
        XCTAssertEqual(gateway.reports, [.gatewayInUse])

        let missing = World()
        missing.bin = nil
        let none = await AntigravityQuota(missing.environment()).latest(interactive: true)
        XCTAssertEqual(none, [])
        XCTAssertEqual(missing.reports, [.notInstalled])
        XCTAssertEqual(gateway.runs + missing.runs + gateway.logins + missing.logins, 0)
    }

    // 钥匙串里没有可用的 agy 登录：不跑 agy（后台跑会回退成交互式登录），清掉旧数、报「先在 agy 里登录」；
    // 读不了钥匙串同样不跑。文件存令牌 / ADC 时不查钥匙串，直接跑。
    // 负责杀的变异体：没登录也跑 agy / 跳过的情形还去读钥匙串。
    func testKeychainPrecheck() async {
        let signedOut = World()
        signedOut.login = .found(#"{"token":{"refresh_token":""}}"#)
        let out = await AntigravityQuota(signedOut.environment()).latest(interactive: true)
        XCTAssertEqual(out, [])
        XCTAssertEqual(signedOut.reports, [.signedOut])

        let unreadable = World()
        unreadable.login = .unreadable
        let unread = await AntigravityQuota(unreadable.environment()).latest(interactive: true)
        XCTAssertEqual(unread, [])
        XCTAssertEqual(unreadable.reports, [.keychainUnreadable])
        XCTAssertEqual(signedOut.runs + unreadable.runs, 0)

        let fileStorage = World()
        fileStorage.skipsKeychain = true
        fileStorage.login = .unreadable
        let tiers = await AntigravityQuota(fileStorage.environment()).latest(interactive: true)
        XCTAssertEqual(tiers?.count, 5)
        XCTAssertEqual(fileStorage.logins, 0)
        XCTAssertEqual(fileStorage.runs, 1)
    }

    // 跑 agy 的失败：起不来、退出码非 0、输出看不懂 → 清掉旧数（确定性）；30 秒超时 → 这一轮没有结论，界面保留上次的数（瞬时）。
    // 负责杀的变异体：超时也清掉 / 退出码非 0 还去解析 / 起不来当成超时。
    func testRunFailures() async {
        let cases: [(AntigravityQuota.AgyRun, AntigravityQuota.Failure, [AntigravityTier]?)] = [
            (.failedToStart, .launchFailed, []),
            (.finished(status: 1, stdout: Data(AntigravityQuotaParsingTests.sample.utf8)), .noQuota(exit: 1), []),
            (.finished(status: 0, stdout: Data("Please sign in".utf8)), .noQuota(exit: 0), []),
            (.timedOut, .timedOut, nil),
        ]
        for (run, failure, shown) in cases {
            let world = World()
            world.run = run
            let result = await AntigravityQuota(world.environment()).latest(interactive: true)
            XCTAssertEqual(result, shown, "\(run)")
            XCTAssertEqual(world.reports, [failure], "\(run)")
        }
    }

    // 复用：成功的结果，界面上的查询 20 秒内、菜单栏定时 5 分钟内都直接用；失败的最多复用 20 秒（超时也算失败）。
    // 负责杀的变异体：不复用（每次刷新都起 agy，一次七八秒）/ 失败也复用 5 分钟 / 界面查询也按 5 分钟。
    func testResultsAreReusedBriefly() async {
        let world = World()
        let quota = AntigravityQuota(world.environment())
        _ = await quota.latest(interactive: false)
        world.advance(299)
        _ = await quota.latest(interactive: false)
        XCTAssertEqual(world.runs, 1, "菜单栏定时 5 分钟内复用")
        _ = await quota.latest(interactive: true)
        XCTAssertEqual(world.runs, 2, "界面上的查询只复用 20 秒内的")
        world.advance(19)
        _ = await quota.latest(interactive: true)
        XCTAssertEqual(world.runs, 2)

        world.run = .timedOut
        world.advance(301)
        _ = await quota.latest(interactive: false)
        XCTAssertEqual(world.runs, 3)
        world.advance(19)
        let reused = await quota.latest(interactive: false)
        XCTAssertNil(reused, "复用的超时同样保留界面上的数")
        XCTAssertEqual(world.runs, 3, "失败复用 20 秒内")
        world.advance(1)
        _ = await quota.latest(interactive: false)
        XCTAssertEqual(world.runs, 4, "失败最多复用 20 秒")
    }

    // 查询途中又来一次：等同一次跑完、拿同一份结果，不另起 agy。
    func testConcurrentQueriesShareOneRun() async throws {
        let world = World()
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        world.onRun = { started.signal(); release.wait() }
        let quota = AntigravityQuota(world.environment())
        async let first = quota.latest(interactive: true)
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { started.wait(); continuation.resume() }
        }
        async let second = quota.latest(interactive: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        release.signal()
        let (a, b) = await (first, second)
        XCTAssertEqual(a?.count, 5)
        XCTAssertEqual(b?.count, 5)
        XCTAssertEqual(world.runs, 1)
    }

    // 电脑睡着（维护唤醒、屏幕关着）时不跑 agy，界面保留上次的数；醒来照常查。本应用加的一层，上游没有。
    func testNoRunWhileAsleep() async {
        let world = World()
        world.awake = false
        let quota = AntigravityQuota(world.environment())
        let asleep = await quota.latest(interactive: true)
        XCTAssertNil(asleep)
        XCTAssertEqual(world.runs + world.logins, 0)
        world.awake = true
        let awake = await quota.latest(interactive: true)
        XCTAssertEqual(awake?.count, 5)
    }

    // 同一个原因只报一次（菜单栏定时一直在查），成功一次就清掉，下次再失败照报。
    func testSameFailureIsReportedOnceUntilItRecovers() async {
        let world = World()
        world.bin = nil
        let quota = AntigravityQuota(world.environment())
        for _ in 0..<3 {
            world.advance(21)
            _ = await quota.latest(interactive: true)
        }
        XCTAssertEqual(world.reports, [.notInstalled])
        world.bin = URL(fileURLWithPath: "/opt/homebrew/bin/agy")
        world.advance(21)
        _ = await quota.latest(interactive: true)
        world.bin = nil
        world.advance(21)
        _ = await quota.latest(interactive: true)
        XCTAssertEqual(world.reports, [.notInstalled, .notInstalled])
    }
}
