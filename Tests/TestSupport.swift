import Foundation
import SQLite3

// 测试夹具：临时 cc-switch.db（最小 schema，列名与真库一致）+ 指向空目录的 SessionOverlay。
// 全部落在系统临时目录，与真实 ~/.cc-switch / ~/.claude/projects 完全隔离。
enum Fixture {
    static let schema = """
    CREATE TABLE proxy_request_logs(
      request_id TEXT PRIMARY KEY,
      provider_id TEXT DEFAULT '',
      app_type TEXT DEFAULT 'claude',
      model TEXT DEFAULT '',
      request_model TEXT,
      pricing_model TEXT,
      cost_multiplier TEXT DEFAULT '1',
      input_tokens INTEGER DEFAULT 0,
      output_tokens INTEGER DEFAULT 0,
      cache_read_tokens INTEGER DEFAULT 0,
      cache_creation_tokens INTEGER DEFAULT 0,
      input_cost_usd TEXT DEFAULT '0',
      output_cost_usd TEXT DEFAULT '0',
      cache_read_cost_usd TEXT DEFAULT '0',
      cache_creation_cost_usd TEXT DEFAULT '0',
      total_cost_usd TEXT DEFAULT '0',
      is_streaming INTEGER DEFAULT 0,
      latency_ms INTEGER DEFAULT 0,
      first_token_ms INTEGER,
      duration_ms INTEGER,
      status_code INTEGER DEFAULT 200,
      error_message TEXT,
      created_at INTEGER DEFAULT 0,
      data_source TEXT DEFAULT 'session_log',
      input_token_semantics INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE usage_daily_rollups(
      date TEXT,
      app_type TEXT DEFAULT 'claude',
      provider_id TEXT DEFAULT '',
      model TEXT DEFAULT '',
      request_model TEXT,
      pricing_model TEXT,
      request_count INTEGER DEFAULT 0,
      success_count INTEGER DEFAULT 0,
      input_tokens INTEGER DEFAULT 0,
      output_tokens INTEGER DEFAULT 0,
      cache_read_tokens INTEGER DEFAULT 0,
      cache_creation_tokens INTEGER DEFAULT 0,
      total_cost_usd TEXT DEFAULT '0',
      avg_latency_ms INTEGER NOT NULL DEFAULT 0,
      input_token_semantics INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE providers(id TEXT, name TEXT, app_type TEXT);
    CREATE TABLE session_log_sync(
      file_path TEXT PRIMARY KEY,
      last_modified INTEGER DEFAULT 0,
      last_line_offset INTEGER DEFAULT 0
    );
    CREATE TABLE model_pricing(
      model_id TEXT PRIMARY KEY,
      input_cost_per_million TEXT DEFAULT '0',
      output_cost_per_million TEXT DEFAULT '0',
      cache_read_cost_per_million TEXT DEFAULT '0',
      cache_creation_cost_per_million TEXT DEFAULT '0'
    );
    CREATE TABLE session_usage_dedup(
      data_source TEXT NOT NULL,
      request_id TEXT NOT NULL,
      semantic_id TEXT NOT NULL,
      has_entry_id INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (data_source, request_id)
    );
    CREATE INDEX idx_session_usage_dedup_semantic
      ON session_usage_dedup(data_source, semantic_id, has_entry_id);
    """

    /// 固定时区日历：让「本地日」相关断言与跑测试的机器时区无关。
    static var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return c
    }

    /// 固定时区下组装 epoch 秒。
    static func ts(_ y: Int, _ mo: Int, _ d: Int,
                   _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Int64 {
        var comp = DateComponents()
        comp.year = y; comp.month = mo; comp.day = d
        comp.hour = h; comp.minute = mi; comp.second = s
        return Int64(cal.date(from: comp)!.timeIntervalSince1970)
    }

    static func makeDB(_ name: String) throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ccusage-test-\(name)-\(UUID().uuidString).db")
        try exec(path, schema)
        return path
    }

    /// schema <13 旧库：两表都没有 input_token_semantics 列（验证降级路径）。
    ///
    /// 按正则去掉列（连同上一行的逗号），不写死缩进：`schema` 是多行字符串，会按收尾 `"""` 的
    /// 缩进剥掉每行的前导空格。早先写死 6 个空格，实际只剩 2 个，一直没匹配上——「旧库」其实
    /// 带着这一列，降级路径从没被真正测到（2026-10-15 变异测试发现）。删不干净就直接报错。
    static func makeLegacyDB(_ name: String) throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ccusage-test-\(name)-\(UUID().uuidString).db")
        let legacy = schema.replacingOccurrences(
            of: #",\s*input_token_semantics INTEGER NOT NULL DEFAULT 0"#, with: "",
            options: .regularExpression)
        guard !legacy.contains("input_token_semantics") else {
            throw NSError(domain: "fixture", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "旧库夹具没去掉 input_token_semantics 列"])
        }
        try exec(path, legacy)
        return path
    }

    static func exec(_ path: String, _ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let handle = db else {
            throw NSError(domain: "fixture", code: 1)
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(handle))
            throw NSError(domain: "fixture", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    /// 明细行插入（测试关心的列，其余走 DEFAULT）。
    static func insertLog(_ path: String, id: String,
                          app: String = "claude", model: String = "claude-sonnet-5",
                          input: Int64 = 0, output: Int64 = 0,
                          cacheRead: Int64 = 0, cacheCreation: Int64 = 0,
                          cost: Double = 0, createdAt: Int64,
                          dataSource: String = "session_log",
                          status: Int = 200, providerId: String = "_session",
                          semantics: Int64? = nil,
                          pricingModel: String? = nil, requestModel: String? = nil,
                          latencyMs: Int64 = 0, firstTokenMs: Int64? = nil) throws {
        // 可选列一律「给了才写」，好让用例区分「列为 NULL」与「列是空串/占位符」——
        // 定价基准解析对这两者的处理并不相同。
        var cols = "", vals = ""
        func opt(_ name: String, _ v: String?) {
            guard let v else { return }
            cols += ", \(name)"; vals += ", '\(v)'"
        }
        if let semantics { cols += ", input_token_semantics"; vals += ", \(semantics)" }
        if let firstTokenMs { cols += ", first_token_ms"; vals += ", \(firstTokenMs)" }
        opt("pricing_model", pricingModel)
        opt("request_model", requestModel)
        try exec(path, """
        INSERT INTO proxy_request_logs(request_id, provider_id, app_type, model,
          input_tokens, output_tokens, cache_read_tokens, cache_creation_tokens,
          total_cost_usd, status_code, created_at, data_source, latency_ms\(cols))
        VALUES('\(id)','\(providerId)','\(app)','\(model)',
          \(input),\(output),\(cacheRead),\(cacheCreation),
          '\(cost)',\(status),\(createdAt),'\(dataSource)',\(latencyMs)\(vals));
        """)
    }

    static func insertRollup(_ path: String, date: String,
                             app: String = "claude", model: String = "claude-sonnet-5",
                             requests: Int64 = 1, input: Int64 = 0, output: Int64 = 0,
                             cacheRead: Int64 = 0, cacheCreation: Int64 = 0,
                             cost: Double = 0, semantics: Int64? = nil,
                             successes: Int64? = nil, providerId: String = "",
                             avgLatencyMs: Int64 = 0) throws {
        let semCols = semantics.map { _ in ", input_token_semantics" } ?? ""
        let semVals = semantics.map { ", \($0)" } ?? ""
        // 不传 successes 时按「全部成功」写，贴近 cc-switch 真实聚合行为。
        let ok = successes ?? requests
        try exec(path, """
        INSERT INTO usage_daily_rollups(date, app_type, provider_id, model, request_count, success_count,
          input_tokens, output_tokens, cache_read_tokens, cache_creation_tokens, total_cost_usd, avg_latency_ms\(semCols))
        VALUES('\(date)','\(app)','\(providerId)','\(model)',\(requests),\(ok),
          \(input),\(output),\(cacheRead),\(cacheCreation),'\(cost)',\(avgLatencyMs)\(semVals));
        """)
    }

    /// 测试用临时目录集合，tearDown 时统一清掉（否则每跑一次测试就在 /tmp 留下几十个空目录）。
    nonisolated(unsafe) static var tempDirs: [String] = []

    private static func makeTempDir(_ prefix: String) throws -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ccusage-test-\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    static func cleanTempDirs() {
        for d in tempDirs { try? FileManager.default.removeItem(atPath: d) }
        tempDirs.removeAll()
    }

    /// 指向空临时目录的 overlay：测试不去扫真实会话日志。
    /// minRefreshInterval 传 0——测试关心的是「重扫后的结果」，不该为等一个常量窗口睡 2 秒。
    static func emptyOverlay() throws -> SessionOverlay {
        SessionOverlay(projectsDir: try makeTempDir("projects"), minRefreshInterval: 0)
    }

    /// 同上，隔离真实 ~/.omp/agent/sessions——否则本机 OMP 用量会漏进每个断言。
    static func emptyOmpOverlay() throws -> OmpOverlay {
        OmpOverlay(sessionsDir: try makeTempDir("omp"), minRefreshInterval: 0)
    }

    static func store(_ dbPath: String) throws -> UsageStore {
        UsageStore(path: dbPath, overlay: try emptyOverlay(), ompOverlay: try emptyOmpOverlay())
    }
}

extension UsageStore {
    /// 用例都是「一个 Claude 叠加层 + 一个 OMP 叠加层」，具名参数比数组清楚。
    convenience init(path: String, overlay: SessionOverlay, ompOverlay: OmpOverlay) {
        self.init(path: path, sources: [overlay, ompOverlay])
    }

    /// 只看明细部分的区间汇总（不含 rollups）。生产代码只走两表合并，用例要单独验证明细口径。
    func rangeSummaryLogsOnly(_ filter: UsageFilter) throws -> UsageSummary {
        let db = try openRO()
        defer { sqlite3_close(db) }
        return try summaryLogsOnly(db, filter)
    }
}

/// Claude Code 会话日志行，与 cc-switch session_usage.rs 测试里的 chain_line / assistant_block_with /
/// thinking_block 同形，供计时相关的用例拼日志。uuid 用编号生成，parent 填编号即可。
enum ClaudeLog {
    static func uuid(_ n: Int) -> String {
        String(format: "00000000-0000-4000-8000-0000000000%02x", n)
    }

    /// 一行不带用量的日志（用户消息、工具结果、attachment），只有链信息。
    static func chain(_ kind: String, _ n: Int, parent: Int?, _ ts: String) -> String {
        let p = parent.map { "\"\(uuid($0))\"" } ?? "null"
        return #"{"parentUuid":\#(p),"type":"\#(kind)","uuid":"\#(uuid(n))","timestamp":"\#(ts)","sessionId":"session-t"}"#
    }

    /// 一条回复里的一个内容块，同一条回复的各块共用 message.id。主会话整条回复结束时一次写完、各块都带
    /// 最终用量；子代理逐块写，非末块只带当时的输出、没有 stop_reason（finished: false）。
    static func block(_ msg: String, _ n: Int, parent: Int, index: Int, _ ts: String,
                      output: Int = 900, finished: Bool = true,
                      model: String = "claude-opus-4-8") -> String {
        let stop = finished ? #""tool_use""# : "null"
        return #"{"parentUuid":"\#(uuid(parent))","type":"assistant","uuid":"\#(uuid(n))","apiBlockIndex":\#(index),"message":{"id":"\#(msg)","model":"\#(model)","usage":{"input_tokens":10,"output_tokens":\#(output),"cache_read_input_tokens":0,"cache_creation_input_tokens":0},"stop_reason":\#(stop)},"timestamp":"\#(ts)","sessionId":"session-t"}"#
    }

    /// 回复的第一块，带 Claude Code 记的 thinkingDurationMs（从这一块的 content_block_start 计到
    /// content_block_stop）。firstType 是 content[0] 的类型，默认思考块。
    static func thinking(_ msg: String, _ n: Int, parent: Int, _ ts: String, durationMs: Int,
                         output: Int = 900, finished: Bool = true, firstType: String = "thinking",
                         model: String = "claude-opus-4-8") -> String {
        let stop = finished ? #""tool_use""# : "null"
        return #"{"parentUuid":"\#(uuid(parent))","type":"assistant","uuid":"\#(uuid(n))","message":{"id":"\#(msg)","model":"\#(model)","content":[{"type":"\#(firstType)","thinking":""}],"usage":{"input_tokens":10,"output_tokens":\#(output),"cache_read_input_tokens":0,"cache_creation_input_tokens":0},"stop_reason":\#(stop)},"thinkingDurationMs":\#(durationMs),"apiBlockIndex":0,"timestamp":"\#(ts)","sessionId":"session-t"}"#
    }

    /// 新版 Claude Code 每发一次 API 请求写的一行（不在对话链上，没有 uuid），同上游 api_request_line。
    static func apiRequest(_ id: String, _ ts: String) -> String {
        #"{"type":"api-request","sessionId":"session-t","id":"\#(id)","timestamp":"\#(ts)","querySource":"sdk","requestDigest":"digest-same"}"#
    }

    /// 给回复块加上指向那次 API 请求的 requestRef（同上游 with_request_ref：插在第一个 `{` 后面）。
    static func withRequestRef(_ block: String, _ requestId: String) -> String {
        #"{"requestRef":"\#(requestId)","#  + block.dropFirst()
    }

    /// 不带 uuid 也不带用量的大行（形如带图片的 api-request-blob），用来把起点行推出回看窗口。
    static func padding(bytes: Int) -> String {
        #"{"type":"api-request-blob","blob":"\#(String(repeating: "x", count: bytes))"}"#
    }
}
