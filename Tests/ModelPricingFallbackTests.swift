import XCTest
import SQLite3

// 内置定价兜底：cc-switch 的 seed 还没收录新模型时（例如 Opus 5 发布后、上游
// v3.18.0 仍未收录），它入库会把成本写成 0，面板显示「未定价」。ModelPricing
// 让 CC Usage 用内置表现场补算，不必干等上游——本组用例锁住这个行为，以及
// 「库里已有的价永远优先」这条底线。
final class ModelPricingFallbackTests: XCTestCase {
    private var dbPath = ""
    private var store: UsageStore!
    private let cal = Fixture.cal

    // Opus 5：$5 / $25 / $0.50 / $6.25 每百万 token
    private let inTok: Int64 = 1_000
    private let outTok: Int64 = 2_000
    private let crTok: Int64 = 100_000
    private let ccTok: Int64 = 10_000
    /// 1000×5 + 2000×25 + 100000×0.5 + 10000×6.25，再 ÷1e6
    private let expected = 0.005 + 0.05 + 0.05 + 0.0625

    override func setUpWithError() throws {
        dbPath = try Fixture.makeDB("pricing-fallback")
        store = try Fixture.store(dbPath)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dbPath)
    }

    // MARK: - 内置表查找

    func testBuiltinTableHasOpus5() throws {
        let row = try XCTUnwrap(ModelPricing.lookup("claude-opus-5"))
        XCTAssertEqual(row.input, 5)
        XCTAssertEqual(row.output, 25)
        XCTAssertEqual(row.cacheRead, 0.5)
        XCTAssertEqual(row.cacheCreation, 6.25)
    }

    func testLookupNormalizesVariants() throws {
        // [1m] 上下文标记：Opus 5 的 1M 上下文无溢价，命中同一行
        XCTAssertEqual(ModelPricing.lookup("claude-opus-5[1m]")?.output, 25)
        // 命名空间前缀 / 大小写
        XCTAssertEqual(ModelPricing.lookup("anthropic.claude-opus-5")?.output, 25)
        XCTAssertEqual(ModelPricing.lookup("openrouter/anthropic/claude-opus-5")?.output, 25)
        // 未知模型不瞎猜
        XCTAssertNil(ModelPricing.lookup("totally-unknown-model"))
        XCTAssertNil(ModelPricing.lookup("unknown"))
    }

    // Fable 5.1（2026-09-01 发布）：缓存读是 0.025x = $0.25，不是 Fable 5 的 $1。
    // 照抄 fable-5 行会把缓存读多算 4 倍——Claude Code 会话九成以上 token 是缓存读。
    // 负责杀的变异体：删掉 localExtras 里的 fable-5-1 行 / 把 0.25 抄成 1。
    func testBuiltinTableHasFable51WithQuarterCacheRead() throws {
        let row = try XCTUnwrap(ModelPricing.lookup("claude-fable-5-1"))
        XCTAssertEqual(row.input, 10)
        XCTAssertEqual(row.output, 50)
        XCTAssertEqual(row.cacheRead, 0.25)
        XCTAssertEqual(row.cacheCreation, 12.5)
        XCTAssertEqual(ModelPricing.lookup("claude-fable-5-1[1m]")?.cacheRead, 0.25)
        XCTAssertEqual(ModelPricing.lookup("anthropic/claude-fable-5-1")?.cacheRead, 0.25)
        XCTAssertEqual(ModelPricing.lookup("claude-mythos-5-1")?.cacheRead, 0.25)
        // 5-1 不是日期尾，不能被归一成 fable-5 再按 $1 计缓存读
        XCTAssertNotEqual(ModelPricing.lookup("claude-fable-5-1")?.cacheRead,
                          ModelPricing.lookup("claude-fable-5")?.cacheRead)
    }

    // Fable 5.2 / Mythos 5.2：2026-11-10 对照官方定价页核过——$8 / $40，比 5.1 便宜两成。
    // 缓存读 0.025x = $0.20：不是常规 0.1x 的 $0.80，也不是 5.1 的 $0.25；缓存写 1.25x = $10
    //（$16 是 1 小时档，本表只有 5 分钟一列）。Fable 5.2 上游 v4.0.30 收录（#9426，同价）后改由生成区提供；
    // Mythos 5.2 上游到 v4.0.34 仍没有，留在 localExtras。
    // 负责杀的变异体：删掉 fable-5-2 行（查不到价，记 $0）/ 漏掉 mythos-5-2 行 / 整行照抄 5.1 /
    // 缓存读按 0.1x 录成 0.8 或照抄 5.1 的 0.25 / 缓存写误录 1 小时档 16。
    func testBuiltinTableHasFable52AtOfficialPrices() throws {
        for id in ["claude-fable-5-2", "claude-mythos-5-2"] {
            let row = try XCTUnwrap(ModelPricing.lookup(id), id)
            XCTAssertEqual(row.input, 8, id)
            XCTAssertEqual(row.output, 40, id)
            XCTAssertEqual(row.cacheRead, 0.2, id)
            XCTAssertEqual(row.cacheCreation, 10, id)
        }
        XCTAssertEqual(ModelPricing.lookup("claude-fable-5-2[1m]")?.cacheRead, 0.2)
        XCTAssertEqual(ModelPricing.lookup("anthropic/claude-fable-5-2")?.cacheRead, 0.2)
        // 5-2 不是日期尾，不能被归一成 fable-5 再按 $10 / $50、缓存读 $1 计价
        XCTAssertNotEqual(ModelPricing.lookup("claude-fable-5-2")?.input,
                          ModelPricing.lookup("claude-fable-5")?.input)
    }

    // GPT-6.2 Sol / Astra（2026-11-17 发布，上游 v4.0.35 收录）与 Gemini 4 Neon（上游 v4.0.36 收录）：
    // 2026-11-20 对照官方页核过——Sol $2 / $10、缓存读 $0.10、缓存写 $2.50（30 分钟档，12 小时档另价，本表不分）；
    // Astra $8 / $40 / $0.40 / $10；Neon $3 / $15、缓存读 $0.15，只有隐式缓存，写入记 0。
    // 负责杀的变异体：删掉任一行（查不到价，记 $0）/ Sol 与 Astra 的价互换 / Neon 照抄 Argon 的 2 / 10 /
    // 缓存写误录 12 小时档（5 或 20）。
    func testBuiltinTableHasGpt62AndGemini4NeonAtOfficialPrices() throws {
        let cases: [(id: String, input: Double, output: Double, cacheRead: Double, cacheCreation: Double)] = [
            ("gpt-6.2-sol", 2, 10, 0.1, 2.5),
            ("gpt-6.2-astra", 8, 40, 0.4, 10),
            ("gemini-4-neon", 3, 15, 0.15, 0),
        ]
        for c in cases {
            let row = try XCTUnwrap(ModelPricing.lookup(c.id), c.id)
            XCTAssertEqual(row.input, c.input, c.id)
            XCTAssertEqual(row.output, c.output, c.id)
            XCTAssertEqual(row.cacheRead, c.cacheRead, c.id)
            XCTAssertEqual(row.cacheCreation, c.cacheCreation, c.id)
        }
        // 推理档后缀、厂商路径照常归一
        XCTAssertEqual(ModelPricing.lookup("gpt-6.2-sol-high")?.output, 10)
        XCTAssertEqual(ModelPricing.lookup("openai/gpt-6.2-astra")?.output, 40)
        XCTAssertEqual(ModelPricing.lookup("models/gemini-4-neon")?.input, 3)
    }

    // Opus 5.5（2026-09-23 发布）：$4 / $20，缓存读是 0.05x = $0.20——既不是常规 0.1x 的
    // $0.40，也不是 Opus 5 的 $0.50；缓存写照常 1.25x = $5（$8 是 1 小时档，本表只有 5 分钟一列）。
    // 负责杀的变异体：删掉 opus-5-5 行（2026-10-10 起由上游 seed 提供，PR #7600）/
    // 缓存读按 0.1x 写成 0.4 / 整行照抄 opus-5 / 缓存写误录 1 小时档 8。
    func testBuiltinTableHasOpus55WithTwentiethCacheRead() throws {
        let row = try XCTUnwrap(ModelPricing.lookup("claude-opus-5-5"))
        XCTAssertEqual(row.input, 4)
        XCTAssertEqual(row.output, 20)
        XCTAssertEqual(row.cacheRead, 0.2)
        XCTAssertEqual(row.cacheCreation, 5)
        XCTAssertEqual(ModelPricing.lookup("claude-opus-5-5[1m]")?.cacheRead, 0.2)
        XCTAssertEqual(ModelPricing.lookup("anthropic/claude-opus-5-5")?.cacheRead, 0.2)
        // 5-5 不是日期尾，不能被归一成 opus-5 再按 $5 / $25 计价
        XCTAssertNotEqual(ModelPricing.lookup("claude-opus-5-5")?.input,
                          ModelPricing.lookup("claude-opus-5")?.input)
    }

    // Sonnet 5.5（2026-09-28）与 Haiku 5.5（2026-10-07）：2026-10-10 对照官方定价页核过。
    // 定价同步只照搬上游 seed，上游录错时本用例兜底（前车之鉴：Sonnet 5 的 seed 曾错价 1.5 倍）。
    // Sonnet 5.5 缓存读 0.05x = $0.10，不是 Sonnet 5 的 $0.20。Haiku 5.5 按提示词长度分档，表里只存
    // ≤10 万 token 的标准档；>10 万档（$0.50 / $2.50）本表无档位列，与上游一样不建模。
    // 负责杀的变异体：任一字段录错 / 删掉 sonnet-5-5 行（归一回落 sonnet-5，缓存读变 0.2）/
    // 缓存写误录 1 小时档（Sonnet $4、Haiku $0.20）/ Haiku 误录 >10 万档。
    func testBuiltinTableHasSonnet55AndHaiku55AtOfficialPrices() throws {
        let sonnet = try XCTUnwrap(ModelPricing.lookup("claude-sonnet-5-5"))
        XCTAssertEqual(sonnet.input, 2)
        XCTAssertEqual(sonnet.output, 10)
        XCTAssertEqual(sonnet.cacheRead, 0.1)
        XCTAssertEqual(sonnet.cacheCreation, 2.5)
        XCTAssertEqual(ModelPricing.lookup("claude-sonnet-5-5[1m]")?.cacheRead, 0.1)
        XCTAssertEqual(ModelPricing.lookup("anthropic/claude-sonnet-5-5")?.cacheRead, 0.1)
        XCTAssertNotEqual(ModelPricing.lookup("claude-sonnet-5-5")?.cacheRead,
                          ModelPricing.lookup("claude-sonnet-5")?.cacheRead)

        let haiku = try XCTUnwrap(ModelPricing.lookup("claude-haiku-5-5"))
        XCTAssertEqual(haiku.input, 0.1)
        XCTAssertEqual(haiku.output, 0.5)
        XCTAssertEqual(haiku.cacheRead, 0.01)
        XCTAssertEqual(haiku.cacheCreation, 0.125)
    }

    // Opus 5.6 / Sonnet 5.6：2026-12-22 对照官方定价页核过，价格与 5.5 相同——Opus $4 / $20、缓存读 0.05x = $0.20、
    // 缓存写 1.25x = $5；Sonnet $2 / $10 / $0.10 / $2.50（$8 和 $4 是 1 小时档，本表只有 5 分钟一列）。
    // 上游到 v4.0.60 仍没收录，先放 localExtras。
    // 负责杀的变异体：删掉任一行（查不到价，记 $0）/ 整行照抄 opus-5、sonnet-5 / 两行的价互换 /
    // 缓存读按 0.1x 录成 0.4、0.2 / 缓存写误录 1 小时档。
    func testBuiltinTableHasOpus56AndSonnet56AtOfficialPrices() throws {
        let cases: [(id: String, input: Double, output: Double, cacheRead: Double, cacheCreation: Double)] = [
            ("claude-opus-5-6", 4, 20, 0.2, 5),
            ("claude-sonnet-5-6", 2, 10, 0.1, 2.5),
        ]
        for c in cases {
            // 1M 上下文标记、厂商路径都归到同一行
            for id in [c.id, c.id + "[1m]", "anthropic/" + c.id] {
                let row = try XCTUnwrap(ModelPricing.lookup(id), id)
                XCTAssertEqual(row.input, c.input, id)
                XCTAssertEqual(row.output, c.output, id)
                XCTAssertEqual(row.cacheRead, c.cacheRead, id)
                XCTAssertEqual(row.cacheCreation, c.cacheCreation, id)
            }
        }
    }

    /// 三条 Grok Build 定价：先在 localExtras 先行，上游 v4.0.23 收录后改由生成区提供（同价）。
    /// `grok-` 不走前缀匹配、查价层也不剥 `-build`，所以必须逐条精确收录。
    /// 负责杀的变异体：漏掉任一条 / 单价抄错。
    func testGrokBuildRowsCarryUpstreamPrices() {
        let expected: [String: (Double, Double, Double, Double)] = [
            "grok-4.6-build": (2, 6, 0.50, 0),
            "grok-4.7-build": (2, 6, 0.50, 0),
            "grok-4.7-build-fast": (4, 12, 1, 0),
        ]
        for (id, p) in expected {
            guard let row = ModelPricing.lookup(id) else { return XCTFail("缺少 \(id)") }
            XCTAssertEqual(row.input, p.0, id); XCTAssertEqual(row.output, p.1, id)
            XCTAssertEqual(row.cacheRead, p.2, id); XCTAssertEqual(row.cacheCreation, p.3, id)
        }
    }

    // GPT-6.1 Terra（上游 v4.0.25 收录）：2026-11-10 对照 OpenAI 官方模型页核过——Standard 档
    // $1 / $5，缓存读 5% = $0.05，缓存写取 30 分钟档 $1.25（12 小时档 $2.50 本表无列）。
    // 定价同步只照搬上游 seed，上游录错时本用例兜底。
    // 负责杀的变异体：任一字段录错 / 缓存写误录 12 小时档 2.5 / 删掉该行。
    func testBuiltinTableHasGPT61TerraAtOfficialPrices() throws {
        let row = try XCTUnwrap(ModelPricing.lookup("gpt-6.1-terra"))
        XCTAssertEqual(row.input, 1)
        XCTAssertEqual(row.output, 5)
        XCTAssertEqual(row.cacheRead, 0.05)
        XCTAssertEqual(row.cacheCreation, 1.25)
    }

    // 上游 v4.0.30 ~ v4.0.34 新收录的三个模型：2026-11-18 对照官方定价页核过。
    // - Gemini 4 Carbon：$2 / $10、缓存 $0.10 是到 2026-11-30 为止的介绍价；上游 v4.0.50 改回挂牌价，
    //   2026-12-08 同步并对照官方定价页核过：标准档 $4 / $20 / $0.20。只有隐式缓存，没有缓存写入价。
    // - Gemini 4 Hydrogen：$1.50 / $7.50、缓存 $0.075，同样没有缓存写入价。
    // - Qwen4 Max：$1.50 / $4.50、缓存读 $0.075，缓存写入取 5 分钟档 $1.875（1 小时档 $3 本表无列）。
    // 负责杀的变异体：任一字段录错 / 漏掉任一行 / Qwen 缓存写误录 1 小时档 3 / Carbon 还停在已到期的介绍价。
    func testBuiltinTableHasV4034AdditionsAtOfficialPrices() {
        let expected: [String: (Double, Double, Double, Double)] = [
            "gemini-4-carbon": (4, 20, 0.20, 0),
            "gemini-4-hydrogen": (1.5, 7.5, 0.075, 0),
            "qwen4-max": (1.5, 4.5, 0.075, 1.875),
        ]
        for (id, p) in expected {
            guard let row = ModelPricing.lookup(id) else { XCTFail("缺少 \(id)"); continue }
            XCTAssertEqual(row.input, p.0, id); XCTAssertEqual(row.output, p.1, id)
            XCTAssertEqual(row.cacheRead, p.2, id); XCTAssertEqual(row.cacheCreation, p.3, id)
        }
    }

    // 上游 v4.0.41 ~ v4.0.50 的改价与新收录，2026-12-08 对照各家官方定价页核过：
    // - GPT-5.6 Sol 促销（$4 / $20 / $0.40 / $5）结束，官方模型页回到挂牌价 $5 / $30 / $0.50、缓存写入 $6.25（30 分钟档）；
    //   gpt-5.6 别名和带推理档后缀的各行跟着它走。
    // - Gemini 4 Argon：同 Carbon，介绍价到期，标准档 $4 / $20 / $0.20。
    // - gemini-2.5-pro：2026-12-01 停用，请求转给 gemini-3.8-flash 并按它计费（官方弃用页），跟随 3.8 Flash
    //   到 2026-12-31 为止的价 $0.75 / $3.75 / $0.075。
    // - GLM-5.4（Z.ai）$1.4 / $4.4 / $0.26；MiniMax-M4 $0.80 / $3.10 / $0.05。两家都不公布缓存写入价，记 0。
    // 负责杀的变异体：还停在促销价 / 介绍价 / 2.5 Pro 原价；漏同步新收录的两行；推理档后缀没跟着改。
    func testBuiltinTableHasV4050PricesAtOfficialPrices() {
        let expected: [String: (Double, Double, Double, Double)] = [
            "gpt-5.6-sol": (5, 30, 0.50, 6.25),
            "gpt-5.6": (5, 30, 0.50, 6.25),
            "gpt-5.6-xhigh": (5, 30, 0.50, 6.25),
            "gemini-4-argon": (4, 20, 0.20, 0),
            "gemini-2.5-pro": (0.75, 3.75, 0.075, 0),
            "glm-5.4": (1.4, 4.4, 0.26, 0),
            "minimax-m4": (0.80, 3.10, 0.05, 0),
        ]
        for (id, p) in expected {
            guard let row = ModelPricing.lookup(id) else { XCTFail("缺少 \(id)"); continue }
            XCTAssertEqual(row.input, p.0, id); XCTAssertEqual(row.output, p.1, id)
            XCTAssertEqual(row.cacheRead, p.2, id); XCTAssertEqual(row.cacheCreation, p.3, id)
        }
    }

    // 上游 v4.0.51 ~ v4.0.57 的新收录与改价，2026-12-18 对照各家官方定价页核过：
    // - Claude Mythos 5.2：同 Fable 5.2，$8 / $40 / $0.20 / $10（之前放在本地先行区，上游 v4.0.52 收录后删掉本地行）。
    // - GPT-6.3 Astra：272K 以内 $8 / $40 / $0.40、缓存写入 $10（30 分钟档）；超过 272K 的加价见 CodexLongContextTests。
    // - Mistral Large 4 $0.7 / $2.1 / $0.07；MiniMax-M4-Highspeed $1.60 / $6.20 / $0.10；DeepSeek V4.1 Flash 的两个快照同 V4.1 Flash。
    // - StepFun 国际站：Step 5 和 Step 5 Preview $1.00 / $2.70 / $0.10，Step 3.7 Flash $0.20 / $1.15 / $0.04（之前是人民币价折算）。
    // - 阿里国际站挂牌价：之前几行录的是 OpenRouter 折扣价。缓存写入按显式缓存 1.25 倍。缓存读：qwen3.7-max / 3.7-plus /
    //   3-coder-flash 按隐式缓存 20%；3.6-plus / 3.6-flash / 3.5-plus 上游录的是显式命中价 10%（官方隐式缓存是 20%），照上游走。
    //   qwen4-35b-a3b 的缓存价官方页没写，没核到。
    // 负责杀的变异体：漏同步新收录的行；改价的行还停在折扣价 / 折算价。
    func testBuiltinTableHasV4057PricesAtOfficialPrices() {
        let expected: [String: (Double, Double, Double, Double)] = [
            "claude-mythos-5-2": (8, 40, 0.20, 10),
            "gpt-6.3-astra": (8, 40, 0.40, 10),
            "mistral-large-4": (0.7, 2.1, 0.07, 0),
            "minimax-m4-highspeed": (1.6, 6.2, 0.1, 0),
            "deepseek-v4.1-flash-1214": (0.3, 1.2, 0.006, 0),
            "step-5": (1, 2.7, 0.1, 0),
            "step-5-preview": (1, 2.7, 0.1, 0),
            "step-3.7-flash": (0.2, 1.15, 0.04, 0),
            "qwen3.7-max": (2.5, 7.5, 0.5, 3.125),
            "qwen3.7-plus": (0.4, 1.6, 0.08, 0.5),
            "qwen3.6-plus": (0.5, 3, 0.05, 0.625),
            "qwen3.6-flash": (0.25, 1.5, 0.025, 0.3125),
            "qwen3.5-plus": (0.4, 2.4, 0.04, 0.5),
            "qwen3-coder-flash": (0.3, 1.5, 0.06, 0.375),
        ]
        for (id, p) in expected {
            guard let row = ModelPricing.upstream[id] else { XCTFail("内置表缺少 \(id)"); continue }
            XCTAssertEqual(row.input, p.0, id); XCTAssertEqual(row.output, p.1, id)
            XCTAssertEqual(row.cacheRead, p.2, id); XCTAssertEqual(row.cacheCreation, p.3, id)
        }
    }

    // 上游 v4.0.58 ~ v4.0.60 的新收录与改价，2026-12-22 对照各家官方定价页核过：
    // - Gemini Helium：标准档 $1.50 / $7.50 / $0.075，只有隐式缓存，没有缓存写入价。
    // - LongCat-2.5：$0.30 / $1.20 / $0.006（限时折扣价，官方没给原价和截止日）。LongCat-2.0 官方页已不列，上游按同价收录。
    // - Mistral Small 4：$0.15 / $0.60，之前录的是 0.10 / 0.30。官方页没列缓存读价，$0.015 是上游按输入价一成取的。
    // 负责杀的变异体：漏同步新收录的行 / Mistral 还停在旧价。
    func testBuiltinTableHasV4060PricesAtOfficialPrices() {
        let expected: [String: (Double, Double, Double, Double)] = [
            "gemini-helium": (1.5, 7.5, 0.075, 0),
            "longcat-2.5": (0.3, 1.2, 0.006, 0),
            "longcat-2.0": (0.3, 1.2, 0.006, 0),
            "mistral-small-4": (0.15, 0.6, 0.015, 0),
            "mistral-small-2603": (0.15, 0.6, 0.015, 0),
        ]
        for (id, p) in expected {
            guard let row = ModelPricing.upstream[id] else { XCTFail("内置表缺少 \(id)"); continue }
            XCTAssertEqual(row.input, p.0, id); XCTAssertEqual(row.output, p.1, id)
            XCTAssertEqual(row.cacheRead, p.2, id); XCTAssertEqual(row.cacheCreation, p.3, id)
        }
    }

    // 本地先行区只在上游 seed 缺席时存在：上游收录后本用例报红，提醒把本地行删掉
    //（否则同一 id 两处各一份，下次改价容易漏）。顺带锁住「合并没把任何一边丢掉」。
    // 负责杀的变异体：table 只取 upstream 忘了 merge / localExtras 里塞了上游已有的 id。
    func testLocalExtrasAreAbsentUpstream() {
        let dup = Set(ModelPricing.localExtras.keys).intersection(ModelPricing.upstream.keys)
        XCTAssertTrue(dup.isEmpty, "上游已收录，请从 localExtras 删除：\(dup.sorted())")
        XCTAssertEqual(ModelPricing.table.count,
                       ModelPricing.upstream.count + ModelPricing.localExtras.count)
    }

    // MARK: - 聚合成本补算

    func testUnpricedRowGetsFallbackCost() throws {
        try Fixture.insertLog(dbPath, id: "p1", model: "claude-opus-5",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12))
        let s = try store.rangeSummary(
            UsageFilter(start: Fixture.ts(2026, 6, 10), end: Fixture.ts(2026, 6, 10, 23)),
            calendar: cal)
        XCTAssertEqual(s.cost, expected, accuracy: 1e-9)
    }

    func testExistingCostIsNeverOverwritten() throws {
        // 库里已有成本（用户可能在 cc-switch 里改过价）→ 原样保留，不被内置表覆盖
        try Fixture.insertLog(dbPath, id: "p2", model: "claude-opus-5",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 99.0, createdAt: Fixture.ts(2026, 6, 10, 12))
        let s = try store.rangeSummary(
            UsageFilter(start: Fixture.ts(2026, 6, 10), end: Fixture.ts(2026, 6, 10, 23)),
            calendar: cal)
        XCTAssertEqual(s.cost, 99.0, accuracy: 1e-9)
    }

    func testUnknownModelStaysZero() throws {
        // 内置表也没有的模型 → 保持 0，不瞎补
        try Fixture.insertLog(dbPath, id: "p3", model: "some-unlisted-model",
                              input: inTok, output: outTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12))
        let s = try store.rangeSummary(
            UsageFilter(start: Fixture.ts(2026, 6, 10), end: Fixture.ts(2026, 6, 10, 23)),
            calendar: cal)
        XCTAssertEqual(s.cost, 0, accuracy: 1e-9)
    }

    func testRollupsSideAlsoBackfilled() throws {
        try Fixture.insertRollup(dbPath, date: "2026-06-09", model: "claude-opus-5",
                                 requests: 1, input: inTok, output: outTok,
                                 cacheRead: crTok, cacheCreation: ccTok, cost: 0)
        // 区间要跨过整个 6/9 本地日，rollup 才被纳入（不足整日的边界交给 logs，不双算）
        let s = try store.rangeSummary(
            UsageFilter(start: Fixture.ts(2026, 6, 9), end: Fixture.ts(2026, 6, 10, 23)),
            calendar: cal)
        XCTAssertEqual(s.cost, expected, accuracy: 1e-9)
    }

    // MARK: - 明细表（面板「请求日志」那张表的数据源）

    func testRequestLogDetailBackfilled() throws {
        try Fixture.insertLog(dbPath, id: "p4", model: "claude-opus-5",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12))
        let page = try store.requestLogs(
            LogQueryFilter(start: Fixture.ts(2026, 6, 10), end: Fixture.ts(2026, 6, 10, 23)),
            page: 0, pageSize: 20)
        let row = try XCTUnwrap(page.rows.first { $0.requestId == "p4" })
        // 前端 isUnpricedUsage 判的就是 totalCostUsd == 0 → 补算后不再是「未定价」
        XCTAssertEqual(Double(row.totalCostUsd) ?? 0, expected, accuracy: 1e-6)
        XCTAssertEqual(Double(row.outputCostUsd) ?? 0, 0.05, accuracy: 1e-6)
        XCTAssertEqual(Double(row.cacheCreationCostUsd) ?? 0, 0.0625, accuracy: 1e-6)
    }

    /// 补算出来的合计要乘这一行的倍率（cost_multiplier），与 Hero 的成本 SQL 同口径；各分项不乘（同上游）。
    /// 列表、详情两条路径共用同一个补算。
    /// 杀变异体：补算时倍率写死 1（列表 / 详情里的合计只有 Hero 的一半）。
    func testBackfilledRequestLogAppliesCostMultiplier() throws {
        try Fixture.insertLog(dbPath, id: "p6", model: "claude-opus-5",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12))
        try Fixture.exec(dbPath, "UPDATE proxy_request_logs SET cost_multiplier = '2' WHERE request_id = 'p6';")
        let window = LogQueryFilter(start: Fixture.ts(2026, 6, 10), end: Fixture.ts(2026, 6, 10, 23))
        let row = try XCTUnwrap(store.requestLogs(window, page: 0, pageSize: 20).rows.first { $0.requestId == "p6" })
        XCTAssertEqual(Double(row.totalCostUsd) ?? 0, expected * 2, accuracy: 1e-6)
        XCTAssertEqual(Double(row.outputCostUsd) ?? 0, 0.05, accuracy: 1e-6, "分项不乘倍率")
        XCTAssertEqual(try store.requestDetail("p6")?.totalCostUsd, row.totalCostUsd)
        let hero = try store.rangeSummary(UsageFilter(start: window.start, end: window.end), calendar: cal)
        XCTAssertEqual(hero.cost, expected * 2, accuracy: 1e-6, "前提：Hero 也按倍率算")
    }

    func testRequestLogDetailKeepsExistingCost() throws {
        try Fixture.insertLog(dbPath, id: "p5", model: "claude-opus-5",
                              input: inTok, output: outTok,
                              cost: 42.0, createdAt: Fixture.ts(2026, 6, 10, 12))
        let page = try store.requestLogs(
            LogQueryFilter(start: Fixture.ts(2026, 6, 10), end: Fixture.ts(2026, 6, 10, 23)),
            page: 0, pageSize: 20)
        let row = try XCTUnwrap(page.rows.first { $0.requestId == "p5" })
        XCTAssertEqual(Double(row.totalCostUsd) ?? 0, 42.0, accuracy: 1e-9)
    }

    // MARK: - billable input（对齐 maybe_backfill_log_costs）
    //
    // 旧实现直接拿原始 input_tokens 计价。对 codex/gemini/grokbuild 这三个
    // cache-inclusive 应用，input_tokens 里本就含着 cache_read，于是同一批 token
    // 既按 input 单价算一遍、又按 cache 单价算一遍——实测可高出数倍。

    private func summaryCost(_ day: Int = 10) throws -> Double {
        try store.rangeSummary(
            UsageFilter(start: Fixture.ts(2026, 6, day), end: Fixture.ts(2026, 6, day, 23)),
            calendar: cal).cost
    }

    /// legacy 语义（0）：input 含 cache_read，计价前要扣掉。
    /// gpt-5.2 = $1.75 / $14 / $0.175。input=100000 含 cache_read=90000
    /// → 计价 input 应为 10000：10000×1.75 + 90000×0.175 = 0.0175 + 0.01575 = 0.03325
    /// 旧口径会算成 100000×1.75 + … = 0.19075（高 5.7 倍）。
    func testCacheInclusiveAppSubtractsCacheReadBeforePricing() throws {
        try Fixture.insertLog(dbPath, id: "b1", app: "codex", model: "gpt-5.2",
                              input: 100_000, cacheRead: 90_000,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12),
                              dataSource: "codex_session", semantics: 0)
        XCTAssertEqual(try summaryCost(), 0.03325, accuracy: 1e-9)
    }

    /// total 语义（1）：input 还含 cache_creation，两者都要扣。
    /// input=100000 含 cache_read=80000 + cache_creation=10000 → 计价 input=10000。
    /// 10000×1.75 + 80000×0.175 + 10000×0 = 0.0175 + 0.014 = 0.0315
    func testTotalSemanticsSubtractsBothCacheDimensions() throws {
        try Fixture.insertLog(dbPath, id: "b2", app: "codex", model: "gpt-5.2",
                              input: 100_000, cacheRead: 80_000, cacheCreation: 10_000,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12),
                              dataSource: "codex_session", semantics: 1)
        XCTAssertEqual(try summaryCost(), 0.0315, accuracy: 1e-9)
    }

    /// fresh 语义（2）：已归一，原样计价，不能再扣。
    func testFreshSemanticsPricesInputAsIs() throws {
        try Fixture.insertLog(dbPath, id: "b3", app: "codex", model: "gpt-5.2",
                              input: 10_000, cacheRead: 90_000,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12),
                              dataSource: "codex_session", semantics: 2)
        XCTAssertEqual(try summaryCost(), 0.0175 + 0.01575, accuracy: 1e-9)
    }

    /// Claude 的 input_tokens 本来就是 fresh，任何语义下都不许扣——
    /// 杀「把扣减套到所有 app 上」的变异体。
    func testClaudeInputIsNeverReduced() throws {
        try Fixture.insertLog(dbPath, id: "b4", app: "claude", model: "claude-opus-5",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12), semantics: 0)
        XCTAssertEqual(try summaryCost(), expected, accuracy: 1e-9)
    }

    /// 明细表与汇总必须给出同一个数（两条路曾经各算各的）。
    func testDetailRowMatchesSummaryForCacheInclusiveApp() throws {
        try Fixture.insertLog(dbPath, id: "b5", app: "codex", model: "gpt-5.2",
                              input: 100_000, cacheRead: 90_000,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12),
                              dataSource: "codex_session", semantics: 0)
        let page = try store.requestLogs(
            LogQueryFilter(start: Fixture.ts(2026, 6, 10), end: Fixture.ts(2026, 6, 10, 23)),
            page: 0, pageSize: 20)
        let row = try XCTUnwrap(page.rows.first { $0.requestId == "b5" })
        XCTAssertEqual(Double(row.totalCostUsd) ?? 0, try summaryCost(), accuracy: 1e-9)
        XCTAssertEqual(Double(row.inputCostUsd) ?? 0, 0.0175, accuracy: 1e-9)
    }

    // MARK: - 计价基准解析（对齐 get_log_model_pricing_cached）

    /// `pricing_model = 'unknown'` 是占位符，等同缺失 → 回落 model。
    /// 旧实现把 "unknown" 当真模型去查价，查不到就永远记 $0。
    func testPlaceholderPricingModelFallsBackToModel() throws {
        try Fixture.insertLog(dbPath, id: "m1", model: "claude-opus-5",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12),
                              pricingModel: "unknown")
        XCTAssertEqual(try summaryCost(), expected, accuracy: 1e-9)
    }

    /// model 本身是占位符时才启用 request_model。
    func testRequestModelUsedOnlyWhenModelIsPlaceholder() throws {
        try Fixture.insertLog(dbPath, id: "m2", model: "unknown",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12),
                              requestModel: "claude-opus-5")
        XCTAssertEqual(try summaryCost(), expected, accuracy: 1e-9)
    }

    /// model 是真实模型名但内置表没收录 → 保持 0 等补价，**不许**拿
    /// request_model 顶上：路由接管下它只是客户端别名，按别名定价会把真实上游
    /// 模型的 token 按错价永久固化。
    func testRequestModelNotUsedWhenModelIsRealButUnpriced() throws {
        try Fixture.insertLog(dbPath, id: "m3", model: "some-unlisted-model",
                              input: inTok, output: outTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12),
                              requestModel: "claude-opus-5")
        XCTAssertEqual(try summaryCost(), 0, accuracy: 1e-9)
    }

    /// `pricing_model` 是真实模型名但没定价 → 就地记 0，**不再**往下回落 model。
    /// 三者可能各不相同，换基准等于按错误价格固化。
    func testRealPricingModelDoesNotFallThroughToModel() throws {
        try Fixture.insertLog(dbPath, id: "m4", model: "claude-opus-5",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12),
                              pricingModel: "some-unlisted-model")
        XCTAssertEqual(try summaryCost(), 0, accuracy: 1e-9)
    }

    /// Swift 侧解析函数与 SQL 侧同一套规则。
    func testResolvePricingModelRules() {
        // 1. 非占位的 pricing_model 直接用
        XCTAssertEqual(ModelPricing.resolvePricingModel(
            pricingModel: "claude-opus-5", model: "x", requestModel: "y"), "claude-opus-5")
        // 2. 占位 → 回落 model（model 有价）
        for ph in ["", "unknown", "NULL", " None "] {
            XCTAssertEqual(ModelPricing.resolvePricingModel(
                pricingModel: ph, model: "claude-opus-5", requestModel: nil), "claude-opus-5")
        }
        // 3. model 也是占位 → 用 request_model
        XCTAssertEqual(ModelPricing.resolvePricingModel(
            pricingModel: nil, model: "unknown", requestModel: "claude-opus-5"), "claude-opus-5")
        // 4. model 是真实名但无价 → 不回落
        XCTAssertNil(ModelPricing.resolvePricingModel(
            pricingModel: nil, model: "some-unlisted-model", requestModel: "claude-opus-5"))
        // 5. request_model 与 model 相同 → 不算回落
        XCTAssertNil(ModelPricing.resolvePricingModel(
            pricingModel: nil, model: "unknown", requestModel: "unknown"))
    }

    // MARK: - 别名预解析（聚合侧精确匹配 == 逐行侧候选链）

    /// 带命名空间/点号的原始 id：`lookup` 能解析，SQL 侧的精确匹配靠
    /// seedResolvedAliases 预先塞进兜底表才能跟上。两边必须给同一个数。
    func testNamespacedModelIdPricedIdenticallyInSummaryAndDetail() throws {
        try Fixture.insertLog(dbPath, id: "a1", model: "anthropic/claude-opus-5",
                              input: inTok, output: outTok,
                              cacheRead: crTok, cacheCreation: ccTok,
                              cost: 0, createdAt: Fixture.ts(2026, 6, 10, 12))
        XCTAssertEqual(try summaryCost(), expected, accuracy: 1e-9)
        let page = try store.requestLogs(
            LogQueryFilter(start: Fixture.ts(2026, 6, 10), end: Fixture.ts(2026, 6, 10, 23)),
            page: 0, pageSize: 20)
        let row = try XCTUnwrap(page.rows.first { $0.requestId == "a1" })
        XCTAssertEqual(Double(row.totalCostUsd) ?? 0, expected, accuracy: 1e-6)
    }
}
