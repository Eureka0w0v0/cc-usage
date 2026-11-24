import XCTest
import SQLite3

// 供应商 / 模型统计「命中率」一列的分子分母（上游 v4.0.40 a9b43b892）：
//   cacheReadTokens      = 缓存命中之和
//   cacheableInputTokens = 新增输入 + 缓存写入 + 缓存命中之和（新增输入按行 input_token_semantics 归一，与指标卡同口径）
// 明细、整日 rollup、未入库的叠加行（新增输入 = input）都算。同价推理档合并时相加的纯函数部分见 ModelStatsMergeTests。
final class StatsCacheHitTests: XCTestCase {
    private var paths: [String] = []
    private let cal = Fixture.cal
    private let t = Fixture.ts(2026, 6, 10, 12)

    private final class Fake: PendingUsageSource {
        let rows: [OverlayRow]
        init(_ rows: [OverlayRow]) { self.rows = rows }
        func pendingRows(db: OpaquePointer) -> [OverlayRow] { rows }
    }

    override func tearDownWithError() throws {
        for p in paths { try? FileManager.default.removeItem(atPath: p) }
        Fixture.cleanTempDirs()
    }

    private func overlayRow(_ id: String, provider: String, app: String, model: String,
                            input: Int64, read: Int64, creation: Int64) -> OverlayRow {
        var r = OverlayRow(requestId: id, model: model, createdAt: t + 60, input: input, output: 1,
                           cacheRead: read, cacheCreation: creation, inputCost: 0, outputCost: 0, cacheReadCost: 0,
                           cacheCreationCost: 0, totalCost: 0, hasStopReason: true, sourceFile: "f")
        r.providerId = provider
        r.appType = app
        return r
    }

    /// 三种 semantics 的明细 + legacy 口径的 rollup + 叠加行（并进已有分组的、自成一组的）。
    /// 杀变异体：新增输入不归一（用 input 原值）/ 漏了缓存写入或缓存命中 / rollup 侧不算 / 叠加行不算或漏了
    /// 只有叠加行的分组 / 读列错位（分子分母对调）。
    func testTotalsNormalizeFreshInputAcrossDetailsRollupsAndOverlay() throws {
        let path = try Fixture.makeDB("cache-hit")
        paths.append(path)
        // Claude：input 不含缓存，新增输入 = input → 100 + 50 + 900
        try Fixture.insertLog(path, id: "c1", input: 100, output: 1, cacheRead: 900, cacheCreation: 50,
                              createdAt: t, providerId: "p-claude")
        // Codex legacy（0）：input 含缓存命中 → 新增 1000 − 600 = 400；可缓存 400 + 0 + 600
        try Fixture.insertLog(path, id: "x0", app: "codex", model: "gpt-5.6-sol", input: 1_000, output: 1, cacheRead: 600,
                              createdAt: t, dataSource: "codex_session", providerId: "p-codex", semantics: 0)
        // Codex total（1）：input 还含缓存写入 → 新增 1000 − 300 − 200 = 500；可缓存 500 + 200 + 300
        try Fixture.insertLog(path, id: "x1", app: "codex", model: "gpt-5.6-sol", input: 1_000, output: 2, cacheRead: 300,
                              cacheCreation: 200, createdAt: t + 1, dataSource: "codex_session", providerId: "p-codex",
                              semantics: 1)
        // fresh（2）：原样 → 400 + 0 + 100
        try Fixture.insertLog(path, id: "x2", app: "codex", model: "gpt-5.6-sol", input: 400, output: 3, cacheRead: 100,
                              createdAt: t + 2, dataSource: "codex_session", providerId: "p-codex", semantics: 2)
        // rollup（legacy codex）：新增 500 − 200 = 300；可缓存 300 + 0 + 200
        try Fixture.insertRollup(path, date: "2026-06-05", app: "codex", model: "gpt-5.6-sol", requests: 2, input: 500,
                                 cacheRead: 200, semantics: 0, providerId: "p-codex")
        let store = UsageStore(path: path, sources: [Fake([
            overlayRow("ov-claude", provider: "p-claude", app: "claude", model: "claude-sonnet-5", input: 10, read: 90, creation: 5),
            overlayRow("ov-omp", provider: "p-omp", app: "omp", model: "deepseek-v4.1-flash", input: 20, read: 80, creation: 0),
        ])])

        let providers = try store.providerStats(LogQueryFilter(), calendar: cal)
        func provider(_ id: String) throws -> CacheTotals { try XCTUnwrap(providers.first { $0.providerId == id }).cache }
        XCTAssertEqual(try provider("p-claude"), CacheTotals(readTokens: 900 + 90, cacheableInputTokens: 1_050 + 105))
        XCTAssertEqual(try provider("p-codex"), CacheTotals(readTokens: 600 + 300 + 100 + 200,
                                                            cacheableInputTokens: 1_000 + 1_000 + 500 + 500))
        XCTAssertEqual(try provider("p-omp"), CacheTotals(readTokens: 80, cacheableInputTokens: 100), "只有叠加行的分组")

        let models = try store.modelStats(LogQueryFilter(), calendar: cal)
        func model(_ id: String) throws -> CacheTotals { try XCTUnwrap(models.first { $0.model == id }).cache }
        XCTAssertEqual(try model("claude-sonnet-5"), try provider("p-claude"))
        XCTAssertEqual(try model("gpt-5.6-sol"), try provider("p-codex"))
        XCTAssertEqual(try model("deepseek-v4.1-flash"), try provider("p-omp"))
    }

    /// schema <13 的旧库没有 semantics 列：codex 按旧规则只减缓存命中，且 input 比缓存命中还小时不减。
    /// 杀变异体：旧库也用 v13 表达式（缺列，prepare 失败）。
    func testLegacyDatabaseUsesLegacyFreshInput() throws {
        let path = try Fixture.makeLegacyDB("cache-hit-legacy")
        paths.append(path)
        try Fixture.insertLog(path, id: "l1", app: "codex", model: "gpt-5.6-sol", input: 1_000, output: 1, cacheRead: 600,
                              cacheCreation: 100, createdAt: t, dataSource: "codex_session", providerId: "p-codex")
        try Fixture.insertLog(path, id: "l2", app: "codex", model: "gpt-5.6-sol", input: 100, output: 2, cacheRead: 300,
                              createdAt: t + 1, dataSource: "codex_session", providerId: "p-codex")
        let store = try Fixture.store(path)
        let expected = CacheTotals(readTokens: 900, cacheableInputTokens: (400 + 100 + 600) + (100 + 0 + 300))
        XCTAssertEqual(try XCTUnwrap(store.providerStats(LogQueryFilter(), calendar: cal).first).cache, expected)
        XCTAssertEqual(try XCTUnwrap(store.modelStats(LogQueryFilter(), calendar: cal).first).cache, expected)
    }

    /// 没有可缓存输入时两个都是 0（前端显示「—」）；SQL 读出来是负数（坏数据）时按 0（同上游 `.max(0)`）。
    /// 杀变异体：读出时不夹到 0。
    func testNoCacheableInputIsZeroAndNegativeSumsClampToZero() throws {
        let path = try Fixture.makeDB("cache-hit-zero")
        paths.append(path)
        try Fixture.insertLog(path, id: "z1", output: 500, createdAt: t, providerId: "p-output-only")
        try Fixture.insertLog(path, id: "n1", app: "codex", model: "gpt-5.4", cacheRead: -50, createdAt: t + 1,
                              dataSource: "codex_session", providerId: "p-bad", semantics: 2)
        let store = try Fixture.store(path)
        let providers = try store.providerStats(LogQueryFilter(), calendar: cal)
        XCTAssertEqual(try XCTUnwrap(providers.first { $0.providerId == "p-output-only" }).cache, CacheTotals())
        XCTAssertEqual(try XCTUnwrap(providers.first { $0.providerId == "p-bad" }).cache, CacheTotals())
        let bad = try XCTUnwrap(store.modelStats(LogQueryFilter(), calendar: cal).first { $0.model == "gpt-5.4" })
        XCTAssertEqual(bad.cache, CacheTotals())
    }
}
