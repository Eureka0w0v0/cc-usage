import Foundation

// 与 cc-switch usage_stats.rs / sql_helpers.rs 逐字对齐的 SQL 片段。别名约定：
// l = proxy_request_logs（明细）、r = usage_daily_rollups（历史日聚合）、p / p2 = providers。
extension UsageStore {
    /// 折叠 claude-desktop→claude（仅过滤/分组口径，行投影仍返回原始 app_type）。
    static let foldedAppL = "CASE WHEN l.app_type='claude-desktop' THEN 'claude' ELSE l.app_type END"
    /// 有效计价模型：pricing_model 非空优先，NULL/'' 回落 model。
    static let effectiveModelL = "COALESCE(NULLIF(l.pricing_model, ''), l.model)"
    /// cache 归一化 input（对齐 sql_helpers.rs::fresh_input_sql，v13 语义）：
    /// input_token_semantics 0=legacy（codex 系 input 含 cache_read）、
    /// 1=total（还含 cache_creation）、2=fresh（已归一，原样返回）。
    static func freshInputV13(_ a: String) -> String {
        """
        CASE WHEN \(a).input_token_semantics = 2 THEN \(a).input_tokens
             WHEN \(a).app_type IN \(cacheInclusiveApps) AND \(a).input_token_semantics = 1
                  AND \(a).input_tokens >= (\(a).cache_read_tokens + \(a).cache_creation_tokens)
                  THEN (\(a).input_tokens - \(a).cache_read_tokens - \(a).cache_creation_tokens)
             WHEN \(a).app_type IN \(cacheInclusiveApps) AND \(a).input_token_semantics = 0
                  AND \(a).input_tokens >= \(a).cache_read_tokens
                  THEN (\(a).input_tokens - \(a).cache_read_tokens)
             ELSE \(a).input_tokens END
        """
    }
    /// input_tokens 含 cache 的应用（v13 口径，对齐 sql_helpers.rs 的 CACHE_INCLUSIVE_APP_TYPES）。`agy` 是上游 v4.0.46 加的：
    /// 它的代理行同 Gemini 口径，会话导入行逐行标成 fresh、不受影响。
    static let cacheInclusiveApps = "('codex','gemini','grokbuild','agy')"
    /// cache 归一化 input（schema <13 旧库：无 input_token_semantics 列，行为与旧版完全一致）。
    static func freshInputLegacy(_ a: String) -> String {
        "CASE WHEN \(a).app_type IN ('codex','gemini') AND \(a).input_tokens >= \(a).cache_read_tokens THEN (\(a).input_tokens - \(a).cache_read_tokens) ELSE \(a).input_tokens END"
    }

    /// provider 展示名：providers.name 优先，会话占位 provider_id 映射为可读名
    /// （对齐 usage_stats.rs::provider_name_coalesce）。proxy_request_logs 与 usage_daily_rollups
    /// 的 (provider_id, app_type) 同形，两张表都能当 log 别名。
    static func providerNameSQL(log l: String, provider p: String) -> String {
        """
        COALESCE(\(p).name, CASE \(l).provider_id
            WHEN '_session' THEN 'Claude (Session)'
            WHEN '_codex_session' THEN 'Codex (Session)'
            WHEN '_gemini_session' THEN 'Gemini (Session)'
            WHEN '_opencode_session' THEN 'OpenCode (Session)'
            WHEN '_grok_session' THEN 'Grok Build (Session)'
            WHEN '_agy_session' THEN 'Antigravity (Session)'
            WHEN '_kimi_session' THEN 'Kimi Code (Session)'
            WHEN '_copilot_session' THEN 'Copilot CLI (Session)'
            WHEN '_workbuddy_session' THEN 'WorkBuddy (Session)'
            WHEN '_codebuddy_session' THEN 'CodeBuddy (Session)'
            WHEN '_dsh_session' THEN 'DeepSeek Harness (Session)'
            WHEN '_dsh_account_session' THEN 'DeepSeek Harness (OAuth)'
            WHEN '_qoder_session' THEN 'Qoder CLI (Session)'
            WHEN '_qoder_cn_session' THEN 'Qoder CLI CN (Session)'
            WHEN '_mcode_session' THEN 'MiniMax Code (Session)'
            WHEN '_pi_session' THEN 'Pi (Session)'
            WHEN '_zcode_session' THEN 'ZCode (Session)'
            WHEN '_omp_session' THEN 'Oh My Pi (Session)'
            ELSE \(l).provider_id END)
        """
    }
    /// providers 表 LEFT JOIN（对齐 providers_join）：主键即 (id, app_type)，至多 1:1，不放大行数。
    static func providersJoin(log l: String, provider p: String) -> String {
        "LEFT JOIN providers \(p) ON \(l).provider_id = \(p).id AND \(l).app_type = \(p).app_type"
    }
    /// 只有传了 provider 筛选才 JOIN（对齐上游 detail_join / rollup_join 的条件拼接）；
    /// 不传时 SQL 与旧版逐字相同。
    static func providersJoinIf(_ providerName: String?, log l: String, provider p: String) -> String {
        providerName == nil ? "" : " " + providersJoin(log: l, provider: p)
    }
    /// 明细表侧（别名 l / p）的现成片段，Tabs 查询恒带 JOIN。
    static let providerNameCoalesce = providerNameSQL(log: "l", provider: "p")
    static let providersJoinL = providersJoin(log: "l", provider: "p")

    // ── usage_daily_rollups(别名 r) 侧的对应片段，供两表合并的 summary/trend/by-app 使用 ──
    /// 折叠 claude-desktop→claude（rollups 侧）。
    static let foldedAppR = "CASE WHEN r.app_type='claude-desktop' THEN 'claude' ELSE r.app_type END"
    /// 有效计价模型（rollups 侧）。
    static let effectiveModelR = "COALESCE(NULLIF(r.pricing_model, ''), r.model)"
    /// 跨源去重时的 app_type 匹配（对齐 usage_stats.rs::dedup_app_type_match_sql）：
    /// Claude Code 与 Claude Desktop 共用同一套 message id —— 走 Desktop 网关的请求以
    /// `claude-desktop` 落 proxy 行，而 session 导入器以 `claude` 落 session_log 行。
    /// 故 `claude` 的 session 行必须也能匹配 `claude-desktop` 的 proxy 行，否则同一笔
    /// 请求被双算。其余 app_type 保持精确比较，避免不同上游之间误撞。
    /// 注意：这是比展示口径折叠（foldedAppL）更窄的匹配 —— 只放宽 claude 一侧。
    static func dedupAppTypeMatch(_ left: String, _ right: String) -> String {
        "\(left) IN (\(right), CASE WHEN \(right)='claude' THEN 'claude-desktop' ELSE \(right) END)"
    }
    // ── 速度 / 首字（对齐 usage_stats.rs 的四个 *_eligible_sql，别名 l；v4.0.41 之后 d4290287b 加了 2xx 和速度上限）──
    // 会话日志导入的行也可能有首字（按时间戳推出来的），所以先按来源分开，不能只看有没有首字。

    /// 精确速度的输出门槛（SPEED_MIN_OUTPUT_TOKENS）：工具调用这类短输出不算速度。
    static let speedMinOutputTokens: Int64 = 100
    /// 精确速度的生成窗口门槛（SPEED_MIN_GENERATION_MS）：短于它多半是中转站缓冲后一次性吐出。
    static let speedMinGenerationMs: Int64 = 100
    /// 估算速度的输出门槛（SPEED_ESTIMATE_MIN_OUTPUT_TOKENS）：估算耗时含首字等待，输出越少越偏低。
    static let speedEstimateMinOutputTokens: Int64 = 200
    /// 估算速度的耗时门槛（SPEED_ESTIMATE_MIN_DURATION_MS）：不到 1 秒多半是起点取晚了。
    static let speedEstimateMinDurationMs: Int64 = 1000
    /// 速度上限 tok/s（SPEED_MAX_TPS）：超过的样本是整包突发或异常计时（整段工具调用末帧一次吐出），不算速度。
    static let speedMaxTps: Int64 = 10_000
    private static let dataSourceL = "COALESCE(l.data_source,'proxy')"
    private static let successL = "l.status_code >= 200 AND l.status_code < 300"
    /// 精确速度：路由记的、成功、有首字（不为负）、输出够长、生成窗口（耗时 − 首字）够长、不超过速度上限。
    static let speedEligibleL = "\(dataSourceL) = 'proxy' AND \(successL)"
        + " AND l.first_token_ms IS NOT NULL AND l.first_token_ms >= 0"
        + " AND l.output_tokens >= \(speedMinOutputTokens)"
        + " AND (l.latency_ms - l.first_token_ms) >= \(speedMinGenerationMs)"
        + " AND l.output_tokens * 1000 <= \(speedMaxTps) * (l.latency_ms - l.first_token_ms)"
    /// 估算速度：会话日志导入、成功、输出够长、估算耗时够长、不超过速度上限；按整段耗时算，不减推出来的首字。
    static let speedEstimateEligibleL = "\(dataSourceL) <> 'proxy' AND \(successL)"
        + " AND l.output_tokens >= \(speedEstimateMinOutputTokens)"
        + " AND l.latency_ms >= \(speedEstimateMinDurationMs)"
        + " AND l.output_tokens * 1000 <= \(speedMaxTps) * l.latency_ms"
    /// 精确首字：路由记的、成功、有首字计时（流式请求）。
    static let firstTokenEligibleL = "\(dataSourceL) = 'proxy' AND l.first_token_ms IS NOT NULL AND \(successL)"
    /// 估算首字：会话日志导入、成功、导入时按时间戳推出了首字的行。
    static let estFirstTokenEligibleL = "\(dataSourceL) <> 'proxy' AND l.first_token_ms IS NOT NULL AND \(successL)"
    /// 明细子查询里的四个速度累计列，列序固定：精确输出、精确生成窗口、估算输出、估算耗时。
    static let speedSumsL = """
        COALESCE(SUM(CASE WHEN \(speedEligibleL) THEN l.output_tokens ELSE 0 END), 0) AS speed_output,
        COALESCE(SUM(CASE WHEN \(speedEligibleL) THEN l.latency_ms - l.first_token_ms ELSE 0 END), 0) AS speed_gen_ms,
        COALESCE(SUM(CASE WHEN \(speedEstimateEligibleL) THEN l.output_tokens ELSE 0 END), 0) AS est_output,
        COALESCE(SUM(CASE WHEN \(speedEstimateEligibleL) THEN l.latency_ms ELSE 0 END), 0) AS est_ms
        """

    /// 跨源去重的时间窗（秒）：session 行与 proxy 行 created_at 相差 ±10 分钟内视为同一笔。
    static let dedupWindowSeconds: Int64 = 600
    /// 跨源去重过滤（对齐 usage_stats.rs::effective_usage_log_filter，别名 l）：
    /// session 系日志若在 ±10min 窗口内存在指纹匹配的成功 proxy 行，则剔除该 session 行，
    /// 防止「同一次请求既落 session 又落 proxy」被双算（窗口见 dedupWindowSeconds）。
    /// 本机无 'proxy' 行 → EXISTS 恒 false → NOT(...) 恒 true → 全过（已验证），但忠实照搬。
    ///
    /// `hasSemantics`：库里有没有 v13 的 input_token_semantics 列。上游 v4.0.7（#7635）加的
    /// 第三个缓存写入分支要读这一列：v3.17.0 之前的代理行（legacy 语义）从不记 Codex 缓存写入，
    /// 写入量 0 当「没记」，放行会话行的任意写入量。旧库没有这一列就省掉该分支——旧库里的
    /// Codex 会话行由旧导入器写入、写入量恒为 0，已被第二个分支放行，结果不变（缺列时照写
    /// 会在 prepare 阶段报错，所有读路径一起挂）。读路径统一经 `effectiveUsageFilter(db)` 取用。
    ///
    /// `hasRequestModel`：库里有没有 request_model 列。上游 v4.0.25（#7643）在模型匹配里加了一支：
    /// Codex 会话日志记的是客户端填的模型别名，代理行的 model 是路由映射后的上游模型，两边对不上；
    /// 会话行是 Codex（app_type 和来源都是）时，代理行的 request_model 等于会话行的模型也算同一笔。
    /// request_model 为空或 `unknown` 不放宽——没有可用的别名时不能扩大这条启发式的范围。缺列同样省掉。
    /// 上游 v4.0.46（#10108）起 Claude 也走这一支：代理把响应里的模型改回客户端请求的模型，会话日志记的就是客户端那个
    /// 名字，代理行的 model 仍是上游真实模型。代理行自己带 `session:<message_id>` 主键的除外——同一请求已按主键去重，
    /// 再放宽会把另一条独立的请求误判成重复。
    ///
    /// 模型比对（上游 v4.0.38 #9249，session_proxy_model_match_sql）：两边先剥网关 / 命名空间前缀（strippedModelPrefix），
    /// 剥完是空串的不算相等；`unknown` 先去空白再认；request_model 别名分支同样剥前缀。
    static func effectiveUsageFilterL(hasSemantics: Bool, hasRequestModel: Bool) -> String {
        let proxyModel = strippedModelPrefix("proxy_dedup.model")
        let sessionModel = strippedModelPrefix("l.model")
        let requestModel = strippedModelPrefix("proxy_dedup.request_model")
        let legacyCodexProxy = hasSemantics ? """

                                OR (proxy_dedup.cache_creation_tokens=0
                                    AND proxy_dedup.input_token_semantics=0
                                    AND COALESCE(l.data_source,'proxy')='codex_session')
            """ : ""
        let requestModelAlias = hasRequestModel ? """

                                OR (((l.app_type='codex' AND COALESCE(l.data_source,'proxy')='codex_session')
                                     OR (l.app_type='claude' AND COALESCE(l.data_source,'proxy')='session_log'
                                         AND proxy_dedup.request_id NOT LIKE 'session:%'))
                                    AND NULLIF(\(requestModel),'') IS NOT NULL
                                    AND LOWER(\(requestModel))<>'unknown'
                                    AND NULLIF(\(sessionModel),'') IS NOT NULL
                                    AND LOWER(\(requestModel))=LOWER(\(sessionModel)))
            """ : ""
        return """
        NOT (COALESCE(l.data_source,'proxy') IN ('session_log','codex_session','gemini_session','opencode_session')
             AND EXISTS (SELECT 1 FROM proxy_request_logs proxy_dedup
                         WHERE COALESCE(proxy_dedup.data_source,'proxy')='proxy'
                           AND \(dedupAppTypeMatch("proxy_dedup.app_type", "l.app_type"))
                           AND proxy_dedup.status_code>=200 AND proxy_dedup.status_code<300
                           AND proxy_dedup.input_tokens=l.input_tokens
                           AND proxy_dedup.output_tokens=l.output_tokens
                           AND proxy_dedup.cache_read_tokens=l.cache_read_tokens
                           AND (proxy_dedup.cache_creation_tokens=l.cache_creation_tokens
                                OR (l.cache_creation_tokens=0
                                    AND COALESCE(l.data_source,'proxy') IN ('codex_session','gemini_session','opencode_session'))\(legacyCodexProxy))
                           AND proxy_dedup.created_at BETWEEN l.created_at-\(dedupWindowSeconds) AND l.created_at+\(dedupWindowSeconds)
                           AND ((NULLIF(\(proxyModel),'') IS NOT NULL AND NULLIF(\(sessionModel),'') IS NOT NULL
                                 AND LOWER(\(proxyModel))=LOWER(\(sessionModel)))
                                OR LOWER(TRIM(proxy_dedup.model))='unknown' OR LOWER(TRIM(l.model))='unknown'\(requestModelAlias))))
        """
    }

    /// 去掉模型名里最后一个 `/` 及其之前的部分（`cpa/antigravity/gemini-3.8-flash-high` → `gemini-3.8-flash-high`），
    /// 照搬上游 strip_model_prefix_sql：Codex 会话日志导入时剥了网关前缀（normalize_codex_model 取最后一个 `/` 之后），
    /// 代理行没剥。做法：去掉所有 `/` 得到「名字里出现过的字符」，RTRIM 掉这些字符剩下的就是前缀（到最后一个 `/` 为止），
    /// 再把前缀替换成空。没有 `/` 时前缀为空串，SQLite 的 REPLACE 遇到空串模式原样返回。
    static func strippedModelPrefix(_ expr: String) -> String {
        "REPLACE(TRIM(\(expr)), RTRIM(TRIM(\(expr)), REPLACE(TRIM(\(expr)), '/', '')), '')"
    }
}
