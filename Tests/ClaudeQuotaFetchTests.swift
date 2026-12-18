import XCTest

/// 官方额度的一次查询：原因不能丢；瞬时失败和确定性失败要分开（缓存层据此保留或清掉旧数）；电脑睡着时不请 Claude Code 刷新令牌。
final class ClaudeQuotaFetchTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [QuotaStatus] = []
        func add(_ s: QuotaStatus) { lock.withLock { items.append(s) } }
        var all: [QuotaStatus] { lock.withLock { items } }
    }

    /// 数 Claude Code 配置被读了几次：令牌恢复（ClaudeLoginRecovery.recover）第一步就读它，据此判断恢复有没有被叫。
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func hit() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private let log = Log()
    private let profileReads = Counter()
    private let credential = ClaudeCredential(accessToken: "t", subscriptionType: "max", rateLimitTier: nil)

    /// 令牌过期后的恢复路径在 ClaudeLoginRecoveryTests 里测；这里给一个读不到 Claude Code 配置的（它什么也不跑），只数它被叫了几次。
    private func fetch(credential: Result<ClaudeCredential, QuotaStatus>,
                       query: Result<[QuotaTier], QuotaStatus> = .success([]),
                       awake: Bool = true) -> ClaudeQuotaFetch {
        let log = log, reads = profileReads
        let recovery = ClaudeLoginRecovery(readProfile: { reads.hit(); return nil }, runUsage: { .notInstalled })
        return ClaudeQuotaFetch(readCredential: { credential }, planDisplayName: { "Ultra" }, query: { _ in query },
                                report: { log.add($0) }, recovery: recovery, isAwake: { awake })
    }

    func testSuccessAttachesThePlanAndReportsNothing() async {
        let tier = QuotaTier(name: "five_hour", utilization: 1, resetsAt: nil)
        let tiers = try? await fetch(credential: .success(credential), query: .success([tier])).run().get()
        XCTAssertEqual(tiers?.first?.planLabel, "Ultra")
        XCTAssertEqual(log.all, [])
    }

    /// 负责杀的变异体：读不到凭据时原因被丢掉，额度徽标一直是「—」却无从排查。
    func testMissingCredentialIsReported() async {
        let result = await fetch(credential: .failure(.noCredential)).run()
        XCTAssertEqual(result, .failure(.noCredential))
        XCTAssertEqual(log.all, [.noCredential])
    }

    func testSignedOutLoginIsReported() async {
        let result = await fetch(credential: .failure(.signedOut)).run()
        XCTAssertEqual(result, .failure(.signedOut))
        XCTAssertEqual(log.all, [.signedOut])
    }

    /// 令牌被拒 → 请 Claude Code 刷新（这里的恢复读不到配置，给不出额度）→ 报过期。
    func testExpiredTokenAsksClaudeCodeAndIsReported() async {
        let result = await fetch(credential: .success(credential), query: .failure(.expired)).run()
        XCTAssertEqual(result, .failure(.expired))
        XCTAssertEqual(log.all, [.expired])
        XCTAssertEqual(profileReads.value, 1, "醒着时令牌被拒要请 Claude Code 刷新")
    }

    /// 查询途中电脑入睡（闸门关了）：不请 Claude Code 刷新令牌（刷新会被睡眠扯断、把登录弄丢），按瞬时失败交回。
    /// 负责杀的变异体：刷新前不再看一眼闸门 / 睡着时交回确定性失败（会清掉旧数）。
    func testAsleepDoesNotAskClaudeCodeToRefresh() async {
        let result = await fetch(credential: .success(credential), query: .failure(.expired), awake: false).run()
        XCTAssertEqual(profileReads.value, 0)
        guard case .failure(let status) = result else { return XCTFail("应当失败：\(result)") }
        XCTAssertTrue(status.isTransient, "\(status)")
    }

    func testNetworkFailureKeepsItsReason() async {
        _ = await fetch(credential: .success(credential), query: .failure(.unreachable("网络错误: 已断开"))).run()
        XCTAssertEqual(log.all, [.unreachable("网络错误: 已断开")])
    }

    /// 响应分类（ClaudeUsageAPI.interpret），对齐 cc-switch isTransientUsageError：5xx、429 是瞬时的，其它 4xx 和坏响应体是确定性的。
    /// 5xx 和断网分开记：令牌过期时，5xx 照样请 Claude Code 刷新（上游这时拿到的是响应），断网不请（上游这时是 Err）。
    /// 负责杀的变异体：429 当成一般的 HTTP 错误（日志里没有 Retry-After）/ 401、403 不算令牌问题 / 5xx 当成确定性
    /// （服务端抖一下就清掉额度）/ 5xx 混进断网 / 404 当成瞬时 / 2xx 的坏响应体不报解析失败。
    func testResponsesAreClassified() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let body = Data(#"{"seven_day":{"utilization":42,"resets_at":null}}"#.utf8)
        XCTAssertEqual(ClaudeUsageAPI.interpret(status: 429, retryAfter: "1800", body: Data(), now: now),
                       .failure(.rateLimited(retryAfter: 1800)))
        XCTAssertEqual(ClaudeUsageAPI.interpret(status: 429, retryAfter: nil, body: Data(), now: now),
                       .failure(.rateLimited(retryAfter: nil)))
        XCTAssertEqual(ClaudeUsageAPI.interpret(status: 401, retryAfter: nil, body: Data(), now: now), .failure(.expired))
        XCTAssertEqual(ClaudeUsageAPI.interpret(status: 403, retryAfter: nil, body: Data(), now: now), .failure(.expired))
        XCTAssertEqual(ClaudeUsageAPI.interpret(status: 500, retryAfter: "60", body: Data(), now: now),
                       .failure(.serverError(500)))
        XCTAssertEqual(ClaudeUsageAPI.interpret(status: 503, retryAfter: nil, body: Data(), now: now),
                       .failure(.serverError(503)))
        XCTAssertEqual(ClaudeUsageAPI.interpret(status: 404, retryAfter: nil, body: Data(), now: now),
                       .failure(.failed("API 错误 (HTTP 404)")))
        XCTAssertEqual(ClaudeUsageAPI.interpret(status: 200, retryAfter: nil, body: Data("x".utf8), now: now),
                       .failure(.failed("解析 API 响应失败")))
        let tiers = try? ClaudeUsageAPI.interpret(status: 200, retryAfter: nil, body: body, now: now).get()
        XCTAssertEqual(tiers?.map(\.name), ["seven_day"])
        XCTAssertEqual(tiers?.first?.utilization, 42)
    }

    /// 有效令牌被限流：原样交回（瞬时，保留上次的数），Retry-After 只进日志；不请 Claude Code（同上游 needs_cli_usage）。
    /// 负责杀的变异体：429 被吞成一般失败（日志里没有 Retry-After）/ 有效令牌被限流也去跑 claude。
    func testRateLimitIsPassedOnWithItsRetryAfter() async {
        let result = await fetch(credential: .success(credential), query: .failure(.rateLimited(retryAfter: 900))).run()
        XCTAssertEqual(result, .failure(.rateLimited(retryAfter: 900)))
        XCTAssertEqual(log.all, [.rateLimited(retryAfter: 900)])
        XCTAssertEqual(profileReads.value, 0, "有效令牌被限流不请 Claude Code")
    }

    /// 照抄 cc-switch needs_cli_usage：直接查没查到时，什么情况下请 Claude Code 跑 /usage。
    /// - 401/403：不管本地看令牌过没过期，都请；
    /// - 令牌本地已过期（待刷新或过期）：查询拿到的是响应（429、5xx、其它 4xx、坏响应体）也请——死令牌撞上的限流锁只锁它自己；
    /// - 断网、超时：不请（上游这时是 Err，原样交回）；有效令牌的 429、5xx、其它 4xx：不请。
    /// 负责杀的变异体：过期令牌撞上 429 不请 Claude Code（2026-12-07：死令牌被锁，CC Usage 干等到锁解除）/ 有效令牌被限流也去跑 claude /
    /// 断网也去跑 claude / 401 不跑 / 成功了还跑。
    func testWhenToAskClaudeCode() {
        let answered: [QuotaStatus] = [.rateLimited(retryAfter: 60), .serverError(503), .failed("API 错误 (HTTP 404)")]
        for status in answered {
            XCTAssertFalse(ClaudeQuotaFetch.needsClaudeCode(.failure(status), token: .valid), "\(status)")
            XCTAssertTrue(ClaudeQuotaFetch.needsClaudeCode(.failure(status), token: .refreshPending), "\(status)")
            XCTAssertTrue(ClaudeQuotaFetch.needsClaudeCode(.failure(status), token: .expired), "\(status)")
        }
        for token in [ClaudeTokenStatus.valid, .refreshPending, .expired] {
            XCTAssertTrue(ClaudeQuotaFetch.needsClaudeCode(.failure(.expired), token: token), "\(token)")
            XCTAssertFalse(ClaudeQuotaFetch.needsClaudeCode(.failure(.unreachable("网络错误")), token: token), "\(token)")
            XCTAssertFalse(ClaudeQuotaFetch.needsClaudeCode(.success([]), token: token), "\(token)")
        }
    }

    /// 钥匙串没给出可用登录、也没有凭据文件时报什么。
    /// 负责杀的变异体：失效登录报成「没有凭据」（提示不对、日志级别不对）/ 钥匙串读不了报成没登录（被当作确定性失败清掉额度）。
    func testStatusWithoutACredentialsFileFollowsTheKeychain() {
        XCTAssertEqual(ClaudeCredentialReader.statusWithoutFile(.signedOut), .signedOut)
        XCTAssertEqual(ClaudeCredentialReader.statusWithoutFile(.notFound), .noCredential)
        XCTAssertTrue(ClaudeCredentialReader.statusWithoutFile(.unreadable).isTransient)
    }

    /// 哪些失败是瞬时的（保留上次的数），确定性的又该提示什么。对齐 cc-switch：网络、5xx、429 瞬时，其余确定性。
    /// 负责杀的变异体：确定性失败标成瞬时（又会挂着旧数）/ 瞬时标成确定性 / 提示对错了号。
    func testStatusesAreSplitIntoTransientAndDeterministic() {
        let transient: [QuotaStatus] = [.rateLimited(retryAfter: nil), .serverError(500), .unreachable("网络错误")]
        for status in transient {
            XCTAssertTrue(status.isTransient, "\(status)")
            XCTAssertNil(status.problem, "\(status)")
        }
        let deterministic: [(QuotaStatus, QuotaProblem)] = [
            (.noCredential, .signedOut), (.signedOut, .signedOut), (.expired, .loginExpired), (.failed("解析 API 响应失败"), .failed),
        ]
        for (status, problem) in deterministic {
            XCTAssertFalse(status.isTransient, "\(status)")
            XCTAssertEqual(status.problem, problem, "\(status)")
        }
    }
}
