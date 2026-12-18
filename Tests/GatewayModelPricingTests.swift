import XCTest
import SQLite3

// 网关改写过的模型名怎么查价（上游 v4.0.55 `5c494729b`、v4.0.52 `997108791`）：
//   * Fireworks 把版本号的点写成 p（`glm-5p3`）；TokenPlus 把厂商名从模型里省掉、只留在命名空间（`minimax/m3.1-flash`）；
//   * models.dev 的聚合源把 Claude 版本写成带点的（`claude-mythos-5.2`），会话日志里是横线。
// 向量照搬上游 preset_gateway_model_ids_resolve_to_seeded_pricing 和 dotted_claude_pricing_rows_answer_to_dashed_models_…。
final class GatewayModelPricingTests: XCTestCase {
    private func builtin(_ id: String) -> PricingTable.Price? { PricingTable().find(id) }

    /// 负责杀的变异体：不把 p 换成点 / 不把厂商名拼回去 / deepseek 的 4 位快照行没收录。
    func testPresetGatewayIdsPriceLikeTheirBaseModel() throws {
        for (id, base) in [
            ("deepseek-v4.1-flash-1017", "deepseek-v4.1-flash"),
            ("deepseek/deepseek-v4.1-flash-1017", "deepseek-v4.1-flash"),
            ("deepseek-ai/DeepSeek-V4.1-Flash-1017[1m]", "deepseek-v4.1-flash"),
            ("accounts/fireworks/models/glm-5p3", "glm-5.3"),
            ("accounts/fireworks/models/glm-5p3[1m]", "glm-5.3"),
            ("accounts/fireworks/models/glm-5p3-flash", "glm-5.3-flash"),
            ("accounts/fireworks/models/deepseek-v4p1-flash", "deepseek-v4.1-flash"),
            ("minimax/m3.1-flash", "minimax-m3.1-flash"),
        ] {
            let expected = try XCTUnwrap(builtin(base), "\(base) 应在内置表里")
            XCTAssertEqual(builtin(id), expected, "\(id) 应按 \(base) 计价")
            XCTAssertEqual(ModelPricing.lookup(id).map(PricingTable.Price.init), expected, "只查内置表的那条路也一样：\(id)")
        }
    }

    /// 负责杀的变异体：已经带厂商名的又拼一遍 / 命名空间不在名单里也拼。
    func testVendorIsRejoinedOnlyForShortenedNamesInTheAllowlist() {
        XCTAssertEqual(ModelId.pricingCandidates("minimax/minimax-m3").map(\.id), ["minimax-m3"])
        XCTAssertFalse(ModelId.pricingCandidates("openai/m3.1-flash").map(\.id).contains("openai-m3.1-flash"))
        XCTAssertTrue(ModelId.pricingCandidates("tokenplus/MiniMax/M3.1-Flash").map(\.id).contains("minimax-m3.1-flash"),
                      "厂商名取最靠近模型的那一段，不分大小写")
    }

    /// 只有夹在两个数字中间的 p 才是版本号的点。负责杀的变异体：见 p 就换。
    func testOnlyAPBetweenDigitsIsAVersionDot() {
        XCTAssertEqual(ModelId.pricingCandidates("gpt-4o-mini").map(\.id), ["gpt-4o-mini"])
        XCTAssertTrue(ModelId.pricingCandidates("llama-v3p1-405b").map(\.id).contains("llama-v3.1-405b"))
        XCTAssertEqual(ModelId.pricingCandidates("glm-p3").map(\.id), ["glm-p3"])
        XCTAssertEqual(ModelId.pricingCandidates("glm-5p").map(\.id), ["glm-5p"])
    }

    /// 换出来、拼出来的名字只做精确匹配：基础价缺失时宁可不定价，也不借更长的兄弟型号的价。
    /// 负责杀的变异体：这两种候选带前缀资格（会撞上 -lite / -turbo 的价）。
    func testDerivedGatewayNamesNeverBorrowASiblingPrice() {
        let table = PricingTable(exact: [
            "glm-9.1-flash-lite": .init(input: 1, output: 2, cacheRead: 0, cacheCreation: 0),
            "minimax-m9.1-flash-turbo": .init(input: 3, output: 4, cacheRead: 0, cacheCreation: 0),
        ])
        XCTAssertNil(table.find("accounts/fireworks/models/glm-9p1-flash"))
        XCTAssertNil(table.find("minimax/m9.1-flash"))
    }

    // MARK: - 带点的 Claude 定价行

    private func dottedTable() throws -> PricingTable {
        let path = try Fixture.makeDB("dotted")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Fixture.exec(path, """
        INSERT INTO model_pricing(model_id, input_cost_per_million, output_cost_per_million) VALUES
          ('claude-saga-5.2','1','2'), ('claude-dual-5.2','3','4'), ('claude-dual-5-2','5','6'),
          ('claude-pref-5.2','7','8'), ('claude-pref-5-2-fast','9','10'), ('claude-pref-5-2-high','7','8'),
          ('Claude-Case-5.2','11','12'), ('claude-case-5.2','13','14'),
          ('claude-twin.5-2','21','22'), ('claude-twin-5.2','23','24'),
          ('gpt-novel-9.1','15','16'), ('claude-gpt-9.1','17','18');
        """)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        return try XCTUnwrap(PricingTable.load(try XCTUnwrap(handle)))
    }

    /// 带点的行也认横线写法，但排在全部精确匹配和前缀匹配之后：已经定得上价的模型不会变价。
    /// 负责杀的变异体：没有别名 / 别名排到前缀匹配之前（pref 变 7）/ 同一别名取后读到的行（twin 变 23）/
    /// 别家模型的点也当别名（gpt-novel、claude-gpt 有价）。
    func testDottedClaudeRowsAnswerToDashedModels() throws {
        let table = try dottedTable()
        for (id, expected) in [
            ("claude-saga-5-2", 1.0), ("CLAUDE-SAGA-5-2", 1), ("claude-saga-5-2-20261201", 1),
            ("anthropic/claude-saga-5-2", 1), ("claude-saga-5.2", 1),
            ("claude-dual-5-2", 5),        // 横线写法的行仍然优先
            ("claude-pref-5-2", 9),        // 已有的前缀匹配也优先
            ("claude-case-5-2", 11),       // 只差大小写的两行，取先读到的
            ("claude-twin-5-2", 21),       // 不同写法撞到同一别名，同样取先读到的
            ("gpt-novel-9-1", nil), ("claude-gpt-9-1", nil),
        ] as [(String, Double?)] {
            XCTAssertEqual(table.find(id)?.input, expected, id)
        }
    }

    /// 合并同价推理档用的直接查价不看别名：基础模型实际按前缀那一行计价，拿别名的价去比会把推理档错并进去。
    /// 负责杀的变异体：findDirect 也查别名。
    func testDirectLookupIgnoresTheDottedAlias() throws {
        let table = try dottedTable()
        XCTAssertNil(table.findDirect("claude-pref-5-2"))
        XCTAssertNil(table.findDirect("claude-saga-5-2"))
        XCTAssertEqual(table.findDirect("claude-dual-5-2")?.input, 5)
    }
}
