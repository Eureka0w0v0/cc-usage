import Foundation

/// Antigravity 官方额度的一档：agy `/usage` 输出里的一个桶。
struct AntigravityTier: Sendable, Equatable, Identifiable {
    let bucketId: String      // gemini-5h / gemini-weekly / gemini-argon-wtu-weekly / 3p-5h / 3p-weekly
    let label: String         // 菜单栏与设置面板的文案，窗口按时长写（5H / 7D）
    let usedPercent: Double   // 0…100
    let resetAt: Date?
    var id: String { bucketId }
}

/// agy `/usage --output-format json` 的解析规则，照抄 cc-switch `subscription_agy.rs`（v4.0.50）的
/// parse_usage / tier_name / sort_order / collect_tiers。
///
/// 额度分两组：Gemini 一组，Claude 和 GPT 共用一组（`3p` = third party），每组各有 5 小时和每周两档；
/// Pro 档的 Gemini 组另有 Gemini 4 Argon 单独的每周额度（上游 #8913）。有几档回几档。
enum AntigravityQuotaParsing {
    /// 认识的桶，顺序即展示序（上游 sort_order）。文案参照上游 en 的「Gemini 5h / Gemini Wk / Argon Wk / Claude 5h /
    /// Claude Wk」，窗口改按时长写，和菜单栏里 Claude、Codex 的额度码片一致（W 留给「近 7 天用量」）。
    static let knownBuckets: [(id: String, label: String)] = [
        ("gemini-5h", "Gemini 5H"),
        ("gemini-weekly", "Gemini 7D"),
        ("gemini-argon-wtu-weekly", "Argon 7D"),
        ("3p-5h", "Claude 5H"),
        ("3p-weekly", "Claude 7D"),
    ]

    /// agy 的输出 → 排好序的档；没跑成功（`status` 不是 `SUCCESS`）、不是 JSON、一档都认不出时返回 nil。
    /// 未知的桶（以后新增的组）和没有剩余比例的桶跳过；剩余比例钳到 0…1，已用 = (1 − 剩余) × 100。
    /// 同一个桶出现两次只留第一次——菜单栏拿桶 id 当勾选键，重复会让两个勾选框绑同一个键（本应用的取舍）。
    static func parseUsage(_ stdout: Data) -> [AntigravityTier]? {
        guard let root = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any],
              root["status"] as? String == "SUCCESS",
              let data = (root["command"] as? [String: Any])?["data"] as? [String: Any],
              let groups = data["groups"] as? [[String: Any]] else { return nil }
        let labels = Dictionary(uniqueKeysWithValues: knownBuckets.map { ($0.id, $0.label) })
        let order = Dictionary(uniqueKeysWithValues: knownBuckets.enumerated().map { ($1.id, $0) })
        var tiers: [AntigravityTier] = []
        for bucket in groups.flatMap({ $0["buckets"] as? [[String: Any]] ?? [] }) {
            guard let id = bucket["id"] as? String, let label = labels[id],
                  let remaining = fraction(bucket["remaining_fraction"]),
                  !tiers.contains(where: { $0.bucketId == id })
            else { continue }
            let clamped = min(1, max(0, remaining))
            let reset = (bucket["reset_time"] as? String).flatMap { ISO8601Lenient.date($0) }
            tiers.append(AntigravityTier(bucketId: id, label: label, usedPercent: (1 - clamped) * 100, resetAt: reset))
        }
        guard !tiers.isEmpty else { return nil }
        return tiers.sorted { (order[$0.bucketId] ?? .max) < (order[$1.bucketId] ?? .max) }
    }

    /// 剩余比例：JSON 数（整数或小数）；布尔在 JSONSerialization 里也是 NSNumber，排除。
    private static func fraction(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}
