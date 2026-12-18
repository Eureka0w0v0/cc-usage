import XCTest

// Claude Code 的 OAuth 凭据从钥匙串怎么取（对齐 cc-switch subscription.rs 的
// read_claude_credentials_from_keychain_with，含 #8764 按当前用户账户优先），以及登录已失效怎么认。
// runner 注入：不碰真钥匙串，只核对「试几次、带什么参数、怎么取舍」。
final class ClaudeCredentialSourceTests: XCTestCase {
    private let withAccount = ["find-generic-password", "-s", "Claude Code-credentials", "-a", "alice", "-w"]
    private let legacy = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    /// Claude Code 判登录失效后写回的样子（CLI 2.1.332：刷新被 invalid_grant 拒绝后清空两个令牌，其余字段留着）。
    private let signedOut = #"{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0,"subscriptionType":"max","scopes":["user:inference"]}}"#

    private func output(_ status: Int32, _ text: String) -> SecurityLookupOutput {
        SecurityLookupOutput(status: status, stdout: Data(text.utf8))
    }

    // 负责杀的变异体：第一次查询不带 -a（回到只按服务名查）。
    func testPrefersTheCurrentAccount() {
        var calls: [[String]] = []
        let outcome = ClaudeKeychainLookup.select(user: "alice") { args in
            calls.append(args)
            return self.output(0, #"{"claudeAiOauth":{"accessToken":"current-user-token","subscriptionType":"max"}}"#)
        }
        XCTAssertEqual(calls, [withAccount])
        XCTAssertEqual(outcome, .found(ClaudeCredential(accessToken: "current-user-token", subscriptionType: "max",
                                                        rateLimitTier: nil)))
    }

    // 账户条目找不到（44）、只存了 mcpOAuth、不是合法 JSON、claudeAiOauth 里没有 token、登录已失效
    // → 都再试一次不带账户的旧查法，那里有可用登录就用它。
    // 负责杀的变异体：拿到没有 Claude token 的条目就收手 / 44 当成失败放弃钥匙串 / 见到失效登录就收手、不看旧查法。
    func testTriesTheLegacyQueryWhenTheAccountEntryHasNoUsableToken() {
        let firstAnswers: [(Int32, String)] = [
            (ClaudeKeychainLookup.itemNotFound, ""),
            (0, #"{"mcpOAuth":{"server":{"accessToken":"mcp-only"}}}"#),
            (0, "invalid JSON"),
            (0, #"{"claudeAiOauth":{}}"#),
            (0, signedOut),
        ]
        for (status, text) in firstAnswers {
            var calls: [[String]] = []
            let outcome = ClaudeKeychainLookup.select(user: "alice") { args in
                calls.append(args)
                if calls.count == 1 { return self.output(status, text) }
                return self.output(0, #"{"claude.ai_oauth":{"accessToken":"legacy-token"}}"#)
            }
            XCTAssertEqual(calls, [withAccount, legacy], "首个回答：\(status) \(text)")
            XCTAssertEqual(outcome, .found(ClaudeCredential(accessToken: "legacy-token", subscriptionType: nil,
                                                            rateLimitTier: nil)), "首个回答：\(status) \(text)")
        }
    }

    // 其它退出码（如钥匙串锁着、拒绝访问）不再试第二次，交给凭据文件；结论是「读不了」，不是「没有登录」。
    // 负责杀的变异体：任何非零退出码都继续试下一个 / 读不了当成没有登录（会被当作确定性失败、清掉额度）。
    func testOtherFailuresStopTryingTheKeychain() {
        var calls = 0
        let outcome = ClaudeKeychainLookup.select(user: "alice") { _ in
            calls += 1
            return self.output(51, "")
        }
        XCTAssertEqual(outcome, .unreadable)
        XCTAssertEqual(calls, 1)
    }

    // 进程都起不来（runner 返回 nil）同样直接放弃钥匙串，结论同样是「读不了」。
    func testSpawnFailureStopsTryingTheKeychain() {
        var calls = 0
        let outcome = ClaudeKeychainLookup.select(user: "alice") { _ in
            calls += 1
            return nil
        }
        XCTAssertEqual(outcome, .unreadable)
        XCTAssertEqual(calls, 1)
    }

    // 拿不到用户名（nil 或空串）时只做一次不带账户的查询。
    func testWithoutAUserOnlyTheLegacyQueryRuns() {
        for user in [nil, ""] as [String?] {
            var calls: [[String]] = []
            let outcome = ClaudeKeychainLookup.select(user: user) { args in
                calls.append(args)
                return self.output(0, #"{"claudeAiOauth":{"accessToken":"t"}}"#)
            }
            XCTAssertEqual(calls, [legacy])
            XCTAssertEqual(outcome, .found(ClaudeCredential(accessToken: "t", subscriptionType: nil, rateLimitTier: nil)))
        }
    }

    // 两次都没有条目 → notFound（调用方再去读 ~/.claude/.credentials.json）。
    func testNoEntryAtAllIsNotFound() {
        var calls = 0
        let outcome = ClaudeKeychainLookup.select(user: "alice") { _ in
            calls += 1
            return self.output(ClaudeKeychainLookup.itemNotFound, "")
        }
        XCTAssertEqual(outcome, .notFound)
        XCTAssertEqual(calls, 2)
    }

    // stdout 不是 UTF-8 时跳过这一条、继续试下一个（上游 `String::from_utf8` 失败即 continue）。
    func testNonUTF8OutputMovesOnToTheNextQuery() {
        var calls = 0
        let outcome = ClaudeKeychainLookup.select(user: "alice") { _ in
            calls += 1
            if calls == 1 { return SecurityLookupOutput(status: 0, stdout: Data([0xff, 0xfe, 0xfd])) }
            return self.output(0, #"{"claudeAiOauth":{"accessToken":"second"}}"#)
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(outcome, .found(ClaudeCredential(accessToken: "second", subscriptionType: nil, rateLimitTier: nil)))
    }

    // 账户条目是失效登录、旧查法也没有可用的 → signedOut（要重新登录），不是「没有登录」。
    // 负责杀的变异体：失效登录当成没有条目（回到 12-02 之前：只记 info、码片静默挂着旧数）。
    func testASignedOutLoginIsReportedAsSuch() {
        let secondAnswers: [(Int32, String)] = [(ClaudeKeychainLookup.itemNotFound, ""), (0, signedOut)]
        for (status, text) in secondAnswers {
            var calls = 0
            let outcome = ClaudeKeychainLookup.select(user: "alice") { _ in
                calls += 1
                return calls == 1 ? self.output(0, self.signedOut) : self.output(status, text)
            }
            XCTAssertEqual(outcome, .signedOut, "第二个回答：\(status) \(text)")
            XCTAssertEqual(calls, 2)
        }
    }

    // 先看到失效登录、第二次查询读不了：已经知道登录失效了，照样报 signedOut。
    // 负责杀的变异体：读不了时丢掉前面看到的失效登录。
    func testASignedOutLoginSeenBeforeAKeychainErrorStillCounts() {
        var calls = 0
        let outcome = ClaudeKeychainLookup.select(user: "alice") { _ in
            calls += 1
            return calls == 1 ? self.output(0, self.signedOut) : self.output(51, "")
        }
        XCTAssertEqual(outcome, .signedOut)
    }

    // MARK: - 凭据 JSON 解析（钥匙串与凭据文件共用）

    func testParseAcceptsBothKeyNamesAndTrimsWhitespace() {
        XCTAssertEqual(try ClaudeCredentialParser.parse("  {\"claudeAiOauth\":{\"accessToken\":\"a\"}}\n").get(),
                       ClaudeCredential(accessToken: "a", subscriptionType: nil, rateLimitTier: nil))
        XCTAssertEqual(try ClaudeCredentialParser.parse(#"{"claude.ai_oauth":{"accessToken":"b","subscriptionType":"pro"}}"#).get(),
                       ClaudeCredential(accessToken: "b", subscriptionType: "pro", rateLimitTier: nil))
    }

    /// 套餐档位（非机密字段）随凭据一起读出来，主窗口和菜单栏据此显示 Max 5x / 20x。
    /// 负责杀的变异体：不读 rateLimitTier / 读错键名。
    func testParseReadsRateLimitTier() {
        let json = #"{"claudeAiOauth":{"accessToken":"t","subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}}"#
        XCTAssertEqual(try ClaudeCredentialParser.parse(json).get(),
                       ClaudeCredential(accessToken: "t", subscriptionType: "max", rateLimitTier: "default_claude_max_20x"))
    }

    func testParseFailuresAreDistinguished() {
        XCTAssertEqual(failure(ClaudeCredentialParser.parse("nope")), .invalidJSON)
        XCTAssertEqual(failure(ClaudeCredentialParser.parse(#"{"mcpOAuth":{}}"#)), .missingOAuthEntry)
        XCTAssertEqual(failure(ClaudeCredentialParser.parse(#"{"claudeAiOauth":{"accessToken":""}}"#)), .missingAccessToken)
    }

    /// Claude Code 判失效登录只看 refreshToken 是不是空串（CLI 2.1.332 的判定），照它认，提示才和 `claude auth status` 一致。
    /// 负责杀的变异体：不认失效登录（当成缺 token）/ 要 accessToken 也为空才认 / 没有 refreshToken 键也当成失效。
    func testParseRecognisesASignedOutLogin() {
        XCTAssertEqual(failure(ClaudeCredentialParser.parse(signedOut)), .signedOut)
        XCTAssertEqual(failure(ClaudeCredentialParser.parse(#"{"claudeAiOauth":{"accessToken":"left","refreshToken":""}}"#)),
                       .signedOut)
        XCTAssertEqual(try ClaudeCredentialParser.parse(#"{"claudeAiOauth":{"accessToken":"t","refreshToken":"r"}}"#).get().accessToken,
                       "t")
        XCTAssertEqual(try ClaudeCredentialParser.parse(#"{"claudeAiOauth":{"accessToken":"t"}}"#).get().accessToken, "t")
    }

    // MARK: - 令牌过期（照抄 cc-switch parse_claude_credentials_json + is_token_expired）

    private func expiry(_ json: String) -> ClaudeTokenExpiry? {
        try? ClaudeCredentialParser.parse(json).get().expiry
    }

    /// expiresAt 的读法同上游：非负整数大于 1e12 是毫秒、否则是秒；字符串先按 RFC3339，再按不带时区的
    /// `YYYY-MM-DDTHH:MM:SS[.f]`（按 UTC）；小数、负数、布尔、null、读不懂的字符串都当没写（不算过期）。
    /// 负责杀的变异体：毫秒不换算 / 秒级时间戳被当毫秒 / 不认字符串 / 不认不带时区的写法 / 小数或负数被当成时间戳。
    func testExpiresAtIsReadLikeUpstream() {
        func at(_ raw: String) -> UInt64? {
            expiry(#"{"claudeAiOauth":{"accessToken":"t","expiresAt":"# + raw + "}}")?.accessExpiresAt
        }
        XCTAssertEqual(at("1800000000123"), 1_800_000_000)
        XCTAssertEqual(at("1800000000"), 1_800_000_000)
        XCTAssertEqual(at(#""2027-01-15T08:00:00Z""#), 1_800_000_000)
        XCTAssertEqual(at(#""2027-01-15T17:00:00.999+09:00""#), 1_800_000_000)
        XCTAssertEqual(at(#""2027-01-15T08:00:00.5""#), 1_800_000_000)
        for junk in ["1.8e12", "1800000000.5", "-5", "true", "null", #""tomorrow""#, #""2027-01-15 08:00:00""#, "{}"] {
            XCTAssertNil(at(junk), junk)
        }
        XCTAssertEqual(expiry(#"{"claudeAiOauth":{"accessToken":"t"}}"#), .unknown)
    }

    /// 过不过期在用的时候按当前时刻算（解析不碰时钟）：没过期 → 有效；过期了但刷新令牌还在、也没过期 → 等 Claude Code 刷新；
    /// 否则 → 过期。比较的是整秒，正好到点不算过期（上游 `ts_secs < now_secs`）。
    /// 负责杀的变异体：到点就算过期 / 有刷新令牌也报过期 / 刷新令牌过期了还算能刷新 / 没写过期时间也算过期。
    func testTokenStatusFollowsUpstream() {
        let now = Date(timeIntervalSince1970: 1_800_000_000.9)
        func status(_ fields: String) -> ClaudeTokenStatus? {
            expiry(#"{"claudeAiOauth":{"accessToken":"t","# + fields + "}}")?.status(now: now)
        }
        XCTAssertEqual(status(#""expiresAt":1800000000000"#), .valid)
        XCTAssertEqual(status(#""expiresAt":1800000001000,"refreshToken":"r""#), .valid)
        XCTAssertEqual(status(#""expiresAt":1799999999000,"refreshToken":"r""#), .refreshPending)
        XCTAssertEqual(status(#""expiresAt":1799999999000,"refreshToken":"r","refreshTokenExpiresAt":1800000001000"#),
                       .refreshPending)
        XCTAssertEqual(status(#""expiresAt":1799999999000,"refreshToken":"r","refreshTokenExpiresAt":1799999999000"#),
                       .expired)
        XCTAssertEqual(status(#""expiresAt":1799999999000"#), .expired)
        XCTAssertEqual(status(#""refreshToken":"r""#), .valid)
    }

    private func failure(_ r: Result<ClaudeCredential, ClaudeCredentialParser.Failure>) -> ClaudeCredentialParser.Failure? {
        if case .failure(let f) = r { return f }
        return nil
    }
}
