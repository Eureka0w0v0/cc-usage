import Foundation

/// Codex 长上下文价（对齐上游 v4.0.53 `codex_pricing.rs` 的 `supports_tiers` / `adjust_context`）。
///
/// 支持分档的 GPT-6 型号，一次请求的输入（含缓存读写）超过 272,000 token 时，整条请求按高价算：输入和缓存 2 倍、输出 1.5 倍
/// （developers.openai.com/api/docs/models/gpt-6.3-astra，2026-12-18 核过）。只用在我们现场补算的零成本行上；
/// cc-switch 已经定好价的行原样保留。Fast 档的 2 倍不在这里：上游导入时已经记进那一行的 cost_multiplier。
enum CodexLongContext {
    static let thresholdTokens: Int64 = 272_000
    static let inputMultiplier = 2.0
    static let outputMultiplier = 1.5

    private static let tieredModels: Set<String> = [
        "gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6.1-terra",
        "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
    ]

    /// 这个型号有没有长上下文档（先剥命名空间、推理档和日期尾再比）。
    static func supportsTiers(_ model: String) -> Bool {
        tieredModels.contains(ModelId.codexPricingModel(model))
    }

    /// 单条请求按哪一档计价：够条件就返回加价后的单价，否则原样返回。
    static func price(_ base: PricingTable.Price, appType: String, model: String, inputTokens: Int64) -> PricingTable.Price {
        guard appType == "codex", inputTokens > thresholdTokens, supportsTiers(model) else { return base }
        return PricingTable.Price(input: base.input * inputMultiplier, output: base.output * outputMultiplier,
                                  cacheRead: base.cacheRead * inputMultiplier, cacheCreation: base.cacheCreation * inputMultiplier)
    }

    /// 同一条规则的 SQL 倍率（接在单价后面相乘）。`tierFlag` 是兜底定价表里「支持分档」那一列。
    /// Swift（逐行补价）和 SQL（汇总聚合）必须给出同一个数，否则同一行在顶部总数和明细里对不上。
    static func multiplierSQL(row a: String, tierFlag: String, _ multiplier: Double) -> String {
        "(CASE WHEN \(tierFlag) = 1 AND \(a).app_type = 'codex' AND \(a).input_tokens > \(thresholdTokens)"
            + " THEN \(multiplier) ELSE 1.0 END)"
    }
}
