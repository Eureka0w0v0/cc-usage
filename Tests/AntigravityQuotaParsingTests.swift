import XCTest

// Antigravity 官方额度：agy 自己的 `/usage`（`agy --print /usage --output-format json`）输出怎么解析，
// 照抄 cc-switch subscription_agy.rs（v4.0.50）的 parse_usage / tier_name / sort_order / collect_tiers。
final class AntigravityQuotaParsingTests: XCTestCase {
    /// agy 1.4.3 `/usage --output-format json` 的真实结构（数值改过），与上游用例同一份。
    static let sample = """
    {
      "conversation_id": "", "status": "SUCCESS", "response": "...",
      "usage": {"input_tokens": 0, "output_tokens": 0},
      "command": {"name": "usage", "data": {"description": "...", "groups": [
        {"name": "Gemini Models", "buckets": [
          {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.75, "reset_time": "2026-10-27T15:13:36Z"},
          {"id": "gemini-5h", "window": "5h", "remaining_fraction": 1, "reset_time": "2026-10-21T04:16:37Z"},
          {"id": "gemini-argon-wtu-weekly", "window": "weekly", "remaining_fraction": 0.8, "reset_time": "2026-10-27T18:00:00Z"}
        ]},
        {"name": "Claude and GPT models", "buckets": [
          {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.1, "reset_time": "2026-10-27T23:16:37Z"},
          {"id": "3p-5h", "window": "5h", "remaining_fraction": 0, "reset_time": "2026-10-21T04:16:37Z"},
          {"id": "future-bucket", "remaining_fraction": 0.5}
        ]}
      ]}}
    }
    """

    private func parse(_ text: String) -> [AntigravityTier]? {
        AntigravityQuotaParsing.parseUsage(Data(text.utf8))
    }

    // 两组五档：Gemini 一组（5 小时、每周，Pro 档另有 Gemini 4 Argon 的每周额度），Claude 和 GPT 共用一组；
    // 不管输出里的先后，按上游 sort_order 排；不认识的桶跳过；已用 = (1 − 剩余) × 100。
    // 负责杀的变异体：不排序 / 已用写成剩余 / 漏了 Argon 那档 / 不认识的桶也显示。
    func testEachGroupAndWindowIsItsOwnTier() throws {
        let tiers = try XCTUnwrap(parse(Self.sample))
        XCTAssertEqual(tiers.map(\.bucketId), ["gemini-5h", "gemini-weekly", "gemini-argon-wtu-weekly", "3p-5h", "3p-weekly"])
        XCTAssertEqual(tiers.map(\.label), ["Gemini 5H", "Gemini 7D", "Argon 7D", "Claude 5H", "Claude 7D"])
        XCTAssertEqual(tiers.map { $0.usedPercent.rounded() }, [0, 25, 20, 100, 90])
        XCTAssertEqual(tiers[1].resetAt, ISO8601Lenient.date("2026-10-27T15:13:36Z"))
        XCTAssertEqual(tiers[2].resetAt, ISO8601Lenient.date("2026-10-27T18:00:00Z"))
    }

    // 只认 `status: SUCCESS`：agy 没登录、出错时 status 是别的，或者干脆不是 JSON。
    // 负责杀的变异体：不看 status（把失败输出里的旧桶当真）/ 坏输出崩溃。
    func testOnlyASuccessfulRunCounts() {
        XCTAssertNil(parse(Self.sample.replacingOccurrences(of: "\"SUCCESS\"", with: "\"ERROR\"")))
        XCTAssertNil(parse(Self.sample.replacingOccurrences(of: "\"status\": \"SUCCESS\", ", with: "")))
        for junk in ["", "not json", "[]", #"{"status":"SUCCESS"}"#, #"{"status":"SUCCESS","command":{"data":{}}}"#,
                     #"{"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"future"}]}]}}}"#] {
            XCTAssertNil(parse(junk), junk)
        }
    }

    // 剩余比例钳到 0…1；没有剩余比例的桶跳过；没有重置时间照显示（重置时刻为空）。
    // 负责杀的变异体：不钳（出现负的已用或超过 100）/ 缺比例的桶按 0 显示。
    func testFractionsAreClampedAndIncompleteBucketsSkipped() throws {
        let tiers = try XCTUnwrap(parse("""
        {"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[
          {"id":"gemini-5h","remaining_fraction":1.7},
          {"id":"gemini-weekly","remaining_fraction":-0.2},
          {"id":"3p-5h"},
          {"id":"3p-weekly","remaining_fraction":0.5,"reset_time":"not a time"}]}]}}}
        """))
        XCTAssertEqual(tiers.map(\.bucketId), ["gemini-5h", "gemini-weekly", "3p-weekly"])
        XCTAssertEqual(tiers.map(\.usedPercent), [0, 100, 50])
        XCTAssertNil(tiers[0].resetAt)
        XCTAssertNil(tiers[2].resetAt)
    }

    // 同一个桶出现两次只留第一次：菜单栏拿桶 id 当勾选键，重复会让两个勾选框绑同一个键（本应用的取舍）。
    func testDuplicateBucketKeepsTheFirst() throws {
        let tiers = try XCTUnwrap(parse("""
        {"status":"SUCCESS","command":{"data":{"groups":[
          {"buckets":[{"id":"gemini-weekly","remaining_fraction":0.9}]},
          {"buckets":[{"id":"gemini-weekly","remaining_fraction":0.1}]}]}}}
        """))
        XCTAssertEqual(tiers.count, 1)
        XCTAssertEqual(tiers[0].usedPercent, 10, accuracy: 1e-9)
    }

    // MARK: - 旧码片键迁移（antigravity.quota.<家族> → agy.quota.<桶>）

    // 旧数字其实是每周窗口（旧接口的重置时间与每周桶一致），所以旧的家族勾选迁到每周档。
    // 负责杀的变异体：迁移后还留着旧键 / GPT-OSS 没并进 Claude 那组 / 其它码片被误伤。
    func testLegacyAntigravityChipsMoveToTheWeeklyBuckets() {
        let old: Set<String> = ["antigravity.quota.Gemini", "antigravity.quota.Claude",
                                "antigravity.quota.GPT-OSS", "antigravity.quota.Tab",
                                "claude.tokens.today", "codex.quota.5H"]
        let migrated = MenuBarChipMigration.migrateAntigravity(old)
        XCTAssertEqual(migrated, ["agy.quota.gemini-weekly", "agy.quota.3p-weekly",
                                  "claude.tokens.today", "codex.quota.5H"])
    }

    // 单独勾了 GPT-OSS 的也要落到 Claude/GPT 那组（上面那条里三个键都在，迁错组也能凑出同一个集合）。
    // 负责杀的变异体：GPT-OSS 迁到 Gemini 组。
    func testLegacyGptOssChipAloneMovesToTheClaudeGroup() {
        XCTAssertEqual(MenuBarChipMigration.migrateAntigravity(["antigravity.quota.GPT-OSS"]),
                       ["agy.quota.3p-weekly"])
    }

    // 用量码片（理论上旧版不会有）原样换前缀；跑第二次不再变（幂等）。
    func testMigrationIsIdempotentAndRenamesUsageChips() {
        let once = MenuBarChipMigration.migrateAntigravity(["antigravity.tokens.week", "antigravity.quota.Gemini"])
        XCTAssertEqual(once, ["agy.tokens.week", "agy.quota.gemini-weekly"])
        XCTAssertEqual(MenuBarChipMigration.migrateAntigravity(once), once)
    }
}
