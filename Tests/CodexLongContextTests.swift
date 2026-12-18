import XCTest

// Codex 长上下文价（上游 v4.0.53 `fe60b3a3e` 的 codex_pricing.rs）：支持分档的 8 个 GPT-6 型号，一次请求的输入超过
// 272,000 token（含缓存）时，输入和缓存按 2 倍、输出按 1.5 倍计，整条请求一起按高价算。只影响我们现场补算的零成本行；
// cc-switch 已经定好价的行不动。Fast 的 2 倍上游记在 cost_multiplier 里，照倍率算就是了，这里不重复。
final class CodexLongContextTests: XCTestCase {
    private var dbPath = ""
    private var store: UsageStore!
    private let t = Fixture.ts(2026, 12, 15, 12)

    override func setUpWithError() throws {
        dbPath = try Fixture.makeDB("codexlong")
        store = try Fixture.store(dbPath)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dbPath)
        Fixture.cleanTempDirs()
    }

    /// 负责杀的变异体：名单漏了型号 / 不剥推理档和日期 / 自定义后缀也算。
    func testOnlyTheListedModelsHaveTiers() {
        for id in ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-astra",
                   "gpt-6-sol", "gpt-6-luna", "OpenAI/GPT-6.1-SOL@HIGH", "gpt-6.2-astra-2026-07-01", "gpt-6-sol-xhigh"] {
            XCTAssertTrue(CodexLongContext.supportsTiers(id), id)
        }
        for id in ["gpt-6.3-astra-custom", "gpt-5.6-sol", "gpt-6", "claude-opus-5-5", ""] {
            XCTAssertFalse(CodexLongContext.supportsTiers(id), id)
        }
    }

    private func cost(app: String = "codex", model: String = "gpt-6.3-astra", input: Int64, cacheRead: Int64 = 0,
                      cacheCreation: Int64 = 0, output: Int64 = 1000, pricingModel: String? = nil,
                      _ tag: String) throws -> (hero: Double, row: RequestLogRow) {
        try Fixture.insertLog(dbPath, id: tag, app: app, model: model, input: input, output: output, cacheRead: cacheRead,
                              cacheCreation: cacheCreation, cost: 0, createdAt: t, dataSource: "codex_session",
                              providerId: "_codex_session", semantics: 1, pricingModel: pricingModel)
        let row = try XCTUnwrap(store.requestDetail(tag))
        let hero = try store.rangeSummaryLogsOnly(UsageFilter(start: t - 60, end: t + 60)).cost
        try Fixture.exec(dbPath, "DELETE FROM proxy_request_logs")
        return (hero, row)
    }

    /// gpt-6.3-astra 8 / 40 / 0.40 / 10；272,001 输入里 200,000 命中缓存、2,001 写入缓存、70,000 新输入，输出 1,000。
    /// 高价：70000×16 + 200000×0.8 + 2001×20 + 1000×60 = 1,380,020 → $1.38002。
    /// 负责杀的变异体：不加价 / 输出也按 2 倍 / 缓存不加价 / 用新输入（不是总输入）比门槛 / 汇总和明细只改一边。
    func testRequestOverTheThresholdIsBilledAtTheLongContextRate() throws {
        let over = try cost(input: 272_001, cacheRead: 200_000, cacheCreation: 2_001, "over")
        XCTAssertEqual(over.hero, 1.38002, accuracy: 1e-9)
        XCTAssertEqual(over.row.totalCostUsd, "1.380020", "明细那一行和汇总必须是同一个数")
        XCTAssertEqual(over.row.inputCostUsd, "1.120000")
        XCTAssertEqual(over.row.cacheReadCostUsd, "0.160000")
        XCTAssertEqual(over.row.cacheCreationCostUsd, "0.040020")
        XCTAssertEqual(over.row.outputCostUsd, "0.060000")
    }

    /// 正好 272,000 还是标准价。负责杀的变异体：`>` 写成 `>=`。
    func testExactlyTheThresholdStaysStandard() throws {
        let at = try cost(input: 272_000, output: 0, "at")
        XCTAssertEqual(at.hero, 2.176, accuracy: 1e-9)
        XCTAssertEqual(at.row.totalCostUsd, "2.176000")
    }

    /// 汇总（SQL）和明细（Swift）各有一份判断，两边都要查。
    /// 负责杀的变异体：任一边不看 app_type / 不看型号 / 用 model 而不是实际计价模型判断。
    func testOtherAppsAndModelsStayStandard() throws {
        for (label, billed, expected) in [
            ("别的应用", try cost(app: "opencode", input: 300_000, output: 0, "app"), 2.4),
            ("没有分档的型号", try cost(model: "gpt-5.6-sol", input: 300_000, output: 0, "model"), 1.5),
            ("计价模型是支持分档的那个", try cost(model: "my-alias", input: 300_000, output: 0, pricingModel: "gpt-6.3-astra", "pm"), 4.8),
        ] {
            XCTAssertEqual(billed.hero, expected, accuracy: 1e-9, "汇总：\(label)")
            XCTAssertEqual(try XCTUnwrap(Double(billed.row.totalCostUsd)), expected, accuracy: 1e-6, "明细：\(label)")
        }
    }

    /// 带推理档后缀的写法（内置表没有单独的行，靠候选链查到基础价）在汇总 SQL 里也要认得出分档。
    /// 负责杀的变异体：预解析的别名行没带分档标记（汇总按标准价、明细按高价）。
    func testAliasRowsKeepTheTierFlagInTheSummary() throws {
        let alias = try cost(model: "openai/gpt-6.3-astra-2026-12-01", input: 300_000, output: 0, "alias")
        XCTAssertEqual(alias.hero, 4.8, accuracy: 1e-9)
        XCTAssertEqual(alias.row.totalCostUsd, "4.800000")
    }

    /// 日汇总是一天的合计，不是一次请求：合计超过门槛也按标准价。负责杀的变异体：rollup 侧也套长上下文价。
    func testDailyRollupsAreNeverLongContext() throws {
        try Fixture.insertRollup(dbPath, date: "2026-11-01", app: "codex", model: "gpt-6.3-astra", requests: 50,
                                 input: 1_000_000, semantics: 2)
        let s = try store.rangeSummary(UsageFilter(start: Fixture.ts(2026, 11, 1), end: Fixture.ts(2026, 11, 1, 23, 59, 59)),
                                       calendar: Fixture.cal)
        XCTAssertEqual(s.cost, 8, accuracy: 1e-9)
    }

    /// 库里已有的正成本原样保留。负责杀的变异体：给已定价的行也加价。
    func testStoredCostsAreKept() throws {
        try Fixture.insertLog(dbPath, id: "priced", app: "codex", model: "gpt-6.3-astra", input: 300_000, cost: 0.5,
                              createdAt: t, dataSource: "codex_session", providerId: "_codex_session", semantics: 1)
        XCTAssertEqual(try store.rangeSummaryLogsOnly(UsageFilter(start: t - 60, end: t + 60)).cost, 0.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(store.requestDetail("priced")).totalCostUsd, "0.5")
    }
}
