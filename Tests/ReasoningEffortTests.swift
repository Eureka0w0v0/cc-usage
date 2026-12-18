import XCTest

// 每条请求的思考强度（上游 #8220 `ae62da59a`）：会话日志里 Claude Code 给每个回复块写了 effort / perTurnEffort，叠加层现场取；
// 库里是 proxy_request_logs.reasoning_effort（可空列，那一版 cc-switch 起才有，老库没有）。
// 解析单行的规则在 ClaudeUsageParsingTests，这里验合并、查询和缺列。每个用例的注释写明它负责杀哪些变异体。
final class ReasoningEffortTests: XCTestCase {
    private var dbPath = ""
    private var projectsDir = ""
    private var store: UsageStore!

    override func setUpWithError() throws {
        dbPath = try Fixture.makeDB("effort")
        projectsDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("ccusage-effort-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: (projectsDir as NSString).appendingPathComponent("proj1"),
                                                withIntermediateDirectories: true)
        store = UsageStore(path: dbPath, overlay: SessionOverlay(projectsDir: projectsDir, minRefreshInterval: 0),
                           ompOverlay: try Fixture.emptyOmpOverlay())
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dbPath)
        try? FileManager.default.removeItem(atPath: projectsDir)
        Fixture.cleanTempDirs()
    }

    private func line(_ id: String, output: Int, stop: Bool = true, _ fields: String = "") -> String {
        let reason = stop ? "\"end_turn\"" : "null"
        return #"{"type":"assistant","sessionId":"s","timestamp":"2026-12-18T01:00:00Z",\#(fields)"message":{"id":"\#(id)","model":"claude-opus-5-5","stop_reason":\#(reason),"usage":{"input_tokens":10,"output_tokens":\#(output)}}}"#
    }

    /// 追加到会话文件并把 mtime 往后拨（同一秒内连写两次时，光靠系统时钟可能看不出文件变了）。
    private var mtime = Date(timeIntervalSince1970: 1_797_000_000)
    private func append(_ lines: [String]) throws {
        let path = (projectsDir as NSString).appendingPathComponent("proj1/s.jsonl")
        let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        try (old + lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: false, encoding: .utf8)
        mtime += 10
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: path)
    }

    private func detail(_ id: String) throws -> RequestLogRow { try XCTUnwrap(store.requestDetail("session:\(id)")) }

    /// 各流式块共享请求设置：最终块缺字段时保留先前块的。向量照搬上游
    /// test_claude_reasoning_effort_per_request_and_streaming_blocks 的前半段。
    /// 负责杀的变异体：替换成最终块时把强度丢了 / 一条回复的强度串到另一条。
    func testStreamingBlocksShareTheEffort() throws {
        try append([line("a", output: 1, stop: false, #""effort":"high","perTurnEffort":"max","#), line("a", output: 20),
                    line("b", output: 30)])
        XCTAssertEqual(try detail("a").reasoningEffort, "max")
        XCTAssertEqual(try detail("a").outputTokens, 20)
        XCTAssertNil(try detail("b").reasoningEffort)
    }

    /// 同一回复稍后才出现强度，哪怕那一块不顶替旧的（输出没变多），也补上；已经有的不被后来的改掉。同一轮读到和隔一轮
    /// 读到都一样。
    /// 负责杀的变异体：不顶替就不补 / 后来的覆盖先有的。
    func testALaterBlockFillsAMissingEffortButNeverOverwrites() throws {
        try append([line("b", output: 30), line("b", output: 30, #""effort":"low","perTurnEffort":null,"#)])
        XCTAssertEqual(try detail("b").reasoningEffort, "low")
        XCTAssertEqual(try detail("b").outputTokens, 30)

        try append([line("c", output: 30)])
        XCTAssertNil(try detail("c").reasoningEffort)
        try append([line("c", output: 30, #""effort":"high","#)])
        XCTAssertEqual(try detail("c").reasoningEffort, "high", "隔一轮才读到也补上")
        try append([line("c", output: 30, #""effort":"low","#)])
        XCTAssertEqual(try detail("c").reasoningEffort, "high", "已经有的不改")
    }

    /// 列表和详情都带强度。负责杀的变异体：叠加行转请求日志行时漏了这一列。
    func testOverlayRowsCarryTheEffortIntoTheRequestLog() throws {
        try append([line("a", output: 5, #""effort":"xhigh","#)])
        let listed = try XCTUnwrap(store.requestLogs(LogQueryFilter(), page: 0, pageSize: 20).rows.first)
        XCTAssertEqual(listed.reasoningEffort, "xhigh")
        XCTAssertEqual(try detail("a"), listed)
    }

    /// 库里有这一列时取库里的值，没记的是 nil。负责杀的变异体：投影列序和取列错位 / 有列也不读。
    func testDBRowsReadTheColumnWhenItExists() throws {
        try Fixture.exec(dbPath, "ALTER TABLE proxy_request_logs ADD COLUMN reasoning_effort TEXT")
        let t = Fixture.ts(2026, 12, 18, 12)
        try Fixture.insertLog(dbPath, id: "known", input: 1, output: 2, cost: 1, createdAt: t)
        try Fixture.insertLog(dbPath, id: "unknown", input: 1, output: 2, cost: 1, createdAt: t - 60)
        try Fixture.exec(dbPath, "UPDATE proxy_request_logs SET reasoning_effort = 'xhigh' WHERE request_id = 'known'")
        let rows = try store.requestLogs(LogQueryFilter(), page: 0, pageSize: 20).rows
        XCTAssertEqual(rows.map(\.reasoningEffort), ["xhigh", nil])
        XCTAssertEqual(rows.map(\.totalCostUsd), ["1.0", "1.0"], "别的列没有被挤错位")
        XCTAssertEqual(try store.requestDetail("known"), rows[0])
    }

    /// 老库没有这一列：照常查得出来，强度是 nil。负责杀的变异体：直接 SELECT 不存在的列（prepare 失败，请求日志整页报错）。
    func testOldDatabasesWithoutTheColumnStillWork() throws {
        try Fixture.insertLog(dbPath, id: "old", input: 1, output: 2, cost: 1, createdAt: Fixture.ts(2026, 10, 1, 12))
        let rows = try store.requestLogs(LogQueryFilter(), page: 0, pageSize: 20).rows
        XCTAssertEqual(rows.map(\.requestId), ["old"])
        XCTAssertNil(rows[0].reasoningEffort)
        XCTAssertEqual(try store.requestDetail("old"), rows[0])
    }
}
