import XCTest

// 跨源去重（effective_usage_log_filter）：session 系日志若在 ±10min 窗口内存在指纹
// 匹配的成功 proxy 行，则剔除 session 行，防止同一笔请求被双算。
//
// 回归背景（上游 4bfb3fc3 / v3.19.1）：Claude Code 与 Claude Desktop 共用同一套
// message id —— 走 Desktop 网关的请求以 `claude-desktop` 落 proxy 行，而 session
// 导入器以 `claude` 落 session_log 行。旧实现要求 app_type 精确相等，两者匹配不上，
// 于是同一笔请求既算 proxy 又算 session。
//
// **本组用例按「杀变异体」设计**：初版 6 个用例里有 5 个在把生产代码退回
// `left = right` 后仍然全过（等于没测到东西），而「比展示折叠更窄」这条不变量
// 更是完全没覆盖。现在每个用例都对应一个具体变异体，注释里写明它杀的是哪个；
// 加用例前请先确认它能杀掉某个现有用例杀不掉的变异体，否则只是徒增运行时间。
final class CrossSourceDedupTests: XCTestCase {
    private var dbPath = ""
    private var store: UsageStore!

    override func setUpWithError() throws {
        dbPath = try Fixture.makeDB("xsrcdedup")
        store = try Fixture.store(dbPath)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dbPath)
    }

    /// 指纹一致的一对行：proxy 侧与 session 侧的 app_type / 时间差可配。
    private func insertPair(proxyApp: String, sessionApp: String = "claude",
                            sessionSource: String = "session_log",
                            offset: Int64 = 60, at t: Int64,
                            sessionInput: Int64 = 100) throws {
        try Fixture.insertLog(dbPath, id: "proxy-row", app: proxyApp,
                              model: "claude-sonnet-5", input: 100, output: 20,
                              cacheRead: 10, cacheCreation: 5, createdAt: t,
                              dataSource: "proxy", providerId: "p1")
        try Fixture.insertLog(dbPath, id: "session-row", app: sessionApp,
                              model: "claude-sonnet-5", input: sessionInput, output: 20,
                              cacheRead: 10, cacheCreation: 5, createdAt: t + offset,
                              dataSource: sessionSource)
    }

    private func requestCount(around t: Int64, span: Int64 = 1200) throws -> Int {
        try store.rangeSummaryLogsOnly(UsageFilter(start: t - span, end: t + span)).requests
    }

    // MARK: - 汇总口径

    /// 杀变异体：`left = right`（即整个 v3.19.1 改动被撤销）、以及 left/right 互换。
    /// 这是本轮改动的核心行为，唯一一个撤销生产代码后必挂的用例。
    func testClaudeSessionDedupedAgainstClaudeDesktopProxy() throws {
        let t = Fixture.ts(2026, 6, 10, 12)
        try insertPair(proxyApp: "claude-desktop", at: t)
        XCTAssertEqual(try requestCount(around: t), 1, "session 行应被 claude-desktop 的 proxy 行去重")
    }

    /// 杀变异体：把匹配改成「两侧都按展示口径折叠」（`fold(l)=fold(proxy)`）。
    ///
    /// 这是 `dedupAppTypeMatch` 注释里「比 foldedAppL 更窄」那句话的唯一证据：
    /// 放宽只朝一个方向——`claude` 的 session 行可以匹配 `claude-desktop` 的 proxy 行，
    /// 反过来不成立。两侧都折叠的话下面这组就会被误去重。
    func testDesktopSessionNotDedupedAgainstClaudeProxy() throws {
        let t = Fixture.ts(2026, 6, 10, 12)
        try insertPair(proxyApp: "claude", sessionApp: "claude-desktop", at: t)
        XCTAssertEqual(try requestCount(around: t), 2,
                       "放宽是单向的：claude-desktop 的 session 行不该被 claude 的 proxy 行吞掉")
    }

    /// 杀变异体：整条 app_type 匹配子句被删除（那样任意 app 之间都会互相去重）。
    func testClaudeSessionNotDedupedAgainstUnrelatedAppProxy() throws {
        let t = Fixture.ts(2026, 6, 10, 12)
        try insertPair(proxyApp: "codex", at: t)
        XCTAssertEqual(try requestCount(around: t), 2, "跨无关 app_type 不应去重")
    }

    /// 杀变异体：±600s 窗口常数被改大或改小。
    /// 只断言「601 不去重」是不够的——那只证明窗口 < 601；必须两侧都钉死。
    func testDedupWindowBoundaryIsExactly600Seconds() throws {
        let inside = Fixture.ts(2026, 6, 10, 12)
        try insertPair(proxyApp: "claude-desktop", offset: 600, at: inside)
        XCTAssertEqual(try requestCount(around: inside), 1, "偏移 600s 仍在窗口内，应去重")

        let outside = Fixture.ts(2026, 6, 12, 12)
        try Fixture.insertLog(dbPath, id: "proxy-far", app: "claude-desktop",
                              model: "claude-sonnet-5", input: 100, output: 20,
                              cacheRead: 10, cacheCreation: 5, createdAt: outside,
                              dataSource: "proxy", providerId: "p1")
        try Fixture.insertLog(dbPath, id: "session-far", app: "claude",
                              model: "claude-sonnet-5", input: 100, output: 20,
                              cacheRead: 10, cacheCreation: 5, createdAt: outside + 601,
                              dataSource: "session_log")
        XCTAssertEqual(try requestCount(around: outside), 2, "偏移 601s 已出窗口，不应去重")
    }

    /// 杀变异体：token 指纹比对被削弱（少比一个维度就会误去重）。
    func testDedupRequiresMatchingTokenFingerprint() throws {
        let t = Fixture.ts(2026, 6, 10, 12)
        try insertPair(proxyApp: "claude-desktop", at: t, sessionInput: 101)
        XCTAssertEqual(try requestCount(around: t), 2, "input 差 1 个 token 就不该当成同一笔")
    }

    // MARK: - Tabs 口径（早前三处漏套过滤，Hero 去重而 Tab 不去重 → 同屏自相矛盾）

    /// 杀变异体：`statsWhere` 不套 effectiveUsageFilterL。
    func testProviderStatsDedupsAcrossSources() throws {
        let t = Fixture.ts(2026, 6, 10, 12)
        try insertPair(proxyApp: "claude-desktop", at: t)
        let rows = try store.providerStats(LogQueryFilter(start: t - 1200, end: t + 1200))
        XCTAssertEqual(rows.reduce(0) { $0 + $1.requestCount }, 1,
                       "Provider Stats 必须与 Hero 同口径，否则同一笔钱被拆给两个 provider")
        XCTAssertEqual(rows.count, 1)
    }

    /// 杀变异体：同上（modelStats 与 providerStats 共用 statsWhere，但分别断言更好定位）。
    func testModelStatsDedupsAcrossSources() throws {
        let t = Fixture.ts(2026, 6, 10, 12)
        try insertPair(proxyApp: "claude-desktop", at: t)
        let rows = try store.modelStats(LogQueryFilter(start: t - 1200, end: t + 1200))
        XCTAssertEqual(rows.reduce(0) { $0 + $1.requestCount }, 1)
    }

    /// 杀变异体：`requestLogs` 不套 effectiveUsageFilterL（重复行会直接列在面板上，
    /// 且 total 翻倍导致分页错位）。
    func testRequestLogsDedupsAcrossSources() throws {
        let t = Fixture.ts(2026, 6, 10, 12)
        try insertPair(proxyApp: "claude-desktop", at: t)
        let page = try store.requestLogs(LogQueryFilter(start: t - 1200, end: t + 1200),
                                         page: 0, pageSize: 20)
        XCTAssertEqual(page.total, 1)
        XCTAssertEqual(page.rows.map(\.requestId), ["proxy-row"], "保留 proxy 行，剔除 session 行")
    }

    // MARK: - legacy Codex 代理行（上游 v4.0.7 #7635）

    /// v4.0.7 起 Codex 会话导入会记缓存写入；v3.17.0 之前的代理行（legacy 语义）从来不记，
    /// 写入量恒为 0。两边对不上，旧规则就把同一笔请求算两次。
    /// 杀变异体：缺这条分支（legacy 那对不去重）/ 分支不看 semantics（total 那对被误去重）/
    /// 分支不限 codex_session（gemini 那对被误去重）。
    func testCodexSessionCacheWritesMatchLegacyProxyWithout() throws {
        let t = Fixture.ts(2026, 10, 10, 12)
        let day: Int64 = 86_400
        func pair(_ tag: String, app: String = "codex", source: String = "codex_session",
                  proxySemantics: Int64, at: Int64) throws {
            try Fixture.insertLog(dbPath, id: "proxy-\(tag)", app: app, model: "gpt-5.6",
                                  input: 1000, output: 50, cacheRead: 300, cacheCreation: 0,
                                  createdAt: at, dataSource: "proxy", providerId: "openai",
                                  semantics: proxySemantics)
            try Fixture.insertLog(dbPath, id: "session-\(tag)", app: app, model: "gpt-5.6",
                                  input: 1000, output: 50, cacheRead: 300, cacheCreation: 600,
                                  createdAt: at + 60, dataSource: source, providerId: "_codex_session",
                                  semantics: 1)
        }
        try pair("legacy", proxySemantics: 0, at: t)
        try pair("total", proxySemantics: 1, at: t + day)
        try pair("gemini", app: "gemini", source: "gemini_session", proxySemantics: 0, at: t + 2 * day)

        XCTAssertEqual(try requestCount(around: t), 1, "legacy 代理行的写入量 0 是「没记」，应与会话行去重")
        XCTAssertEqual(try requestCount(around: t + day), 2, "新语义代理行要求写入量一致")
        XCTAssertEqual(try requestCount(around: t + 2 * day), 2, "放宽只针对 codex_session")
    }

    // MARK: - Codex 请求模型别名（上游 v4.0.25 #7643）

    /// Codex 会话日志记的是客户端填的模型别名，代理行的 `model` 是路由映射后的上游模型，两边对不上，
    /// 旧规则把同一笔请求算两次。会话行是 Codex 时，代理行的 `request_model` 等于会话行的模型也算同一笔。
    /// 向量照搬上游 test_matching_proxy_log_matches_codex_request_model_alias /
    /// test_effective_filter_dedups_only_codex_request_model_alias。
    private func insertAliasPair(_ tag: String, app: String = "codex", source: String = "codex_session",
                                 requestModel: String?, sessionModel: String = "GPT-5.6-Sol-JoyBuilder",
                                 proxyStatus: Int = 200, at t: Int64) throws {
        try Fixture.insertLog(dbPath, id: "proxy-\(tag)", app: app, model: "gpt-5.6-sol",
                              input: 100, output: 20, cacheRead: 10, cacheCreation: 0, createdAt: t,
                              dataSource: "proxy", status: proxyStatus, providerId: "provider-1",
                              requestModel: requestModel)
        try Fixture.insertLog(dbPath, id: "session-\(tag)", app: app, model: sessionModel,
                              input: 100, output: 20, cacheRead: 10, cacheCreation: 0, createdAt: t + 60,
                              dataSource: source, providerId: "_\(source)")
    }

    /// 杀变异体：缺这一支（别名那对不去重）/ 比较时不 LOWER 或不 TRIM（第二对前后带空白、大小写不同）。
    func testCodexSessionDedupedAgainstProxyRequestModelAlias() throws {
        let t = Fixture.ts(2026, 11, 2, 12)
        let day: Int64 = 86_400
        try insertAliasPair("plain", requestModel: "gpt-5.6-sol-joybuilder", at: t)
        try insertAliasPair("padded", requestModel: " gpt-5.6-sol-joybuilder ", at: t + day)

        XCTAssertEqual(try requestCount(around: t), 1, "代理行的请求模型就是会话行的模型别名，应去重")
        XCTAssertEqual(try requestCount(around: t + day), 1, "前后空白和大小写不影响匹配")
        let page = try store.requestLogs(LogQueryFilter(start: t - 1200, end: t + 1200), page: 0, pageSize: 20)
        XCTAssertEqual(page.rows.map(\.requestId), ["proxy-plain"], "保留代理行，剔除会话行")
    }

    /// 杀变异体：不判空（空对空那一对被误去重）。`<> 'unknown'` 那一句照上游原样保留，但它拦的情形
    /// （两边都是 unknown）已经被原有的 unknown 分支放行了，去掉它结果不变，没有用例能区分。
    func testAliasBranchIgnoresMissingOrPlaceholderRequestModel() throws {
        let t = Fixture.ts(2026, 11, 2, 12)
        let day: Int64 = 86_400
        for (i, invalid) in [nil, "", "  ", "unknown", " UNKNOWN "].enumerated() {
            let at = t + Int64(i) * day
            try insertAliasPair("invalid\(i)", requestModel: invalid, at: at)
            XCTAssertEqual(try requestCount(around: at), 2, "request_model = \(invalid.map { "'\($0)'" } ?? "NULL") 不能放宽匹配")
        }
        // 会话行的模型也是空的：两边去空白后都是空串，字面上「相等」，只有判空那一句拦得住。
        let blank = t + 10 * day
        try insertAliasPair("blank", requestModel: " ", sessionModel: "", at: blank)
        XCTAssertEqual(try requestCount(around: blank), 2, "空对空不算别名匹配")
    }

    /// 杀变异体：分支不限 `app_type = 'codex'`（app 是 gemini、来源却是 codex_session 的那对被误去重）/
    /// 不限 `codex_session` 来源（app 是 codex 但来源是 session_log 的那对被误去重）/ 不要求代理行成功。
    func testAliasBranchIsCodexSessionOnly() throws {
        let t = Fixture.ts(2026, 11, 2, 12)
        let day: Int64 = 86_400
        try insertAliasPair("gemini", app: "gemini", source: "gemini_session",
                            requestModel: "gpt-5.6-sol-joybuilder", at: t)
        try insertAliasPair("othersource", source: "session_log",
                            requestModel: "gpt-5.6-sol-joybuilder", at: t + day)
        try insertAliasPair("failed", requestModel: "gpt-5.6-sol-joybuilder", proxyStatus: 400, at: t + 2 * day)
        try insertAliasPair("mismatched", app: "gemini", source: "codex_session",
                            requestModel: "gpt-5.6-sol-joybuilder", at: t + 3 * day)

        XCTAssertEqual(try requestCount(around: t), 2, "别名匹配只对 Codex 开")
        XCTAssertEqual(try requestCount(around: t + day), 2, "来源不是 codex_session 不放宽")
        XCTAssertEqual(try requestCount(around: t + 2 * day), 2, "代理行没成功不算同一笔")
        XCTAssertEqual(try requestCount(around: t + 3 * day), 2, "来源是 codex_session 但 app 不是 codex，也不放宽")
    }

    /// Claude 代理把响应里的模型改回客户端请求的模型（上游 v4.0.46 `504736135`，免得客户端丢掉带签名的思考块），会话日志
    /// 记的就是客户端那个名字，代理行的 model 仍是上游真实模型：要按 request_model 才认得出是同一笔。
    /// 代理行自己带 `session:<message_id>` 主键的不放宽——同一请求已经按主键去重了，再放宽会误伤另一条独立的请求。
    /// 向量照搬上游 test_matching_proxy_log_matches_claude_request_model_after_response_rewrite。
    private func insertClaudeAliasPair(_ tag: String, proxyId: String? = nil, requestModel: String?,
                                       sessionApp: String = "claude", sessionSource: String = "session_log",
                                       at t: Int64) throws {
        try Fixture.insertLog(dbPath, id: proxyId ?? "proxy-\(tag)", app: "claude", model: "grok-4.5-build-free",
                              input: 100, output: 20, cacheRead: 10, cacheCreation: 5, createdAt: t,
                              dataSource: "proxy", providerId: "provider-cpa", requestModel: requestModel)
        try Fixture.insertLog(dbPath, id: "session:msg_\(tag)", app: sessionApp, model: "claude-fable-5",
                              input: 100, output: 20, cacheRead: 10, cacheCreation: 5, createdAt: t + 5,
                              dataSource: sessionSource)
    }

    /// 杀变异体：没有 Claude 这一支 / 不看代理行的主键（有 `session:` 前缀的也放宽）/ 不限来源是 session_log /
    /// 不限 app 是 claude / 空的或占位的 request_model 也放宽。
    func testClaudeSessionDedupedAgainstRewrittenResponseModel() throws {
        let t = Fixture.ts(2026, 12, 1, 12)
        let day: Int64 = 86_400
        try insertClaudeAliasPair("rewritten", requestModel: "claude-fable-5", at: t)
        XCTAssertEqual(try requestCount(around: t), 1, "代理行的请求模型就是会话行的模型，应去重")
        for (i, invalid) in [nil, "", "  ", "unknown", " UNKNOWN "].enumerated() {
            let at = t + Int64(i + 1) * day
            try insertClaudeAliasPair("invalid\(i)", requestModel: invalid, at: at)
            XCTAssertEqual(try requestCount(around: at), 2, "request_model = \(invalid.map { "'\($0)'" } ?? "NULL") 不能放宽匹配")
        }
        let native = t + 10 * day
        try insertClaudeAliasPair("other", proxyId: "session:msg_proxied", requestModel: "claude-fable-5", at: native)
        XCTAssertEqual(try requestCount(around: native), 2, "代理行已带消息主键，另一条独立的请求不能算重复")
        let wrongSource = t + 11 * day
        try insertClaudeAliasPair("gem", requestModel: "claude-fable-5", sessionSource: "gemini_session", at: wrongSource)
        XCTAssertEqual(try requestCount(around: wrongSource), 2, "来源不是 session_log 不放宽")
    }

    // MARK: - 网关前缀（上游 v4.0.38 #9249）

    /// 代理行记的模型带网关 / 命名空间前缀（`antigravity/gemini-3.8-flash-high`），Codex 会话日志导入时把前缀剥了，
    /// 两边字面对不上，同一笔请求算两次。比较前两边都去掉最后一个 `/` 及其之前的部分。
    /// 向量照搬上游 test_matching_proxy_log_matches_codex_prefix_model / test_effective_filter_dedups_codex_prefix_model。
    private func insertPrefixPair(_ tag: String, proxyModel: String, requestModel: String?,
                                  sessionModel: String = "gemini-3.8-flash-high", at t: Int64) throws {
        try Fixture.insertLog(dbPath, id: "proxy-\(tag)", app: "codex", model: proxyModel,
                              input: 2_341, output: 228, cacheRead: 116_000, cacheCreation: 0, createdAt: t,
                              dataSource: "proxy", providerId: "provider-cpa", requestModel: requestModel)
        try Fixture.insertLog(dbPath, id: "session-\(tag)", app: "codex", model: sessionModel,
                              input: 2_341, output: 228, cacheRead: 116_000, cacheCreation: 0, createdAt: t + 1,
                              dataSource: "codex_session", providerId: "_codex_session")
    }

    /// 杀变异体：比较前不剥前缀（单级那对不去重）/ 只剥第一段（多级那对不去重）/ 剥完不比模型（不同模型那对被误去重）。
    func testGatewayPrefixIsStrippedBeforeMatching() throws {
        let t = Fixture.ts(2026, 11, 21, 12)
        let day: Int64 = 86_400
        try insertPrefixPair("single", proxyModel: "antigravity/gemini-3.8-flash-high",
                             requestModel: "antigravity/gemini-3.8-flash-high", at: t)
        try insertPrefixPair("multi", proxyModel: "cpa/antigravity/gemini-3.8-flash-high",
                             requestModel: "cpa/antigravity/gemini-3.8-flash-high", at: t + day)
        try insertPrefixPair("other", proxyModel: "antigravity/gemini-3.8-flash-high",
                             requestModel: "antigravity/gemini-3.8-flash-high", sessionModel: "gemini-2.5-pro",
                             at: t + 2 * day)

        XCTAssertEqual(try requestCount(around: t), 1, "剥掉 antigravity/ 后是同一个模型")
        XCTAssertEqual(try requestCount(around: t + day), 1, "多级前缀剥到最后一个 / 之后")
        XCTAssertEqual(try requestCount(around: t + 2 * day), 2, "模型名不同不误伤")
        let page = try store.requestLogs(LogQueryFilter(start: t - 1200, end: t + 1200), page: 0, pageSize: 20)
        XCTAssertEqual(page.rows.map(\.requestId), ["proxy-single"], "保留代理行，剔除会话行")
    }

    /// 代理行的 model 被路由改写了，只能靠 request_model 别名分支认出来：这一支同样先剥前缀。
    /// 上游这组用例里还有多级前缀和 `cpa/unknown` 两个向量：前者和上一个用例杀的是同一个变异体（剥前缀只有一个函数），
    /// 后者拦的情形已经被 unknown 分支放行，去掉 `<> 'unknown'` 结果不变（同 testAliasBranchIgnoresMissingOrPlaceholderRequestModel），
    /// 照本文件的约定不重复加。
    /// 杀变异体：别名分支不剥前缀。
    func testRequestModelAliasIsStrippedToo() throws {
        let t = Fixture.ts(2026, 11, 21, 12)
        try insertPrefixPair("alias", proxyModel: "upstream-routed-model",
                             requestModel: "antigravity/gemini-3.8-flash-high", at: t)
        XCTAssertEqual(try requestCount(around: t), 1, "请求模型剥掉前缀后就是会话行的模型")
    }

    /// 剥完是空串的两边不算相等；`unknown` 先去空白再认（两条都随 #9249 改）。
    /// 别名分支里会话侧的判空（`NULLIF(会话模型,'') IS NOT NULL`）照上游保留，但会话模型剥完是空串时
    /// `LOWER(请求模型) = ''` 本来就不成立，去掉它结果不变，是等价变异体。
    /// 杀变异体：剥完不判空（`gw/` 对空白模型被误去重）/ 代理侧、会话侧的 unknown 判断不去空白（带空白那两对不去重）。
    func testEmptyAfterStrippingNeverMatchesAndUnknownIsTrimmed() throws {
        let t = Fixture.ts(2026, 11, 21, 12)
        let day: Int64 = 86_400
        try insertPrefixPair("empty", proxyModel: "gw/", requestModel: nil, sessionModel: " ", at: t)
        try insertPrefixPair("unknown", proxyModel: " unknown ", requestModel: nil, at: t + day)
        try insertPrefixPair("unknown-session", proxyModel: "gpt-5.6-sol", requestModel: nil, sessionModel: " Unknown ",
                             at: t + 2 * day)

        XCTAssertEqual(try requestCount(around: t), 2, "剥完两边都是空串，不是同一个模型")
        XCTAssertEqual(try requestCount(around: t + day), 1, "代理行模型是 unknown（带空白）照旧放宽")
        XCTAssertEqual(try requestCount(around: t + 2 * day), 1, "会话行模型是 unknown（带空白、大小写不同）照旧放宽")
    }

    /// 旧库没有 request_model 列：过滤器里照写这一列会在 prepare 阶段失败，所有读路径一起挂。
    /// 杀变异体：不看 schema、恒带别名分支。
    func testAliasBranchIsOmittedWhenRequestModelColumnIsMissing() throws {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ccusage-test-norequestmodel-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let schema = Fixture.schema.replacingOccurrences(of: #"\s*request_model TEXT,"#, with: "",
                                                         options: .regularExpression)
        XCTAssertFalse(schema.contains("request_model"), "夹具没去掉 request_model 列")
        try Fixture.exec(path, schema)
        let t = Fixture.ts(2026, 11, 2, 12)
        try Fixture.insertLog(path, id: "proxy-old", app: "codex", model: "gpt-5.6-sol",
                              input: 100, output: 20, cacheRead: 10, createdAt: t,
                              dataSource: "proxy", providerId: "provider-1")
        try Fixture.insertLog(path, id: "session-old", app: "codex", model: "gpt-5.6-sol-joybuilder",
                              input: 100, output: 20, cacheRead: 10, createdAt: t + 60,
                              dataSource: "codex_session", providerId: "_codex_session")

        let legacy = try Fixture.store(path)
        XCTAssertEqual(try legacy.rangeSummaryLogsOnly(UsageFilter(start: t - 1200, end: t + 1200)).requests, 2,
                       "没有 request_model 列时查询照常，模型不同的一对不去重")
    }
}
