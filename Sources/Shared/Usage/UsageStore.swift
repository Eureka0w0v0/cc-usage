import Foundation
import SQLite3

// cc-switch 用量数据层：只读 ~/.cc-switch/cc-switch.db，聚合出「区间摘要 / 走势 / 累计」。
// 口径逐字对齐 cc-switch 的 usage_stats.rs（get_usage_summary / get_usage_summary_by_app /
// get_daily_trends）——「近期明细」proxy_request_logs 与「历史日聚合」usage_daily_rollups
// 两表合并：
//   Tokens Processed = fresh_input + output + cache_creation + cache_read
//   fresh_input      = 按行 input_token_semantics 归一（sql_helpers.rs v13）：legacy 行
//                      codex 系减 cache_read，total 行再减 cache_creation，fresh 行原样；
//                      旧库（schema <13，无该列）沿用旧口径：codex/gemini 减 cache_read
//   Cache Hit Rate   = cache_read / (fresh_input + cache_creation + cache_read)
//   summary(区间)    = logs 部分(created_at∈区间) + rollups 部分(r.date∈边界对齐后的整日区间)
//   trend ≤24h       = 小时桶，仅 proxy_request_logs（近期都在明细表）
//   trend >24h       = 天桶，本地日；proxy_request_logs(明细) 按 localtime 日 + usage_daily_rollups(历史) 合并，空桶补 0
//   防重叠           = rollups 只取「完全落在区间内的整本地日」(compute_rollup_date_bounds)，
//                      边界不足整日的那天交给 logs（按精确 created_at）——同一天不双算。
//   跨源去重         = effective_usage_log_filter：session 行若已有匹配 proxy 行则剔除。
//                      本机无 'proxy' 行，此过滤恒为 no-op（已验证），但忠实照搬。
//
// 文件划分（同一个 UsageStore 类型，按职责拆 extension）：
//   UsageStore.swift          连接 / overlay 合并 / rollup 边界 / schema 探测 / 公开入口
//   UsageStore+Summary.swift  区间汇总（logs + rollups 两表合并、按 app 分组）
//   UsageStore+Trend.swift    小时桶 / 天桶走势、最后活动时间
//   UsageStore+RequestLogs.swift  Request Logs 分页与详情（归并在 RequestLogMerge.swift，纯函数）
//   UsageStore+Stats.swift    Provider Stats / Model Stats / 按来源（聚合在 OverlayStats.swift，纯函数）
//   UsageSQL.swift            与 usage_stats.rs 逐字对齐的 SQL 片段
//   UsageModels.swift         对外数据模型；SQLiteSupport.swift  sqlite3 小工具

/// 线程安全：自身状态只有不可变的 path 和 pending，每次查询独立开只读连接，
/// 各叠加层和合并器内部有自己的锁——可安全从任意线程调用（后台 reload / 桥接队列都依赖这点）。
public final class UsageStore: @unchecked Sendable {
    public static let defaultPath =
        (NSHomeDirectory() as NSString).appendingPathComponent(".cc-switch/cc-switch.db")

    private let path: String
    /// 各叠加层的待入库行合并成的一份（见 PendingRowsMerger）。
    private let pending: PendingRowsMerger
    /// 叠加层可注入：测试用独立实例（空目录）隔离真实会话日志，生产默认共享单例。
    public init(path: String = UsageStore.defaultPath,
                sources: [PendingUsageSource] = [SessionOverlay.shared, OmpOverlay.shared]) {
        self.path = path
        self.pending = PendingRowsMerger(sources)
    }

    // 只读打开（绝不写库，也不改它的日志模式、不替它建旁文件）
    func openRO() throws -> OpaquePointer {
        let handle = try Self.openReadOnly(path)
        // 装内置定价兜底表(TEMP;只读库照样可建,temp 库独立于主库)。用于给
        // cc-switch 尚未收录定价、成本被写成 0 的行现场补算。建表失败不致命：
        // costL/costR 的子查询取不到行会回落 0,即旧行为。
        ModelPricing.installFallbackTable(handle)
        return handle
    }

    /// mode=ro 打开；遇到「WAL 库、旁边没有 -wal」就改用 immutable 重开。
    ///
    /// cc-switch v4.0.40（#9820）起每次开库都把库切成 WAL。它正常退出时最后一个连接做完 checkpoint、删掉 -wal 和 -shm；
    /// 系统自带的 SQLite 这时不肯给只读连接建旁文件，第一条语句就报 SQLITE_CANTOPEN（「unable to open database file」）。
    /// 没有 -wal 说明主文件就是全部已提交的数据，immutable=1（不加锁、不碰旁文件）读出来是完整的。有 -wal 时绝不能
    /// 这样做——immutable 会无视 WAL 里还没 checkpoint 的行（实测），只能照常返回、让后面的查询如实报错。
    /// immutable 不加锁：读的那几毫秒里 cc-switch 恰好启动并 checkpoint，这一次可能读到新旧混杂的页；
    /// 下一次刷新时旁文件已经在了，会走回正常路径。
    static func openReadOnly(_ path: String,
                             walExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) throws -> OpaquePointer {
        let handle = try openHandle("file:\(path)?mode=ro")
        guard shouldReopenImmutable(probe: probe(handle), walExists: walExists(path + "-wal")) else { return handle }
        sqlite3_close(handle)
        return try openHandle("file:\(path)?mode=ro&immutable=1")
    }

    /// 只看主码（扩展码的低 8 位就是主码）：只有「打不开」且没有 -wal 时才改用 immutable。
    static func shouldReopenImmutable(probe rc: Int32, walExists: Bool) -> Bool {
        (rc & 0xFF) == SQLITE_CANTOPEN && !walExists
    }

    private static func openHandle(_ uri: String) throws -> OpaquePointer {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close(db) }
            throw UsageStoreError.open(rc)
        }
        sqlite3_busy_timeout(handle, 2000)
        return handle
    }

    /// 读一次 schema：WAL 的旁文件要到第一条语句才打开，打开阶段的错误在这里暴露。返回 SQLITE_OK 或出错的返回码。
    private static func probe(_ db: OpaquePointer) -> Int32 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &stmt, nil)
        guard rc == SQLITE_OK else { return rc }
        let step = sqlite3_step(stmt)
        return step == SQLITE_ROW || step == SQLITE_DONE ? SQLITE_OK : step
    }

    /// prepare + 绑定；失败抛 .prepare(sql)。调用方负责 sqlite3_finalize（通常 defer）。
    func prepare(_ db: OpaquePointer, _ sql: String, _ binds: [SQLBind] = []) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw UsageStoreError.prepare(sql)
        }
        SQLite.bindAll(stmt, binds)
        return stmt
    }

    /// 走一步：有行 true，走完 false，其余返回码抛 .step。查询半路出错（库损坏、被占用、SUM 溢出）不能当成
    /// 「没有更多行」，否则部分聚合会被当真值显示。
    func stepRow(_ stmt: OpaquePointer?, _ sql: String) throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case let rc: throw UsageStoreError.step(rc, sql)
        }
    }

    // MARK: - 增量叠加（SessionOverlay + OmpOverlay）
    //
    // 两层都只叠加「cc-switch 迟早会入库、但现在还没入库」的增量，入库后自动收敛、数字无缝交接：
    //   * SessionOverlay —— Claude Code（~/.claude/projects），按 session_log_sync 游标续读；
    //   * OmpOverlay —— Oh My Pi（cc-switch v4.0.22 起自己导入，app_type omp）。产出上游全量导入会得到的
    //     行，按 request_id 剔除已在库里或账本里的；cc-switch 低于 4.0.22 时它就是 OMP 用量的唯一来源。
    //
    // 两者经 PendingUsageSource 产出同一种 OverlayRow，各自带 appType / providerName / 状态码。合并（按 request_id
    // 去重兜底）在 PendingRowsMerger 里做，来源的行没变时复用上次的结果；这里只按查询条件过滤。

    /// 取符合过滤条件的增量行。overlay 行 pricing_model 为空 → 有效计价模型回落 model,
    /// 与库内 session 行口径一致。
    func overlayRows(_ db: OpaquePointer, _ f: UsageFilter) -> [OverlayRow] {
        var rows = pending.rows(db: db)
        if let at = f.appType { rows = rows.filter { $0.appType == at } }
        if let s = f.start { rows = rows.filter { $0.createdAt >= s } }
        if let e = f.end { rows = rows.filter { $0.createdAt <= e } }
        if let pn = f.providerName { rows = rows.filter { $0.providerName == pn } }
        if let match = modelMatch(db, f.model) { rows = rows.filter { match.matches($0.model) } }
        return rows
    }

    /// LogQueryFilter 版(Tabs 用):多两个维度——provider 名与状态码。
    /// 状态码按行自带的比(SessionOverlay 恒 200,OmpOverlay 有 499 / 500);provider 展示名由行自带。
    func overlayLogRows(_ db: OpaquePointer, _ f: LogQueryFilter) -> [OverlayRow] {
        let rows = overlayRows(db, UsageFilter(start: f.start, end: f.end, appType: f.appType,
                                               providerName: f.providerName, model: f.model))
        guard let sc = f.statusCode else { return rows }
        return rows.filter { $0.statusCode == Int64(sc) }
    }

    /// 把增量行累加进汇总(claude 的 fresh_input = input,无 cache 扣减)。
    func addOverlay(_ s: inout UsageSummary, _ rows: [OverlayRow]) {
        guard !rows.isEmpty else { return }
        s.requests += rows.count
        // 请求数照算全部行；成功只认 2xx——OMP 的中断 / 报错请求（499 / 500）不算成功。
        s.successes += rows.lazy.filter(\.isSuccess).count
        for r in rows {
            s.input += r.input
            s.output += r.output
            s.creation += r.cacheCreation
            s.hit += r.cacheRead
            s.cost += r.totalCost
        }
    }

    // MARK: - rollup 日期边界（对齐 usage_stats.rs::compute_rollup_date_bounds）
    //
    // rollups 只纳入「完全落在区间内的整本地日」：区间起点非本地零点 → 从次日起；
    // 区间终点非本地 23:59 → 到前一日止。边界不足整日的那天由 logs(精确 created_at)覆盖，
    // 避免与 rollups 双算。isEmpty=true 时（start>end）用 "1=0" 让 rollups 部分为空。
    struct RollupBounds { var start: String?; var end: String?; var isEmpty: Bool }

    // internal（而非 private）：整日边界对齐是防双算的关键逻辑，单测直接驱动；不碰库，不用造实例。
    static func rollupDateBounds(_ startTs: Int64?, _ endTs: Int64?, _ cal: Calendar) -> RollupBounds {
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.timeZone = cal.timeZone
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"

        var startStr: String? = nil
        if let s = startTs {
            let d = Date(timeIntervalSince1970: TimeInterval(s))
            let c = cal.dateComponents([.hour, .minute, .second], from: d)
            let day0 = cal.startOfDay(for: d)
            if (c.hour ?? 0) == 0 && (c.minute ?? 0) == 0 && (c.second ?? 0) == 0 {
                startStr = fmt.string(from: day0)
            } else if let next = cal.date(byAdding: .day, value: 1, to: day0) {
                startStr = fmt.string(from: next)
            }
        }
        var endStr: String? = nil
        if let e = endTs {
            let d = Date(timeIntervalSince1970: TimeInterval(e))
            let c = cal.dateComponents([.hour, .minute], from: d)
            let day0 = cal.startOfDay(for: d)
            if (c.hour ?? 0) == 23 && (c.minute ?? 0) == 59 {
                endStr = fmt.string(from: day0)
            } else if let prev = cal.date(byAdding: .day, value: -1, to: day0) {
                endStr = fmt.string(from: prev)
            }
        }
        var empty = false
        if let a = startStr, let b = endStr, a > b { empty = true }
        return RollupBounds(start: startStr, end: endStr, isEmpty: empty)
    }

    // MARK: - schema 探测与按库选片段

    /// 本库是否有 v13 的 input_token_semantics 列。
    func hasSemantics(_ db: OpaquePointer) -> Bool {
        SQLite.hasColumn(db, "proxy_request_logs", "input_token_semantics")
    }
    /// TEMP 兜底定价表是否建成（openRO 里装的）。建不成时 costSQL 必须退化，
    /// 否则相关子查询在 prepare 阶段解析不到表名，会让每一条查询直接抛错。
    func hasFallbackPricing(_ db: OpaquePointer) -> Bool {
        SQLite.exists(db, "SELECT 1 FROM sqlite_temp_master WHERE type='table' AND name='\(ModelPricing.fallbackTable)'")
    }
    /// 按当前库 schema 选 fresh_input 表达式。
    func freshInput(_ db: OpaquePointer, _ alias: String) -> String {
        hasSemantics(db) ? Self.freshInputV13(alias) : Self.freshInputLegacy(alias)
    }
    /// 按当前库 schema 生成跨源去重过滤（明细表别名 l）。所有读明细的路径都要带它。
    func effectiveUsageFilter(_ db: OpaquePointer) -> String {
        Self.effectiveUsageFilterL(hasSemantics: hasSemantics(db),
                                   hasRequestModel: SQLite.hasColumn(db, "proxy_request_logs", "request_model"))
    }
    /// 单行「真实消耗 Tokens」= 新增输入 + 输出 + 缓存写入 + 缓存命中，与 Hero 的
    /// `UsageSummary.tokensProcessed` 同口径（对齐 sql_helpers.rs::real_total_tokens_sql，
    /// 上游 bc4d1a50）。分组统计的 total_tokens 都用它，保证各行之和等于顶部总数。
    func realTotalTokens(_ db: OpaquePointer, _ alias: String) -> String {
        "((\(freshInput(db, alias))) + \(alias).output_tokens"
            + " + \(alias).cache_creation_tokens + \(alias).cache_read_tokens)"
    }
    /// 统计表「命中率」的两列（上游 v4.0.40 a9b43b892）：缓存命中之和、可缓存输入之和（新增输入 + 缓存写入 + 缓存命中，
    /// 与指标卡同口径）。明细和 rollup 两侧都用，列序固定：命中在前、可缓存在后。
    func cacheSums(_ db: OpaquePointer, _ alias: String) -> String {
        "COALESCE(SUM(\(alias).cache_read_tokens), 0) AS cache_read, "
            + "COALESCE(SUM((\(freshInput(db, alias))) + \(alias).cache_creation_tokens + \(alias).cache_read_tokens), 0) AS cacheable"
    }
    /// 成本（明细表侧）：库里已有正成本优先，未定价行按内置表现场补算(见 ModelPricing)。
    /// 用户在 cc-switch 里改过的价永远优先，绝不被内置表覆盖。
    func costL(_ db: OpaquePointer) -> String {
        ModelPricing.costSQL(
            alias: "l",
            multiplier: CostMultiplier.sql("l.cost_multiplier"),
            hasSemantics: hasSemantics(db), hasFallbackTable: hasFallbackPricing(db),
            hasRequestModel: SQLite.hasColumn(db, "proxy_request_logs", "request_model"), perRequest: true)
    }
    /// 成本（rollups 侧）。该表没有 cost_multiplier 列，倍率恒 1。
    func costR(_ db: OpaquePointer) -> String {
        ModelPricing.costSQL(
            alias: "r", multiplier: "1.0",
            hasSemantics: hasSemantics(db), hasFallbackTable: hasFallbackPricing(db),
            hasRequestModel: SQLite.hasColumn(db, "usage_daily_rollups", "request_model"), perRequest: false)
    }

    /// 缺省时间窗填充：start 缺省 = 本地今日零点，end 缺省 = now（snapshot / trendBuckets 共用）。
    private func resolvedFilter(_ filter: UsageFilter, now: Date, _ cal: Calendar) -> UsageFilter {
        var f = filter
        f.start = filter.start ?? Int64(cal.startOfDay(for: now).timeIntervalSince1970)
        f.end = filter.end ?? Int64(now.timeIntervalSince1970)
        return f
    }

    // MARK: - 公开入口

    /// 按过滤条件生成快照（区间汇总 + 累计 + 走势）。
    ///
    /// includeCumulative=false 时跳过那次无时间窗的全库聚合：它要带着跨源去重的相关
    /// 子查询逐行扫完 proxy_request_logs + rollups（本机实测 ~27ms），而菜单栏路径
    /// 只读 today/trend/lastEventAt，累计值拿了就扔——默认 5 秒一刷即每秒白燃 CPU。
    /// Widget 要显示累计，保持传 true。
    public func snapshot(filter: UsageFilter, now: Date = Date(), calendar: Calendar = .current,
                         includeCumulative: Bool = true) throws -> UsageSnapshot {
        let db = try openRO()
        defer { sqlite3_close(db) }

        let f = resolvedFilter(filter, now: now, calendar)
        let range = try summary(db, f, calendar)
        let cumulative = includeCumulative
            ? try summary(db, UsageFilter(appType: filter.appType, model: filter.model), calendar)
            : UsageSummary()
        let tr = try trend(db, f, calendar)
        let lastTs = lastEventTs(db)

        return UsageSnapshot(
            today: range,
            cumulative: cumulative,
            trend: tr,
            generatedAt: now,
            lastEventAt: lastTs.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        )
    }

    /// 只算走势（get_usage_trends 桥接用）：面板每个刷新 tick 都会调，snapshot 里顺带的
    /// 「区间 + 累计」共 4 次聚合在那条路径全是白算——这里跳过。缺省窗口/粒度与 snapshot 一致。
    public func trendBuckets(filter: UsageFilter, now: Date = Date(), calendar: Calendar = .current) throws -> [TrendBucket] {
        let db = try openRO()
        defer { sqlite3_close(db) }
        return try trend(db, resolvedFilter(filter, now: now, calendar), calendar)
    }

    /// 便捷：默认「今日」快照（widget 用）。
    public func snapshot(now: Date = Date(), calendar: Calendar = .current) throws -> UsageSnapshot {
        let dayStart = Int64(calendar.startOfDay(for: now).timeIntervalSince1970)
        return try snapshot(filter: UsageFilter(start: dayStart, end: Int64(now.timeIntervalSince1970)),
                            now: now, calendar: calendar)
    }

    /// 只算某个时间窗的汇总（不含 trend），用于「近5小时 / 本周」这类常驻指标。两表合并。
    public func rangeSummary(_ filter: UsageFilter, calendar: Calendar = .current) throws -> UsageSummary {
        let db = try openRO()
        defer { sqlite3_close(db) }
        return try summary(db, filter, calendar)
    }
}
