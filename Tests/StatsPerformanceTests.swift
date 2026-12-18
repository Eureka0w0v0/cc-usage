import XCTest

// Provider / Model 统计的成功率、速度、首字，以及并入日汇总（对齐 cc-switch v4.0.12 usage_stats.rs
// get_provider_stats / get_model_stats）。主窗口换成 v4 用量页后，表格里的「成功率 / 速度 / 首字」
// 三列就读这些字段。
//
// 用例按「杀变异体」设计：每个用例的注释写明它负责杀哪个变异体。
final class StatsPerformanceTests: XCTestCase {
    private var dbPath = ""
    private var projectsDir = ""
    private var store: UsageStore!
    private let t = Fixture.ts(2026, 10, 10, 12)
    /// 明细行的 input 依次递增，免得跨源去重把会话行当成代理行的重复。
    private var nextInput: Int64 = 1000

    override func setUpWithError() throws {
        dbPath = try Fixture.makeDB("stats-perf")
        projectsDir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ccusage-perf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            atPath: (projectsDir as NSString).appendingPathComponent("proj1"),
            withIntermediateDirectories: true)
        store = UsageStore(path: dbPath,
                           overlay: SessionOverlay(projectsDir: projectsDir, minRefreshInterval: 0),
                           ompOverlay: try Fixture.emptyOmpOverlay())
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dbPath)
        try? FileManager.default.removeItem(atPath: projectsDir)
        Fixture.cleanTempDirs()
    }

    private var window: LogQueryFilter { LogQueryFilter(start: t - 3600, end: t + 3600) }

    private func log(_ id: String, source: String, output: Int64, latency: Int64, firstToken: Int64?,
                     status: Int = 200, app: String = "claude", cost: Double = 1.0) throws {
        nextInput += 1
        try Fixture.insertLog(dbPath, id: id, app: app, model: "claude-sonnet-5", input: nextInput,
                              output: output, cost: cost, createdAt: t, dataSource: source,
                              status: status, providerId: "p1",
                              latencyMs: latency, firstTokenMs: firstToken)
    }

    // MARK: - 速度

    /// 精确速度只认路由记的行（有首字、输出 ≥ 100、生成窗口 = 耗时 − 首字 ≥ 100ms），估算速度只认
    /// 会话日志导入的行（输出 ≥ 200、耗时 ≥ 1s），两组分开累计，边界值都算进去。
    /// 杀变异体：四个门槛任一改成严格大于；精确组不看来源（S1 带了首字会混进来）；
    /// 生成窗口不减首字；估算组不看来源（P2、P5 会混进来）。
    func testSpeedTotalsSplitExactAndEstimatedByEligibility() throws {
        try log("P1", source: "proxy", output: 100, latency: 1100, firstToken: 1000)       // 精确，两个边界
        try log("P2", source: "proxy", output: 500, latency: 1099, firstToken: 1000)       // 生成窗口 99ms
        try log("P3", source: "proxy", output: 99, latency: 3000, firstToken: 1000)        // 输出 99
        try log("P4", source: "proxy", output: 500, latency: 3000, firstToken: nil)        // 没有首字
        try log("P5", source: "proxy", output: 300, latency: 2500, firstToken: 500)        // 精确：300 / 2000ms
        try log("S1", source: "session_log", output: 200, latency: 1000, firstToken: 800)  // 估算，两个边界
        try log("S2", source: "session_log", output: 500, latency: 999, firstToken: nil)   // 耗时 999ms
        try log("S3", source: "session_log", output: 199, latency: 5000, firstToken: nil)  // 输出 199
        try log("S4", source: "session_log", output: 400, latency: 4000, firstToken: nil)  // 估算：400 / 4s

        let perfs = [try XCTUnwrap(store.providerStats(window).first).performance,
                     try XCTUnwrap(store.modelStats(window).first).performance]
        for perf in perfs {
            XCTAssertEqual(perf.speedOutputTokens, 100 + 300)
            XCTAssertEqual(perf.speedGenerationMs, 100 + 2000)
            XCTAssertEqual(perf.estSpeedOutputTokens, 200 + 400)
            XCTAssertEqual(perf.estSpeedDurationMs, 1000 + 4000)
        }
    }

    /// 速度只算成功（2xx）的请求，超过 10,000 tok/s 的样本剔除（整包突发、异常计时），正好等于上限的算进去；精确速度的
    /// 首字不能是负数（上游 d4290287b 的 SPEED_MAX_TPS 与 status / cap 守卫）。
    /// 杀变异体：不看状态码（P2、S2 混进来）/ 不设上限（P3、S3 混进来）/ 上限写成严格小于（P4、S4 被剔除）/
    /// 不看首字正负（P5 混进来）。
    func testSpeedNeedsSuccessAndAtMostTenThousandTokensPerSecond() throws {
        try log("P1", source: "proxy", output: 300, latency: 2500, firstToken: 500)              // 150 tok/s
        try log("P2", source: "proxy", output: 300, latency: 2500, firstToken: 500, status: 500)
        try log("P3", source: "proxy", output: 1001, latency: 1100, firstToken: 1000)            // 10,010 tok/s
        try log("P4", source: "proxy", output: 1000, latency: 1100, firstToken: 1000)            // 正好 10,000
        try log("P5", source: "proxy", output: 300, latency: 2500, firstToken: -5)
        try log("S1", source: "session_log", output: 400, latency: 4000, firstToken: nil)        // 100 tok/s
        try log("S2", source: "session_log", output: 400, latency: 4000, firstToken: nil, status: 499)
        try log("S3", source: "session_log", output: 20_001, latency: 2000, firstToken: nil)     // 10,000.5 tok/s
        try log("S4", source: "session_log", output: 20_000, latency: 2000, firstToken: nil)     // 正好 10,000

        let perfs = [try XCTUnwrap(store.providerStats(window).first).performance,
                     try XCTUnwrap(store.modelStats(window).first).performance]
        for perf in perfs {
            XCTAssertEqual(perf.speedOutputTokens, 300 + 1000)
            XCTAssertEqual(perf.speedGenerationMs, 2000 + 100)
            XCTAssertEqual(perf.estSpeedOutputTokens, 400 + 20_000)
            XCTAssertEqual(perf.estSpeedDurationMs, 4000 + 2000)
        }
    }

    /// 估算首字的中位数同样只取成功的请求（上游 est_first_token_eligible_sql 加了 2xx）。
    /// 杀变异体：估算首字不看状态码（中位数变成 [50, 1000, 3000] 的 1000）。
    func testEstimatedFirstTokenMedianNeedsSuccess() throws {
        try log("s1", source: "session_log", output: 10, latency: 9000, firstToken: 1000)
        try log("s2", source: "session_log", output: 10, latency: 9000, firstToken: 3000)
        try log("s3", source: "session_log", output: 10, latency: 9000, firstToken: 50, status: 500)
        let perfs = [try XCTUnwrap(store.providerStats(window).first).performance,
                     try XCTUnwrap(store.modelStats(window).first).performance]
        for perf in perfs { XCTAssertEqual(perf.estFirstTokenMedianMs, 2000) }
    }

    /// 叠加行（还没入库的会话日志）同一套口径：失败的请求（OMP 的 499 / 500）不进估算速度和估算首字，
    /// 超过 10,000 tok/s 的不进估算速度。
    /// 杀变异体：叠加行不看状态码 / 不设上限（与库里的行口径不一致）。
    func testOverlayRowsFollowTheSameSpeedGuards() {
        func row(_ id: String, output: Int64, latency: Int64, firstToken: Int64?, status: Int64 = 200) -> OverlayRow {
            OverlayRow(requestId: id, model: "m", createdAt: 1, input: 1, output: output, cacheRead: 0, cacheCreation: 0,
                       inputCost: 0, outputCost: 0, cacheReadCost: 0, cacheCreationCost: 0, totalCost: 0,
                       hasStopReason: true, sourceFile: "f", appType: "omp", providerId: "p", providerName: "p",
                       dataSource: "omp_session", latencyMs: latency, firstTokenMs: firstToken, statusCode: status)
        }
        let groups = OverlayStats.group([
            row("ok", output: 400, latency: 4000, firstToken: 1000),
            row("failed", output: 400, latency: 4000, firstToken: 50, status: 499),
            row("burst", output: 20_001, latency: 2000, firstToken: 3000),
            row("edge", output: 20_000, latency: 2000, firstToken: nil),
        ], by: { _ in "k" })
        let g = groups["k"]
        XCTAssertEqual(g?.estOutputTokens, 400 + 20_000)
        XCTAssertEqual(g?.estDurationMs, 4000 + 2000)
        XCTAssertEqual(g?.firstTokens.sorted(), [1000, 3000])
    }

    /// Antigravity（agy_session）和其余会话日志一样走估算口径（上游 v4.0.40 #9858 撤回了 #9788）：它的 output_tokens
    /// 含隐藏思考，首字含第一段可见内容之前的思考时长，扣掉首字只剩很短的流式窗口，速度会虚高几个数量级。
    /// 向量照搬上游 test_agy_session_includes_first_token_in_speed_duration。
    /// 杀变异体：精确速度 / 精确首字把 agy_session 算进去；估算速度 / 估算首字把它排除。
    func testAntigravitySessionsUseEstimatedTimingIncludingFirstToken() throws {
        func session(_ id: String, app: String, model: String, provider: String, source: String,
                     output: Int64, latency: Int64, first: Int64?) throws {
            nextInput += 1
            try Fixture.insertLog(dbPath, id: id, app: app, model: model, input: nextInput, output: output,
                                  createdAt: t, dataSource: source, providerId: provider,
                                  latencyMs: latency, firstTokenMs: first)
        }
        let neon = (app: "agy", model: "gemini-4-neon", provider: "_agy_session", source: "agy_session")
        try session("agy-thinking", app: neon.app, model: neon.model, provider: neon.provider, source: neon.source,
                    output: 12_000, latency: 100_000, first: 99_850)
        try session("agy-short", app: neon.app, model: neon.model, provider: neon.provider, source: neon.source,
                    output: 150, latency: 38_000, first: 36_500)    // 输出 < 200，不进估算速度
        try session("agy-untimed", app: neon.app, model: neon.model, provider: neon.provider, source: neon.source,
                    output: 1_000, latency: 0, first: nil)          // 没有计时
        try session("codex-est", app: "codex", model: "gpt-5.4", provider: "_codex_session", source: "codex_session",
                    output: 500, latency: 10_000, first: 3_300)

        let providers = try store.providerStats(window)
        let agyPerf = try XCTUnwrap(providers.first { $0.providerId == "_agy_session" }).performance
        let modelPerf = try XCTUnwrap(store.modelStats(window).first { $0.model == "gemini-4-neon" }).performance
        for perf in [agyPerf, modelPerf] {
            XCTAssertEqual(perf.speedOutputTokens, 0)
            XCTAssertEqual(perf.speedGenerationMs, 0)
            XCTAssertNil(perf.firstTokenMedianMs)
            XCTAssertEqual(perf.estSpeedOutputTokens, 12_000)
            XCTAssertEqual(perf.estSpeedDurationMs, 100_000, "分母是整段耗时（120 tok/s），不是扣掉首字后的 150ms")
            XCTAssertEqual(perf.estFirstTokenMedianMs, 68_175, "有首字的两条取平均")
        }
        let codexPerf = try XCTUnwrap(providers.first { $0.providerId == "_codex_session" }).performance
        XCTAssertEqual(codexPerf.estSpeedOutputTokens, 500)
        XCTAssertEqual(codexPerf.estSpeedDurationMs, 10_000)
        XCTAssertEqual(codexPerf.estFirstTokenMedianMs, 3_300)
    }

    // MARK: - 首字中位数

    /// 精确首字取路由的成功行，估算首字取会话日志导入、推出了首字的行；按 (供应商, 应用) 分开取中位数，
    /// 奇数个取中间，偶数个取中间两个的整除平均。
    /// 杀变异体：不看状态码（失败的 50ms 混进来，中位数变 150）；偶数取上中位（3000）或下中位（1000）；
    /// 分组键不带应用（desktop 的 9000 混进来）；精确、估算混在一起取（供应商表、模型表各一处）。
    func testFirstTokenMediansPerProviderAndApp() throws {
        try log("e1", source: "proxy", output: 10, latency: 900, firstToken: 300)
        try log("e2", source: "proxy", output: 10, latency: 900, firstToken: 100)
        try log("e3", source: "proxy", output: 10, latency: 900, firstToken: 200)
        try log("e4", source: "proxy", output: 10, latency: 900, firstToken: 50, status: 500)
        try log("s1", source: "session_log", output: 10, latency: 9000, firstToken: 1000)
        try log("s2", source: "session_log", output: 10, latency: 9000, firstToken: 3000)
        try log("s3", source: "session_log", output: 10, latency: 9000, firstToken: nil)
        try log("d1", source: "proxy", output: 10, latency: 9900, firstToken: 9000, app: "claude-desktop")

        let rows = try store.providerStats(
            LogQueryFilter(start: t - 3600, end: t + 3600, appType: "claude"))
        let code = try XCTUnwrap(rows.first { $0.appType == "claude" })
        let desktop = try XCTUnwrap(rows.first { $0.appType == "claude-desktop" })
        XCTAssertEqual(code.performance.firstTokenMedianMs, 200)
        XCTAssertEqual(code.performance.estFirstTokenMedianMs, 2000)
        XCTAssertEqual(desktop.performance.firstTokenMedianMs, 9000)
        XCTAssertNil(desktop.performance.estFirstTokenMedianMs)

        // 模型表同一套口径：只有一个模型，「Claude」筛选把 desktop 那行也折叠进来
        let model = try XCTUnwrap(store.modelStats(
            LogQueryFilter(start: t - 3600, end: t + 3600, appType: "claude")).first)
        XCTAssertEqual(model.performance.firstTokenMedianMs, 250, "100、200、300、9000 的中位数")
        XCTAssertEqual(model.performance.estFirstTokenMedianMs, 2000)
    }

    /// 模型表按有效计价模型分组（pricing_model 优先），并带成功率（v4 前端必填，缺了切到模型页签会白屏）。
    /// 杀变异体：中位数按原始 model 分组（别名那行对不上，变成 600）；成功率漏了失败行或没乘 100。
    func testModelStatsCarrySuccessRateAndMediansByEffectiveModel() throws {
        try Fixture.insertLog(dbPath, id: "m1", model: "alias-a", input: 1, output: 10, cost: 1,
                              createdAt: t, dataSource: "proxy", providerId: "p1",
                              pricingModel: "claude-sonnet-5", latencyMs: 900, firstTokenMs: 400)
        try Fixture.insertLog(dbPath, id: "m2", model: "claude-sonnet-5", input: 2, output: 10, cost: 1,
                              createdAt: t, dataSource: "proxy", status: 500, providerId: "p1",
                              latencyMs: 900, firstTokenMs: 100)
        try Fixture.insertLog(dbPath, id: "m3", model: "claude-sonnet-5", input: 3, output: 10, cost: 1,
                              createdAt: t, dataSource: "proxy", providerId: "p1",
                              latencyMs: 900, firstTokenMs: 600)

        let row = try XCTUnwrap(store.modelStats(window).first)
        XCTAssertEqual(row.model, "claude-sonnet-5")
        XCTAssertEqual(row.requestCount, 3)
        XCTAssertEqual(row.successRate, 200.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(row.performance.firstTokenMedianMs, 500, "400 与 600 的中位数；m2 失败不算")
    }

    // MARK: - 日汇总

    /// 区间覆盖到的整日 rollup 并进来：请求数、Tokens、成本、成功数、耗时（按请求数加权）都加，
    /// 速度只看明细。并完之后各行加起来等于顶部总数。
    /// 杀变异体：不并 rollup；rollup 的成功数没并；rollup 耗时没按请求数加权（变成 444）；
    /// rollup 混进速度。
    func testStatsMergeRollupsWithinWholeDays() throws {
        try Fixture.insertLog(dbPath, id: "d", input: 50, output: 300, cost: 1.0, createdAt: t,
                              dataSource: "proxy", providerId: "p1", latencyMs: 2500, firstTokenMs: 500)
        try Fixture.insertRollup(dbPath, date: "2026-10-08", requests: 8, input: 1000, output: 100,
                                 cost: 4.0, successes: 7, providerId: "p1", avgLatencyMs: 1500)
        try Fixture.insertRollup(dbPath, date: "2026-10-01", requests: 5, input: 1, cost: 9.0,
                                 providerId: "p1")
        let f = LogQueryFilter(start: Fixture.ts(2026, 10, 8), end: t + 3600)

        let p = try XCTUnwrap(store.providerStats(f, calendar: Fixture.cal).first)
        XCTAssertEqual(p.requestCount, 9)
        XCTAssertEqual(p.totalTokens, (50 + 300) + (1000 + 100))
        XCTAssertEqual(p.totalCost, 5.0, accuracy: 1e-9)
        XCTAssertEqual(p.successRate, 800.0 / 9.0, accuracy: 1e-9)
        XCTAssertEqual(p.avgLatencyMs, (2500 + 1500 * 8) / 9)
        XCTAssertEqual(p.performance.speedOutputTokens, 300)
        XCTAssertEqual(p.performance.speedGenerationMs, 2000)

        let m = try XCTUnwrap(store.modelStats(f, calendar: Fixture.cal).first)
        XCTAssertEqual(m.requestCount, 9)
        XCTAssertEqual(m.totalCost, 5.0, accuracy: 1e-9)
        XCTAssertEqual(m.avgCostPerRequest, 5.0 / 9.0, accuracy: 1e-9)
        XCTAssertEqual(m.successRate, 800.0 / 9.0, accuracy: 1e-9)

        let hero = try store.rangeSummary(UsageFilter(start: f.start, end: f.end), calendar: Fixture.cal)
        XCTAssertEqual(hero.requests, 9, "前提：Hero 本来就并 rollup，现在两边对得上")
    }

    // MARK: - 叠加层

    /// 还没入库的叠加行计入请求数和成功率；这一行的日志没有对话链、估不出计时，就不进速度、首字。
    /// （2026-10-16 起叠加行按上游规则估计时，估得出来的会并进去，见下一个用例。）
    /// 杀变异体：叠加行按失败计（成功率 50%）；没有计时的叠加行也混进估算速度。
    func testOverlayRowsWithoutTimingStayOutOfPerformance() throws {
        try Fixture.insertLog(dbPath, id: "session:db1", input: 10, output: 400, cost: 1.0,
                              createdAt: t, dataSource: "session_log", providerId: "_session",
                              latencyMs: 4000, firstTokenMs: 1200)
        let line = #"{"type":"assistant","sessionId":"s1","timestamp":"2026-10-10T03:00:30Z","message":{"id":"ov1","stop_reason":"end_turn","model":"claude-sonnet-5","usage":{"input_tokens":5,"output_tokens":500}}}"#
        try (line + "\n").write(
            toFile: ((projectsDir as NSString).appendingPathComponent("proj1") as NSString)
                .appendingPathComponent("s.jsonl"),
            atomically: true, encoding: .utf8)

        let p = try XCTUnwrap(store.providerStats(window).first)
        XCTAssertEqual(p.requestCount, 2, "前提：叠加行确实并进来了")
        XCTAssertEqual(p.successRate, 100, accuracy: 1e-9)
        XCTAssertEqual(p.performance.estSpeedOutputTokens, 400)
        XCTAssertEqual(p.performance.estSpeedDurationMs, 4000)
        XCTAssertEqual(p.performance.estFirstTokenMedianMs, 1200)

        let m = try XCTUnwrap(store.modelStats(window).first)
        XCTAssertEqual(m.requestCount, 2)
        XCTAssertEqual(m.successRate, 100, accuracy: 1e-9)
        XCTAssertEqual(m.performance.estSpeedOutputTokens, 400)
    }

    /// 估出了计时的叠加行（非路由来源，一律按估算口径）：够门槛的（输出 ≥ 200、耗时 ≥ 1s）进估算速度，
    /// 推出了首字的和库内行合在一起取中位数，耗时一律进平均耗时。只有叠加行的新分组也要带上这些值。
    ///   库内 db1：输出 400、耗时 4000、首字 1200
    ///   叠加 ov1：思考块开头，输出 900、耗时 5000、首字 2000
    ///   叠加 ov2：工具调用开头，输出 150（不够估算速度的门槛）、耗时 3000、没有首字
    ///   叠加 ov3：另一个模型（claude-haiku-5），输出 900、耗时 4000、首字 3000
    /// 杀变异体：叠加行不进估算速度（供应商 400 / 4000）；叠加行不看门槛（ov2 混进来）；叠加行的首字不并进
    /// 中位数（1200）；新分组不带速度、首字；平均耗时还按 0 折算叠加行（1000）。
    func testOverlayTimingJoinsEstimatedSpeedMediansAndLatency() throws {
        try Fixture.insertLog(dbPath, id: "session:db1", input: 10, output: 400, cost: 1.0,
                              createdAt: t, dataSource: "session_log", providerId: "_session",
                              latencyMs: 4000, firstTokenMs: 1200)
        let lines = [
            ClaudeLog.chain("user", 1, parent: nil, "2026-10-10T03:00:00.000Z"),
            ClaudeLog.thinking("ov1", 2, parent: 1, "2026-10-10T03:00:05.000Z", durationMs: 3000,
                               model: "claude-sonnet-5"),
            ClaudeLog.chain("user", 3, parent: nil, "2026-10-10T03:01:00.000Z"),
            ClaudeLog.block("ov2", 4, parent: 3, index: 0, "2026-10-10T03:01:03.000Z", output: 150,
                            model: "claude-sonnet-5"),
            ClaudeLog.chain("user", 5, parent: nil, "2026-10-10T03:02:00.000Z"),
            ClaudeLog.thinking("ov3", 6, parent: 5, "2026-10-10T03:02:04.000Z", durationMs: 1000,
                               model: "claude-haiku-5"),
        ]
        try (lines.joined(separator: "\n") + "\n").write(
            toFile: ((projectsDir as NSString).appendingPathComponent("proj1") as NSString)
                .appendingPathComponent("s.jsonl"),
            atomically: true, encoding: .utf8)

        let p = try XCTUnwrap(store.providerStats(window).first)
        XCTAssertEqual(p.requestCount, 4, "前提：三条叠加行都并进了同一个供应商分组")
        XCTAssertEqual(p.performance.estSpeedOutputTokens, 400 + 900 + 900)
        XCTAssertEqual(p.performance.estSpeedDurationMs, 4000 + 5000 + 4000)
        XCTAssertEqual(p.performance.estFirstTokenMedianMs, 2000, "[1200, 2000, 3000] 的中位数")
        XCTAssertEqual(p.avgLatencyMs, (4000 + 5000 + 3000 + 4000) / 4)

        let models = Dictionary(uniqueKeysWithValues: try store.modelStats(window).map { ($0.model, $0) })
        let sonnet = try XCTUnwrap(models["claude-sonnet-5"])
        XCTAssertEqual(sonnet.requestCount, 3)
        XCTAssertEqual(sonnet.performance.estSpeedOutputTokens, 400 + 900)
        XCTAssertEqual(sonnet.performance.estSpeedDurationMs, 4000 + 5000)
        XCTAssertEqual(sonnet.performance.estFirstTokenMedianMs, (1200 + 2000) / 2)
        let haiku = try XCTUnwrap(models["claude-haiku-5"], "只有叠加行的新分组")
        XCTAssertEqual(haiku.performance.estSpeedOutputTokens, 900)
        XCTAssertEqual(haiku.performance.estSpeedDurationMs, 4000)
        XCTAssertEqual(haiku.performance.estFirstTokenMedianMs, 3000)
    }

    /// 库里还没有这个供应商的任何行（cc-switch 一直没开的常态），Providers 表那一行全由叠加行组成：
    /// 同样要带上估算速度、估算首字和平均耗时。
    /// 杀变异体：只有叠加行的供应商分组不带速度 / 首字 / 平均耗时（→ 0 / nil / 0）。
    func testOverlayOnlyProviderCarriesPerformance() throws {
        let lines = [
            ClaudeLog.chain("user", 1, parent: nil, "2026-10-10T03:00:00.000Z"),
            ClaudeLog.thinking("ov1", 2, parent: 1, "2026-10-10T03:00:05.000Z", durationMs: 3000,
                               model: "claude-sonnet-5"),
        ]
        try (lines.joined(separator: "\n") + "\n").write(
            toFile: ((projectsDir as NSString).appendingPathComponent("proj1") as NSString)
                .appendingPathComponent("s.jsonl"),
            atomically: true, encoding: .utf8)

        let p = try XCTUnwrap(store.providerStats(window).first)
        XCTAssertEqual(p.providerId, "_session")
        XCTAssertEqual(p.requestCount, 1)
        XCTAssertEqual(p.successRate, 100, accuracy: 1e-9)
        XCTAssertEqual(p.avgLatencyMs, 5000)
        XCTAssertEqual(p.performance.estSpeedOutputTokens, 900)
        XCTAssertEqual(p.performance.estSpeedDurationMs, 5000)
        XCTAssertEqual(p.performance.estFirstTokenMedianMs, 2000)
    }
}
