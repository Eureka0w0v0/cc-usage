import Foundation

// MARK: - 数据模型

public struct UsageSummary: Sendable {
    public var requests: Int = 0
    public var successes: Int = 0
    public var input: Int64 = 0
    public var output: Int64 = 0
    public var creation: Int64 = 0
    public var hit: Int64 = 0
    public var cost: Double = 0

    /// 成功率（百分比）。对齐 usage_stats.rs：无请求时返回 **0** 而非 100。
    /// 早前桥接层给面板直接写死 100，属于潜伏的错值——只是当前 embed 不渲染
    /// summary 的这个字段（只有 ProviderStatsTable 渲染成功率，走的是另一条路）。
    public var successRate: Double {
        requests > 0 ? Double(successes) / Double(requests) * 100 : 0
    }
    public var tokensProcessed: Int64 { input + output + creation + hit }
    public var cacheHitRate: Double {
        let denom = Double(input + creation + hit)
        return denom > 0 ? Double(hit) / denom : 0
    }
}

public struct TrendBucket: Sendable {
    public var startTs: Int64
    public var requestCount: Int = 0
    public var input: Int64 = 0
    public var output: Int64 = 0
    public var creation: Int64 = 0
    public var hit: Int64 = 0
    public var cost: Double = 0
    public var tokens: Int64 { input + output + creation + hit }
}

public struct UsageSnapshot: Sendable {
    public var today: UsageSummary
    public var cumulative: UsageSummary
    public var trend: [TrendBucket]
    public var generatedAt: Date
    public var lastEventAt: Date?
}

public enum UsageStoreError: Error, CustomStringConvertible {
    case open(Int32)
    case prepare(String)
    case step(Int32, String)
    public var description: String {
        switch self {
        case .open(let rc): return "cannot open database (sqlite rc=\(rc))"
        case .prepare(let sql): return "failed to prepare SQL: \(sql)"
        case .step(let rc, let sql): return "failed to read rows (sqlite rc=\(rc)): \(sql)"
        }
    }
}

// MARK: - 数据仓库

/// 查询过滤条件：时间窗 + 来源(app) + Provider + 模型（对齐上游 get_usage_summary /
/// get_usage_summary_by_app / get_daily_trends 的入参，四个接口都吃 provider_name）。
public struct UsageFilter: Sendable {
    public var start: Int64?
    public var end: Int64?
    public var appType: String?       // nil = 全部；已折叠值，如 "claude"
    public var providerName: String?  // nil = 全部；按展示名精确匹配（含 "Claude (Session)" 等占位名）
    public var model: String?         // nil = 全部
    public init(start: Int64? = nil, end: Int64? = nil, appType: String? = nil,
                providerName: String? = nil, model: String? = nil) {
        self.start = start; self.end = end; self.appType = appType
        self.providerName = providerName; self.model = model
    }
}

// MARK: - Tabs 数据模型（对齐 cc-switch types/usage.ts，字段名 = camelCase 的 snake→camel 源）

/// 请求日志 / Provider 统计 / 模型统计 三个 Tab 共用的查询过滤条件。
/// 口径对齐 usage_stats.rs：appType 折叠 claude-desktop→claude，providerName 按展示名
/// 精确匹配（含 "Claude (Session)" 等会话占位名），model 按「有效计价模型」匹配。
public struct LogQueryFilter: Sendable {
    public var start: Int64?
    public var end: Int64?
    public var appType: String?
    public var providerName: String?
    public var model: String?
    public var statusCode: Int?     // 仅 requestLogs 用
    public init(start: Int64? = nil, end: Int64? = nil, appType: String? = nil,
                providerName: String? = nil, model: String? = nil, statusCode: Int? = nil) {
        self.start = start; self.end = end; self.appType = appType
        self.providerName = providerName; self.model = model; self.statusCode = statusCode
    }
}

/// 对齐 RequestLogDetail（usage_stats.rs）→ RequestLog（types/usage.ts）。
public struct RequestLogRow: Sendable, Equatable {
    public var requestId: String
    public var providerId: String
    public var providerName: String
    public var appType: String
    public var model: String
    public var requestModel: String?
    public var pricingModel: String?
    public var costMultiplier: String
    public var inputTokens: Int64
    public var outputTokens: Int64
    public var cacheReadTokens: Int64
    public var cacheCreationTokens: Int64
    /// 新增输入：input 去掉其中已含的缓存部分（Codex 等的 input 含缓存读写），与汇总同一口径（freshInput）。
    /// 上游 v4.0.38（#8191）起由后端给、前端直接读，不再自己减。
    public var freshInputTokens: Int64
    public var inputCostUsd: String
    public var outputCostUsd: String
    public var cacheReadCostUsd: String
    public var cacheCreationCostUsd: String
    public var totalCostUsd: String
    public var isStreaming: Bool
    public var latencyMs: Int64
    public var firstTokenMs: Int64?
    public var durationMs: Int64?
    public var statusCode: Int
    public var errorMessage: String?
    public var createdAt: Int64
    public var dataSource: String?
    /// 思考强度（low / medium / high / xhigh / max…）。日志或库里没记为 nil，不猜默认档位。
    public var reasoningEffort: String?
}

public struct RequestLogPage: Sendable {
    public var rows: [RequestLogRow]
    public var total: Int
}

/// 统计表「速度 / 首字」两列的原料（对齐 usage_stats.rs v4.0.12 ProviderStats / ModelStats 的六个字段）。
/// 速度 = 输出之和 ÷ 时长之和，前端自己除；精确和估算两组口径不同，分开累计，界面上没有精确值时才用估算值、带 ≈。
public struct StatsPerformance: Sendable, Equatable {
    /// 精确速度分子：路由记的、有首字、输出 ≥ 100、生成窗口 ≥ 100ms 的明细行的输出之和。
    public var speedOutputTokens: Int64 = 0
    /// 精确速度分母：同一批行的（耗时 − 首字）之和，毫秒。
    public var speedGenerationMs: Int64 = 0
    /// 估算速度分子：会话日志导入、输出 ≥ 200、耗时 ≥ 1s 的明细行的输出之和。
    public var estSpeedOutputTokens: Int64 = 0
    /// 估算速度分母：同一批行的耗时（含首字等待）之和，毫秒。
    public var estSpeedDurationMs: Int64 = 0
    /// 首字中位数：路由记的成功行；没有这样的行为 nil。
    public var firstTokenMedianMs: Int64?
    /// 估算首字中位数：会话日志导入、按时间戳推出了首字的行。
    public var estFirstTokenMedianMs: Int64?

    public init() {}
}

/// 统计表「命中率」一列的分子分母（对齐上游 v4.0.40 ProviderStats / ModelStats 的 cache_read_tokens /
/// cacheable_input_tokens）。命中率 = 缓存命中 ÷ 可缓存输入，与指标卡同口径，前端自己除；分母为 0 时前端显示「—」。
public struct CacheTotals: Sendable, Equatable {
    /// 缓存命中 Tokens：命中率的分子。
    public var readTokens: Int64 = 0
    /// 可缓存输入 = 新增输入（按 input_token_semantics 归一）+ 缓存写入 + 缓存命中：命中率的分母。
    public var cacheableInputTokens: Int64 = 0

    public init(readTokens: Int64 = 0, cacheableInputTokens: Int64 = 0) {
        self.readTokens = readTokens
        self.cacheableInputTokens = cacheableInputTokens
    }

    mutating func add(_ o: CacheTotals) {
        readTokens += o.readTokens
        cacheableInputTokens += o.cacheableInputTokens
    }
}

/// 对齐 ProviderStats（types/usage.ts）。
public struct ProviderStatRow: Sendable {
    public var providerId: String
    public var appType: String
    public var providerName: String
    public var requestCount: Int64
    public var totalTokens: Int64
    public var totalCost: Double
    public var successRate: Double
    public var avgLatencyMs: Int64
    public var performance = StatsPerformance()
    public var cache = CacheTotals()
}

/// 对齐 ModelStats（types/usage.ts）。
public struct ModelStatRow: Sendable {
    public var model: String
    public var requestCount: Int64
    public var totalTokens: Int64
    public var totalCost: Double
    public var avgCostPerRequest: Double
    /// v4 前端必填：缺了切到模型页签整页白屏。
    public var successRate: Double = 0
    public var performance = StatsPerformance()
    public var cache = CacheTotals()
}
