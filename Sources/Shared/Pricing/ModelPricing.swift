import Foundation
import SQLite3

// 内置模型定价表——cc-switch 的 `model_pricing` 兜底。
//
// 为什么需要：cc-switch 的定价来自它自己的内置 seed，新模型发布到上游 seed 跟进
// 之间有空窗期（例如 Claude Opus 5 发布后，上游 v3.18.0 仍未收录）。空窗期内
// cc-switch 入库时查不到价 → total_cost_usd 写 0 → 面板显示「未定价」，且该值是
// 入库时写死的，后续即使上游补了 seed 也要等它自己回填才会变。
//
// 本表让 CC Usage 不必干等上游：db 的 model_pricing 查不到时回落到这里，聚合成本
// 里 total_cost_usd <= 0 的行也按本表现场补算（只读，绝不写 cc-switch 的库）。
// db 里已有的定价**始终优先**——用户在 cc-switch 里改过的价永远不会被本表覆盖。
//
// 数据来源：cc-switch `seed_model_pricing`（src-tauri/src/database/schema.rs），
// 单位为每百万 token 的美元价。上游新增/调价后，重跑 scripts/sync-pricing.sh 同步。
// 上游尚未收录的新模型放 `localExtras`（本地先行区，脚本不碰），上游收录后再删。
public enum ModelPricing {

    public struct Row: Sendable {
        public let input: Double
        public let output: Double
        public let cacheRead: Double
        public let cacheCreation: Double
    }

    /// 表字面量用的简写构造（顺序：输入 / 输出 / 缓存读 / 缓存写）。
    private static func R(_ i: Double, _ o: Double, _ cr: Double, _ cw: Double) -> Row {
        Row(input: i, output: o, cacheRead: cr, cacheCreation: cw)
    }

    /// 对齐 cc-switch seed_model_pricing 的 257 条内置定价（同步至 v4.0.60）。
    /// 由 scripts/sync-pricing.sh 生成，勿手改；新模型先放下面的 `localExtras`。
    static let upstream: [String: Row] = [
        "claude-fable-5-2": R(8, 40, 0.2, 10),  // Claude Fable 5.2
        "claude-mythos-5-2": R(8, 40, 0.2, 10),  // Claude Mythos 5.2
        "claude-fable-5-1": R(10, 50, 0.25, 12.5),  // Claude Fable 5.1
        "claude-mythos-5-1": R(10, 50, 0.25, 12.5),  // Claude Mythos 5.1
        "claude-fable-5": R(10, 50, 1, 12.5),  // Claude Fable 5
        "claude-mythos-5": R(10, 50, 1, 12.5),  // Claude Mythos 5
        "claude-opus-5-5": R(4, 20, 0.2, 5),  // Claude Opus 5.5
        "claude-opus-5": R(5, 25, 0.5, 6.25),  // Claude Opus 5
        "claude-opus-4-8": R(5, 25, 0.5, 6.25),  // Claude Opus 4.8
        "claude-sonnet-5-5": R(2, 10, 0.1, 2.5),  // Claude Sonnet 5.5
        "claude-haiku-5-5": R(0.1, 0.5, 0.01, 0.125),  // Claude Haiku 5.5
        "claude-sonnet-5": R(2, 10, 0.2, 2.5),  // Claude Sonnet 5
        "claude-opus-4-7": R(5, 25, 0.5, 6.25),  // Claude Opus 4.7
        // 裸 id 行覆盖无日期后缀的日志变体，与 dated 行同价
        "claude-opus-4-6": R(5, 25, 0.5, 6.25),  // Claude Opus 4.6
        "claude-sonnet-4-6": R(3, 15, 0.3, 3.75),  // Claude Sonnet 4.6
        "claude-opus-4-6-20260206": R(5, 25, 0.5, 6.25),  // Claude Opus 4.6
        "claude-sonnet-4-6-20260217": R(3, 15, 0.3, 3.75),  // Claude Sonnet 4.6
        "claude-opus-4-5-20251101": R(5, 25, 0.5, 6.25),  // Claude Opus 4.5
        "claude-sonnet-4-5-20250929": R(3, 15, 0.3, 3.75),  // Claude Sonnet 4.5
        "claude-haiku-4-5-20251001": R(1, 5, 0.1, 1.25),  // Claude Haiku 4.5
        "claude-opus-4-20250514": R(15, 75, 1.5, 18.75),  // Claude Opus 4
        "claude-opus-4-1-20250805": R(15, 75, 1.5, 18.75),  // Claude Opus 4.1
        "claude-sonnet-4-20250514": R(3, 15, 0.3, 3.75),  // Claude Sonnet 4
        "claude-3-5-haiku-20241022": R(0.8, 4, 0.08, 1),  // Claude 3.5 Haiku
        "claude-3-5-sonnet-20241022": R(3, 15, 0.3, 3.75),  // Claude 3.5 Sonnet
        "gpt-6-astra": R(10, 50, 1, 12.5),  // GPT-6 Astra
        "gpt-6.2-sol": R(2, 10, 0.1, 2.5),  // GPT-6.2 Sol
        "gpt-6.2-astra": R(8, 40, 0.4, 10),  // GPT-6.2 Astra
        "gpt-6.3-astra": R(8, 40, 0.4, 10),  // GPT-6.3 Astra
        "gpt-6.1-sol": R(2, 10, 0.1, 2.5),  // GPT-6.1 Sol
        "gpt-6.1-terra": R(1, 5, 0.05, 1.25),  // GPT-6.1 Terra
        "gpt-6-sol": R(2, 10, 0.2, 2.5),  // GPT-6 Sol
        "gpt-6-luna": R(0.1, 0.5, 0.01, 0.125),  // GPT-6 Luna
        "gpt-5.6-sol": R(5, 30, 0.5, 6.25),  // GPT-5.6 Sol
        // 2026-07-30 OpenAI 降价：luna -80%、terra -20%（sol 不变）
        "gpt-5.6-terra": R(2, 12, 0.2, 2.5),  // GPT-5.6 Terra
        "gpt-5.6-luna": R(0.2, 1.2, 0.02, 0.25),  // GPT-5.6 Luna
        "gpt-5.6-cyber": R(12.5, 75, 1.25, 15.625),  // GPT-5.6 Cyber
        "gpt-5.6": R(5, 30, 0.5, 6.25),  // GPT-5.6 Sol
        "gpt-5.6-low": R(5, 30, 0.5, 6.25),  // GPT-5.6 Sol
        "gpt-5.6-medium": R(5, 30, 0.5, 6.25),  // GPT-5.6 Sol
        "gpt-5.6-high": R(5, 30, 0.5, 6.25),  // GPT-5.6 Sol
        "gpt-5.6-xhigh": R(5, 30, 0.5, 6.25),  // GPT-5.6 Sol
        "gpt-5.6-minimal": R(5, 30, 0.5, 6.25),  // GPT-5.6 Sol
        "gpt-5.5": R(5, 30, 0.5, 0),  // GPT-5.5
        "gpt-5.5-low": R(5, 30, 0.5, 0),  // GPT-5.5
        "gpt-5.5-medium": R(5, 30, 0.5, 0),  // GPT-5.5
        "gpt-5.5-high": R(5, 30, 0.5, 0),  // GPT-5.5
        "gpt-5.5-xhigh": R(5, 30, 0.5, 0),  // GPT-5.5
        "gpt-5.5-minimal": R(5, 30, 0.5, 0),  // GPT-5.5
        "gpt-5.4": R(2.5, 15, 0.25, 0),  // GPT-5.4
        "gpt-5.4-mini": R(0.75, 4.5, 0.075, 0),  // GPT-5.4 Mini
        "gpt-5.4-nano": R(0.2, 1.25, 0.02, 0),  // GPT-5.4 Nano
        "gpt-5.2": R(1.75, 14, 0.175, 0),  // GPT-5.2
        "gpt-5.2-low": R(1.75, 14, 0.175, 0),  // GPT-5.2
        "gpt-5.2-medium": R(1.75, 14, 0.175, 0),  // GPT-5.2
        "gpt-5.2-high": R(1.75, 14, 0.175, 0),  // GPT-5.2
        "gpt-5.2-xhigh": R(1.75, 14, 0.175, 0),  // GPT-5.2
        "gpt-5.2-codex": R(1.75, 14, 0.175, 0),  // GPT-5.2 Codex
        "gpt-5.2-codex-low": R(1.75, 14, 0.175, 0),  // GPT-5.2 Codex
        "gpt-5.2-codex-medium": R(1.75, 14, 0.175, 0),  // GPT-5.2 Codex
        "gpt-5.2-codex-high": R(1.75, 14, 0.175, 0),  // GPT-5.2 Codex
        "gpt-5.2-codex-xhigh": R(1.75, 14, 0.175, 0),  // GPT-5.2 Codex
        "gpt-5.3-codex": R(1.75, 14, 0.175, 0),  // GPT-5.3 Codex
        "gpt-5.3-codex-spark": R(1.75, 14, 0.175, 0),  // GPT-5.3 Codex Spark
        "gpt-5.3-codex-low": R(1.75, 14, 0.175, 0),  // GPT-5.3 Codex
        "gpt-5.3-codex-medium": R(1.75, 14, 0.175, 0),  // GPT-5.3 Codex
        "gpt-5.3-codex-high": R(1.75, 14, 0.175, 0),  // GPT-5.3 Codex
        "gpt-5.3-codex-xhigh": R(1.75, 14, 0.175, 0),  // GPT-5.3 Codex
        "gpt-5.1": R(1.25, 10, 0.125, 0),  // GPT-5.1
        "gpt-5.1-low": R(1.25, 10, 0.125, 0),  // GPT-5.1
        "gpt-5.1-medium": R(1.25, 10, 0.125, 0),  // GPT-5.1
        "gpt-5.1-high": R(1.25, 10, 0.125, 0),  // GPT-5.1
        "gpt-5.1-minimal": R(1.25, 10, 0.125, 0),  // GPT-5.1
        "gpt-5.1-codex": R(1.25, 10, 0.125, 0),  // GPT-5.1 Codex
        "gpt-5.1-codex-mini": R(1.25, 10, 0.125, 0),  // GPT-5.1 Codex
        "gpt-5.1-codex-max": R(1.25, 10, 0.125, 0),  // GPT-5.1 Codex
        "gpt-5.1-codex-max-high": R(1.25, 10, 0.125, 0),  // GPT-5.1 Codex
        "gpt-5.1-codex-max-xhigh": R(1.25, 10, 0.125, 0),  // GPT-5.1 Codex
        "gpt-5": R(1.25, 10, 0.125, 0),  // GPT-5
        "gpt-5-low": R(1.25, 10, 0.125, 0),  // GPT-5
        "gpt-5-medium": R(1.25, 10, 0.125, 0),  // GPT-5
        "gpt-5-high": R(1.25, 10, 0.125, 0),  // GPT-5
        "gpt-5-minimal": R(1.25, 10, 0.125, 0),  // GPT-5
        "gpt-5-codex": R(1.25, 10, 0.125, 0),  // GPT-5 Codex
        "gpt-5-codex-low": R(1.25, 10, 0.125, 0),  // GPT-5 Codex
        "gpt-5-codex-medium": R(1.25, 10, 0.125, 0),  // GPT-5 Codex
        "gpt-5-codex-high": R(1.25, 10, 0.125, 0),  // GPT-5 Codex
        "gpt-5-codex-mini": R(1.25, 10, 0.125, 0),  // GPT-5 Codex
        "gpt-5-codex-mini-medium": R(1.25, 10, 0.125, 0),  // GPT-5 Codex
        "gpt-5-codex-mini-high": R(1.25, 10, 0.125, 0),  // GPT-5 Codex
        "o3": R(2, 8, 0.5, 0),  // OpenAI o3
        "o4-mini": R(1.1, 4.4, 0.275, 0),  // OpenAI o4-mini
        "gpt-4.1": R(2, 8, 0.5, 0),  // GPT-4.1
        "gpt-4.1-mini": R(0.4, 1.6, 0.1, 0),  // GPT-4.1 Mini
        "gpt-4.1-nano": R(0.1, 0.4, 0.025, 0),  // GPT-4.1 Nano
        "gpt-5.5-pro": R(30, 180, 0, 0),  // GPT-5.5 Pro
        "gpt-5.4-pro": R(30, 180, 0, 0),  // GPT-5.4 Pro
        "gpt-5.2-pro": R(21, 168, 0, 0),  // GPT-5.2 Pro
        "gpt-4o": R(2.5, 10, 1.25, 0),  // GPT-4o
        "gpt-4o-mini": R(0.15, 0.6, 0.075, 0),  // GPT-4o Mini
        "gemini-4-neon": R(3, 15, 0.15, 0),  // Gemini 4 Neon
        "gemini-4-argon": R(4, 20, 0.2, 0),  // Gemini 4 Argon
        "gemini-4-carbon": R(4, 20, 0.2, 0),  // Gemini 4 Carbon
        "gemini-4-hydrogen": R(1.5, 7.5, 0.075, 0),  // Gemini 4 Hydrogen
        "gemini-helium": R(1.5, 7.5, 0.075, 0),  // Gemini Helium
        "gemini-3.8-flash": R(0.75, 3.75, 0.075, 0),  // Gemini 3.8 Flash
        "gemini-3.7-flash": R(0.75, 3.75, 0.075, 0),  // Gemini 3.7 Flash
        "gemini-3.6-flash": R(0.75, 3.75, 0.075, 0),  // Gemini 3.6 Flash
        "gemini-3.5-flash": R(1.5, 9, 0.15, 0),  // Gemini 3.5 Flash
        "gemini-3.5-flash-lite": R(0.3, 2.5, 0.03, 0),  // Gemini 3.5 Flash Lite
        "gemini-3.1-pro-preview": R(2, 12, 0.2, 0),  // Gemini 3.1 Pro Preview
        "gemini-3.1-flash-lite": R(0.25, 1.5, 0.025, 0),  // Gemini 3.1 Flash Lite
        "gemini-3.1-flash-lite-preview": R(0.25, 1.5, 0.025, 0),  // Gemini 3.1 Flash Lite Preview
        "gemini-3-pro-preview": R(2, 12, 0.2, 0),  // Gemini 3 Pro Preview
        "gemini-3-flash-preview": R(0.5, 3, 0.05, 0),  // Gemini 3 Flash Preview
        "gemini-2.5-pro": R(0.75, 3.75, 0.075, 0),  // Gemini 2.5 Pro
        "gemini-2.5-flash": R(0.3, 2.5, 0.03, 0),  // Gemini 2.5 Flash
        "gemini-2.5-flash-lite": R(0.1, 0.4, 0.01, 0),  // Gemini 2.5 Flash Lite
        "gemini-2.0-flash": R(0.1, 0.4, 0.025, 0),  // Gemini 2.0 Flash
        "step-5": R(1, 2.7, 0.1, 0),  // Step 5
        "step-5-preview": R(1, 2.7, 0.1, 0),  // Step 5 Preview
        "step-3.7-flash": R(0.2, 1.15, 0.04, 0),  // Step 3.7 Flash
        "step-3.5-flash": R(0.1, 0.3, 0.02, 0),  // Step 3.5 Flash
        "step-3.5-flash-2603": R(0.1, 0.3, 0.02, 0),  // Step 3.5 Flash 2603
        "doubao-seed-2-1-pro": R(0.84, 4.2, 0.17, 0),  // Doubao Seed 2.1 Pro
        "doubao-seed-2-1-turbo": R(0.42, 2.1, 0.08, 0),  // Doubao Seed 2.1 Turbo
        "doubao-seed-code": R(0.17, 1.11, 0.02, 0),  // Doubao Seed Code
        "doubao-seed-2-0-pro": R(0.47, 2.37, 0.09, 0),  // Doubao Seed 2.0 Pro
        "doubao-seed-2-0-code": R(0.47, 2.37, 0.09, 0),  // Doubao Seed 2.0 Code
        "doubao-seed-2-0-code-preview-latest": R(0.47, 2.37, 0.09, 0),  // Doubao Seed 2.0 Code Preview
        "doubao-seed-2-0-lite": R(0.08, 0.5, 0.017, 0),  // Doubao Seed 2.0 Lite
        "doubao-seed-2-0-mini": R(0.03, 0.31, 0.0056, 0),  // Doubao Seed 2.0 Mini
        "deepseek-v3.2": R(0.28, 0.42, 0.028, 0),  // DeepSeek V3.2
        "deepseek-v3.1": R(0.55, 1.67, 0.055, 0),  // DeepSeek V3.1
        "deepseek-v3": R(0.28, 1.11, 0.028, 0),  // DeepSeek V3
        // 自 2026-07 起为 V4 Flash 的 legacy 别名（同价）
        "deepseek-chat": R(0.44, 1.32, 0.014, 0),  // DeepSeek Chat
        "deepseek-reasoner": R(0.44, 1.32, 0.014, 0),  // DeepSeek Reasoner
        "deepseek-flash": R(0.3, 1.2, 0.006, 0),  // DeepSeek V4.1 Flash
        "deepseek-v4.1-flash": R(0.3, 1.2, 0.006, 0),  // DeepSeek V4.1 Flash
        "deepseek-v4-flash": R(0.3, 1.2, 0.006, 0),  // DeepSeek V4 Flash
        "deepseek-v4-flash-0731": R(0.3, 1.2, 0.006, 0),  // DeepSeek V4 Flash
        "deepseek-v4.1-flash-1017": R(0.3, 1.2, 0.006, 0),  // DeepSeek V4.1 Flash
        "deepseek-v4.1-flash-1214": R(0.3, 1.2, 0.006, 0),  // DeepSeek V4.1 Flash
        "deepseek-v4-flash-vision-exp": R(0.3, 1.2, 0.006, 0),  // DeepSeek V4 Flash Vision Exp
        "deepseek-v4-pro": R(1.32, 3.96, 0.044, 0),  // DeepSeek V4 Pro
        "kimi-k2-thinking": R(0.55, 2.2, 0.1, 0),  // Kimi K2 Thinking
        "kimi-k2-0905": R(0.55, 2.2, 0.1, 0),  // Kimi K2
        "kimi-k2-turbo": R(1.11, 8.06, 0.14, 0),  // Kimi K2 Turbo
        "kimi-k2.5": R(0.6, 3, 0.1, 0),  // Kimi K2.5
        "kimi-k2.6": R(0.95, 4, 0.16, 0),  // Kimi K2.6
        "kimi-k2.7-code": R(0.95, 4, 0.19, 0),  // Kimi K2.7 Code
        // HighSpeed 加速档 = 本体 2 倍价（Kimi 官方一贯模式，同 K2 Turbo）
        "kimi-k2.7-code-highspeed": R(1.9, 8, 0.38, 0),  // Kimi K2.7 Code HighSpeed
        "kimi-k3": R(3, 15, 0.3, 3),  // Kimi K3
        "k3": R(3, 15, 0.3, 3),  // Kimi K3
        "kimi-k3.1-pro": R(2, 10, 0.2, 2),  // Kimi K3.1 Pro
        "kimi-k3.1-pro-highspeed": R(4, 20, 0.2, 4),  // Kimi K3.1 Pro HighSpeed
        "k3.1-pro": R(2, 10, 0.2, 2),  // Kimi K3.1 Pro
        "k3.1-pro-highspeed": R(4, 20, 0.2, 4),  // Kimi K3.1 Pro HighSpeed
        "hunyuan-hy3": R(0.14, 0.56, 0.035, 0),  // Hunyuan Hy3
        "hy3": R(0.14, 0.56, 0.035, 0),  // Hunyuan Hy3
        "hy4-preview": R(0.84, 2.52, 0.042, 0),  // Hunyuan Hy4 Preview
        "minimax-m2.1": R(0.3, 1.2, 0.03, 0.375),  // MiniMax M2.1
        "minimax-m2.1-lightning": R(0.27, 2.33, 0.03, 0),  // MiniMax M2.1 Lightning
        "minimax-m2": R(0.3, 1.2, 0.03, 0.375),  // MiniMax M2
        "minimax-m2.5": R(0.3, 1.2, 0.03, 0.375),  // MiniMax M2.5
        "minimax-m2.5-lightning": R(0.3, 2.4, 0.03, 0),  // MiniMax M2.5 Lightning
        "minimax-m2.7": R(0.3, 1.2, 0.06, 0.375),  // MiniMax M2.7
        "minimax-m2.7-highspeed": R(0.6, 2.4, 0.06, 0.375),  // MiniMax M2.7 Highspeed
        // 官方标准档（此前记的是高价档，2026-07 对齐挂牌价下调）
        "minimax-m3": R(0.3, 1.2, 0.06, 0),  // MiniMax M3
        "minimax-m3.1-flash": R(0.15, 0.6, 0.015, 0),  // MiniMax M3.1 Flash
        "minimax-m4": R(0.8, 3.1, 0.05, 0),  // MiniMax M4
        "minimax-m4-highspeed": R(1.6, 6.2, 0.1, 0),  // MiniMax M4 Highspeed
        "glm-4.7": R(0.6, 2.2, 0.11, 0),  // GLM-4.7
        "glm-4.6": R(0.6, 2.2, 0.11, 0),  // GLM-4.6
        "glm-5": R(1, 3.2, 0.2, 0),  // GLM-5
        "glm-5.1": R(1.4, 4.4, 0.26, 0),  // GLM-5.1
        "glm-5.2": R(1.4, 4.4, 0.26, 0),  // GLM-5.2
        "glm-5.3": R(1.4, 4.4, 0.26, 0),  // GLM-5.3
        "glm-5.4": R(1.4, 4.4, 0.26, 0),  // GLM-5.4
        "glm-5.3-flash": R(0.15, 0.5, 0.03, 0),  // GLM-5.3-Flash
        "glm-5.3-flashx": R(0.37, 1.25, 0.075, 0),  // GLM-5.3-FlashX
        "glm-5-turbo": R(1.2, 4, 0.24, 0),  // GLM-5-Turbo
        "glm-5v-turbo": R(1.2, 4, 0.24, 0),  // GLM-5V-Turbo
        "longcat-2.5": R(0.3, 1.2, 0.006, 0),  // LongCat-2.5
        "longcat-2.0": R(0.3, 1.2, 0.006, 0),  // LongCat-2.0
        "mimo-v2-flash": R(0.09, 0.29, 0.009, 0),  // MiMo V2 Flash
        "mimo-v2-pro": R(0.435, 0.87, 0.0036, 0),  // MiMo V2 Pro
        "mimo-v2.5": R(0.14, 0.28, 0.0028, 0),  // MiMo V2.5
        "mimo-v2.5-pro": R(0.435, 0.87, 0.0036, 0),  // MiMo V2.5 Pro
        "qwen4-max": R(1.5, 4.5, 0.075, 1.875),  // Qwen4 Max
        "qwen4-35b-a3b": R(0.06, 0.36, 0.003, 0.075),  // Qwen4 35B A3B
        "qwen3.8-max": R(2, 6, 0.25, 2.5),  // Qwen3.8 Max
        "qwen3.8-flash": R(0.15, 0.47, 0.016, 0.2),  // Qwen3.8 Flash
        "qwen3.8-2.4t-a95b": R(2, 6, 0.25, 2.5),  // Qwen3.8 2.4T A95B
        "qwen3.8-27b": R(0.5, 3, 0.1, 0.625),  // Qwen3.8 27B
        "qwen3.7-max": R(2.5, 7.5, 0.5, 3.125),  // Qwen3.7 Max
        "qwen3.7-plus": R(0.4, 1.6, 0.08, 0.5),  // Qwen3.7 Plus
        "qwen3.7-flash": R(0.03, 0.13, 0.006, 0.0375),  // Qwen3.7 Flash
        "qwen3.6-27b": R(0.6, 3.6, 0, 0),  // Qwen3.6 27B
        "qwen3.8-omni-flash": R(0.15, 0.47, 0.016, 0),  // Qwen3.8 Omni Flash
        "qwen3.6-plus": R(0.5, 3, 0.05, 0.625),  // Qwen3.6 Plus
        "qwen3.6-flash": R(0.25, 1.5, 0.025, 0.3125),  // Qwen3.6 Flash
        "qwen3.5-plus": R(0.4, 2.4, 0.04, 0.5),  // Qwen3.5 Plus
        "qwen3-max": R(0.78, 3.9, 0, 0),  // Qwen3 Max
        "qwen3-235b-a22b": R(0.7, 8.4, 0, 0),  // Qwen3 235B-A22B
        "qwen3-coder-plus": R(0.65, 3.25, 0.13, 0),  // Qwen3 Coder Plus
        "qwen3-coder-480b": R(0.65, 3.25, 0, 0),  // Qwen3 Coder 480B
        "qwen3-coder-480b-a35b-instruct": R(0.65, 3.25, 0, 0),  // Qwen3 Coder 480B-A35B Instruct
        "qwen3-coder-flash": R(0.3, 1.5, 0.06, 0.375),  // Qwen3 Coder Flash
        "qwen3-coder-next": R(0.12, 0.75, 0, 0),  // Qwen3 Coder Next
        "qwq-plus": R(0.8, 2.4, 0, 0),  // QwQ Plus
        "qwq-32b": R(0.2, 0.6, 0, 0),  // QwQ 32B
        "qwen3-32b": R(0.16, 0.64, 0, 0),  // Qwen3 32B
        "grok-4.7": R(2, 6, 0.5, 0),  // Grok 4.7
        "grok-4.6": R(2, 6, 0.5, 0),  // Grok 4.6
        "grok-4.5": R(2, 6, 0.3, 0),  // Grok 4.5
        // Grok Build 的 cache read 实测 0.30（上游按 costUsdTicks 反推），非挂牌 0.50
        "grok-4.5-build": R(2, 6, 0.3, 0),  // Grok 4.5 Build
        "grok-4.6-build": R(2, 6, 0.5, 0),  // Grok 4.6 Build
        "grok-4.7-build": R(2, 6, 0.5, 0),  // Grok 4.7 Build
        "grok-4.7-build-fast": R(4, 12, 1, 0),  // Grok 4.7 Build Fast
        "grok-4.3": R(1.25, 2.5, 0.2, 0),  // Grok 4.3
        "grok-4.20-0309-reasoning": R(1.25, 2.5, 0.2, 0),  // Grok 4.20 Reasoning
        "grok-4.20-0309-non-reasoning": R(1.25, 2.5, 0.2, 0),  // Grok 4.20
        "grok-4-1-fast-reasoning": R(0.2, 0.5, 0.05, 0),  // Grok 4.1 Fast Reasoning
        "grok-4-1-fast-non-reasoning": R(0.2, 0.5, 0.05, 0),  // Grok 4.1 Fast
        "grok-4": R(3, 15, 0.75, 0),  // Grok 4
        "grok-code-fast-1": R(1, 2, 0.2, 0),  // Grok Build 0.1 (Code Fast Alias)
        "grok-build-0.1": R(1, 2, 0.2, 0),  // Grok Build 0.1
        "grok-3": R(3, 15, 0.75, 0),  // Grok 3
        "grok-3-mini": R(0.25, 0.5, 0.075, 0),  // Grok 3 Mini
        "mistral-medium-3.5": R(1.5, 7.5, 0, 0),  // Mistral Medium 3.5
        "mistral-small-4": R(0.15, 0.6, 0.015, 0),  // Mistral Small 4
        "mistral-small-2603": R(0.15, 0.6, 0.015, 0),  // Mistral Small 4
        "devstral-small-2-2512": R(0.1, 0.3, 0.01, 0),  // Devstral Small 2
        "magistral-small": R(0.5, 1.5, 0, 0),  // Magistral Small
        "codestral-2508": R(0.3, 0.9, 0.03, 0),  // Codestral
        "devstral-small-1.1": R(0.07, 0.28, 0.01, 0),  // Devstral Small 1.1
        "devstral-2-2512": R(0.4, 2, 0.04, 0),  // Devstral 2
        "devstral-medium": R(0.4, 2, 0.04, 0),  // Devstral Medium
        "mistral-large-4": R(0.7, 2.1, 0.07, 0),  // Mistral Large 4
        "mistral-large-3-2512": R(0.5, 1.5, 0.05, 0),  // Mistral Large 3
        "mistral-medium-3.1": R(0.4, 2, 0.04, 0),  // Mistral Medium 3.1
        "mistral-small-3.2-24b": R(0.075, 0.2, 0.01, 0),  // Mistral Small 3.2
        "magistral-medium": R(2, 5, 0, 0),  // Magistral Medium
        "command-a": R(2.5, 10, 0, 0),  // Cohere Command A
        "command-r-plus": R(2.5, 10, 0, 0),  // Cohere Command R+
        "command-r": R(0.15, 0.6, 0, 0),  // Cohere Command R
        "o3-pro": R(20, 80, 0, 0),  // OpenAI o3-pro
        "o3-mini": R(1.1, 4.4, 0.55, 0),  // OpenAI o3-mini
        "o1": R(15, 60, 7.5, 0),  // OpenAI o1
        "o1-mini": R(0.55, 2.2, 0.55, 0),  // OpenAI o1-mini
        "codex-mini": R(0.75, 3, 0.025, 0),  // Codex Mini
        "gpt-5-mini": R(0.25, 2, 0.025, 0),  // GPT-5 Mini
        "gpt-5-nano": R(0.05, 0.4, 0.005, 0),  // GPT-5 Nano
        "mimo-v2.6-pro": R(0.435, 0.87, 0.0036, 0),  // MiMo V2.6 Pro
        "mimo-v2.6-flash": R(0.14, 0.28, 0.0028, 0),  // MiMo V2.6 Flash
        "mimo-v2.6-pro-ultraspeed": R(4.35, 8.7, 0.036, 0),  // MiMo V2.6 Pro UltraSpeed
    ]

    /// 本地先行区：上游 seed 尚未收录、但日志里已经出现的模型。脚本不碰这里；
    /// 上游收录后 `testLocalExtrasAreAbsentUpstream` 会报红，届时删掉对应行即可。
    /// 价格以 platform.claude.com/docs/en/about-claude/pricing 为准。
    ///
    /// 历史：
    /// - `claude-fable-5-1` / `claude-mythos-5-1` 曾在此先行，上游 v3.20.2 收录后于 2026-09-21 移除。
    /// - `claude-opus-5-5` 曾在此先行（缓存读 0.05x = $0.20，不是常规 0.1x，也不是 Opus 5 的
    ///   $0.50），上游 v4.0.0 收录（PR #7600，同价）后于 2026-10-10 移除。
    /// - `grok-4.6-build` / `grok-4.7-build` / `grok-4.7-build-fast` 曾在此先行（取自当时未发版的
    ///   上游 main `258c367f`），上游 v4.0.23 收录（同价）后于 2026-11-10 移除。
    /// - `claude-fable-5-2` 曾在此先行，上游 v4.0.30 收录（#9426，同价）后于 2026-11-18 移除。
    /// - `claude-mythos-5-2` 曾在此先行（缓存读 0.025x = $0.20，不是常规 0.1x），上游 v4.0.52 收录
    ///   （`997108791`，同价）后于 2026-12-18 移除。
    ///
    /// 本区清空时空字典是正常状态，不是遗漏。
    static let localExtras: [String: Row] = [
        // 2026-12-22 核对官方定价页：价格与 5.5 相同，缓存读 0.05x（不是常规 0.1x）。上游到 v4.0.60 仍没收录。
        "claude-opus-5-6": R(4, 20, 0.2, 5),  // Claude Opus 5.6
        "claude-sonnet-5-6": R(2, 10, 0.1, 2.5),  // Claude Sonnet 5.6
    ]

    /// 查价与 TEMP 兜底表用的全集。上游优先：用户在 cc-switch 改过的价、上游修正过的价
    /// 都不该被本地行盖掉。
    public static let table: [String: Row] = upstream.merging(localExtras) { up, _ in up }

    /// 按候选链（命名空间 / 日期尾 / [1m] / 推理档 / tiered 等，见 ModelId）查内置表，次序同 find_model_pricing_row：
    /// 全部候选先精确匹配，都落空再对允许前缀的候选做前缀匹配。
    public static func lookup(_ modelId: String) -> Row? {
        let candidates = ModelId.pricingCandidates(modelId)
        for candidate in candidates {
            if let row = table[candidate.id] { return row }
        }
        // 前缀兜底：与 find_model_pricing_row 同门槛，取最短命中。
        for candidate in candidates
        where candidate.allowsPrefixMatch && ModelId.shouldTryPrefixMatch(candidate.id) {
            if let hit = prefixIds.first(where: { $0.hasPrefix(candidate.id + "-") }) {
                return table[hit]
            }
        }
        return nil
    }

    /// 只做精确匹配的内置表查价（候选见 `ModelId.directCandidates`）。
    public static func lookupDirect(_ modelId: String) -> Row? {
        for candidate in ModelId.directCandidates(modelId) {
            if let row = table[candidate] { return row }
        }
        return nil
    }

    /// 前缀匹配用（短 id 优先，对齐 LENGTH ASC）。
    private static let prefixIds: [String] = table.keys.sorted { $0.count < $1.count }

    /// 在连接上建 TEMP 兜底定价表，供聚合 SQL 现场补算未定价行。
    /// 只读连接同样可建 temp 表（temp 库独立于主库）。
    ///
    /// 返回是否建成。调用方（`UsageStore.openRO`）不用返回值，而是每次查询前探
    /// `sqlite_temp_master` 来决定 `costSQL(hasFallbackTable:)`——相关子查询在 prepare
    /// 阶段就解析表名，表不在会让每一条查询直接抛错。早前注释说「用 LEFT JOIN，表缺失
    /// 自动回落 0」是错的——从来没有 LEFT JOIN。
    /// 同一连接重复调用：静态表只灌一次，但别名预解析每次都跑——库里新出现的模型 id
    /// 才进得来（早前 `alreadyFilled` 直接早返，复用连接时新别名永远缺席）。
    @discardableResult
    public static func installFallbackTable(_ db: OpaquePointer) -> Bool {
        let ddl = """
        CREATE TEMP TABLE IF NOT EXISTS \(fallbackTable) (
            model_id TEXT PRIMARY KEY, inp REAL NOT NULL, outp REAL NOT NULL,
            cr REAL NOT NULL, cw REAL NOT NULL, lc INTEGER NOT NULL
        )
        """
        guard sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK else { return false }

        // 已灌过就跳过（同一连接内复用）。
        var countStmt: OpaquePointer?
        var alreadyFilled = false
        if sqlite3_prepare_v2(db, "SELECT 1 FROM \(fallbackTable) LIMIT 1", -1, &countStmt, nil) == SQLITE_OK {
            alreadyFilled = sqlite3_step(countStmt) == SQLITE_ROW
        }
        sqlite3_finalize(countStmt)
        if alreadyFilled { seedResolvedAliases(db); return true }

        let sql = "INSERT OR IGNORE INTO \(fallbackTable) VALUES (?,?,?,?,?,?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        for (id, row) in table {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT_DEST)
            sqlite3_bind_double(stmt, 2, row.input)
            sqlite3_bind_double(stmt, 3, row.output)
            sqlite3_bind_double(stmt, 4, row.cacheRead)
            sqlite3_bind_double(stmt, 5, row.cacheCreation)
            sqlite3_bind_int(stmt, 6, CodexLongContext.supportsTiers(id) ? 1 : 0)
            _ = sqlite3_step(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
        seedResolvedAliases(db)
        return true
    }

    /// 把库里实际出现过的原始 model id 解析后补进兜底表（键 = 归一化后的原始 id）。
    ///
    /// 动机：SQL 侧只做精确匹配，而 Swift 侧 `lookup` 会走候选链（剥命名空间、
    /// 剥日期尾、点转横线、前缀兜底）。不预解析的话 `anthropic/claude-opus-4.6`
    /// 这类 id 在聚合里命不中记 $0、在逐行补算里却能命中——同一屏上下两个数打架。
    /// 库里 distinct 值通常十几个，代价远小于本文件已有的两百多条静态插入。
    private static func seedResolvedAliases(_ db: OpaquePointer) {
        var ids = Set<String>()
        for tbl in ["proxy_request_logs", "usage_daily_rollups"] {
            for col in ["model", "pricing_model", "request_model"] {
                // 表/列不存在（旧 schema）时 prepare 失败 → 跳过，不影响静态兜底。
                let q = "SELECT DISTINCT \(col) FROM \(tbl) WHERE \(col) IS NOT NULL AND TRIM(\(col)) <> ''"
                var st: OpaquePointer?
                guard sqlite3_prepare_v2(db, q, -1, &st, nil) == SQLITE_OK else {
                    sqlite3_finalize(st); continue
                }
                defer { sqlite3_finalize(st) }
                while sqlite3_step(st) == SQLITE_ROW {
                    if let p = sqlite3_column_text(st, 0) { ids.insert(String(cString: p)) }
                }
            }
        }
        guard !ids.isEmpty else { return }

        var stmt: OpaquePointer?
        let ins = "INSERT OR IGNORE INTO \(fallbackTable) VALUES (?,?,?,?,?,?)"
        guard sqlite3_prepare_v2(db, ins, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt); return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        for raw in ids {
            // 与 normalizedModelSQL 同序：LOWER → 去 [1m] → TRIM（SQLite 的 TRIM 只去空格）。
            let norm = raw.lowercased()
                .replacingOccurrences(of: "[1m]", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " "))
            guard !norm.isEmpty, table[norm] == nil, let p = lookup(raw) else { continue }
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, norm, -1, SQLITE_TRANSIENT_DEST)
            sqlite3_bind_double(stmt, 2, p.input)
            sqlite3_bind_double(stmt, 3, p.output)
            sqlite3_bind_double(stmt, 4, p.cacheRead)
            sqlite3_bind_double(stmt, 5, p.cacheCreation)
            sqlite3_bind_int(stmt, 6, CodexLongContext.supportsTiers(raw) ? 1 : 0)
            _ = sqlite3_step(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// 列：模型 id、四个单价（输入 / 输出 / 缓存读 / 缓存写）、`lc` = 支不支持 Codex 长上下文档（CodexLongContext）。
    public static let fallbackTable = "ccu_fallback_pricing"

    /// 归一化 model 列的 SQL 表达式：小写 + 去 [1m] 上下文标记 + 去首尾空白。
    /// 更复杂的别名（命名空间前缀、日期尾巴、点/横线变体）不在这里展开，而是由
    /// `seedResolvedAliases` 预先把库里出现过的原始 id 解析后塞进兜底表——于是
    /// SQL 侧的精确匹配与 Swift 侧的 `lookup` 覆盖同一集合，两条路不会再打架。
    public static func normalizedModelSQL(_ modelColumn: String) -> String {
        "TRIM(REPLACE(LOWER(\(modelColumn)), '[1m]', ''))"
    }

    /// 定价占位符判定，对齐 `is_placeholder_pricing_model`（trim + 小写后为空，
    /// 或 unknown/null/none）。**刻意与 `effectiveModelSQL` 不同**：分组/筛选口径
    /// 只把空串当缺失、保留 "unknown" 这个可见分类；定价口径必须把它当作缺失，
    /// 否则会拿 "unknown" 去查价、查不到就永远记 $0。
    public static func isPlaceholderSQL(_ col: String) -> String {
        "TRIM(LOWER(COALESCE(\(col), ''))) IN ('', 'unknown', 'null', 'none')"
    }

    /// 计价用 input（对齐 `maybe_backfill_log_costs` 的 `billable_input_tokens`）。
    ///
    /// 与 `fresh_input_sql` 形状几乎一样但**下溢处理不同**：那边 input < cache 时
    /// 原样返回 input，这边按 `saturating_sub` 归 0。定价路径必须跟
    /// `maybe_backfill_log_costs` 走，不能图省事复用 freshInput。
    ///
    /// Claude 的 input_tokens 本来就是 fresh，只有 cache-inclusive 的四个 app
    /// （codex/gemini/grokbuild/agy）需要扣减。旧实现直接拿原始 input_tokens 计价，
    /// 相当于把 cache_read 既算进 input 又按 cache 单价算一遍——实测可高出 5 倍。
    public static func billableInputSQL(_ a: String, hasSemantics: Bool) -> String {
        let cacheInclusive = "\(a).app_type IN ('codex','gemini','grokbuild','agy')"
        guard hasSemantics else {
            // schema < 13：无 semantics 列，全部按 legacy（input 含 cache_read）处理。
            return "CASE WHEN \(cacheInclusive) THEN MAX(\(a).input_tokens - \(a).cache_read_tokens, 0) ELSE \(a).input_tokens END"
        }
        return """
        CASE WHEN NOT (\(cacheInclusive)) THEN \(a).input_tokens
             WHEN \(a).input_token_semantics = 2 THEN \(a).input_tokens
             WHEN \(a).input_token_semantics = 1
                  THEN MAX(\(a).input_tokens - \(a).cache_read_tokens - \(a).cache_creation_tokens, 0)
             ELSE MAX(\(a).input_tokens - \(a).cache_read_tokens, 0) END
        """
    }

    /// 用某个模型列去兜底表取价并算出总价；取不到行则为 NULL（供 COALESCE 判定）。`perRequest`：一行就是一次请求，
    /// 够条件时套 Codex 长上下文价；日汇总一行是一天的合计，不能拿合计去比单次请求的门槛。
    private static func priceByColumn(_ a: String, _ modelCol: String,
                                      billable: String, multiplier: String, perRequest: Bool) -> String {
        let factor = { (m: Double) in perRequest ? " * " + CodexLongContext.multiplierSQL(row: a, tierFlag: "f.lc", m) : "" }
        let inputFactor = factor(CodexLongContext.inputMultiplier), outputFactor = factor(CodexLongContext.outputMultiplier)
        return """
        (SELECT ((\(billable)) * f.inp\(inputFactor) + \(a).output_tokens * f.outp\(outputFactor)
               + \(a).cache_read_tokens * f.cr\(inputFactor) + \(a).cache_creation_tokens * f.cw\(inputFactor)) / 1000000.0
               * \(multiplier)
          FROM \(fallbackTable) f WHERE f.model_id = \(normalizedModelSQL(modelCol)))
        """
    }

    /// 成本表达式：db 已有正成本优先，未定价行按内置表现场补算（含倍率）。
    /// alias 为表别名；multiplier 传倍率列（rollups 表无该列，传 "1.0"）。
    ///
    /// 计价基准的选取逐条对齐 `get_log_model_pricing_cached`，注意两个易错点：
    /// 1. `pricing_model` 非占位时**直接用它、查不到价就记 0，不再往下回落**——
    ///    路由接管下 model/request_model/pricing_model 三者可能各不相同，换基准
    ///    会按错误价格永久固化；
    /// 2. `request_model` **只在 `model` 本身也是占位时**才启用，且要求它与 model
    ///    不同。model 是真实模型名但缺定价时必须保持 0 等补价。
    /// `hasRequestModel`：该表是否有 request_model 列。老库（以及只关心汇总的
    /// rollups 变体）可能没有，缺列会让 prepare 直接失败，故整支回落分支要能摘掉。
    /// `perRequest`：一行是不是一次请求（明细 true、日汇总 false），见 priceByColumn。
    public static func costSQL(alias a: String, multiplier: String,
                               hasSemantics: Bool, hasFallbackTable: Bool,
                               hasRequestModel: Bool, perRequest: Bool) -> String {
        let stored = "CAST(\(a).total_cost_usd AS REAL)"
        // 兜底表没建成时退化成「库里有多少算多少」。必须显式退化：costSQL 里的
        // 相关子查询在 prepare 阶段就要解析表名，表不存在会让**每一条**查询
        // （汇总/走势/按 app/Tabs/按来源）直接抛错，而不是温和地回落 0。
        guard hasFallbackTable else { return "CASE WHEN \(stored) > 0 THEN \(stored) ELSE 0 END" }

        let billable = billableInputSQL(a, hasSemantics: hasSemantics)
        let price = { (column: String) in
            priceByColumn(a, "\(a).\(column)", billable: billable, multiplier: multiplier, perRequest: perRequest)
        }
        let byPricing = price("pricing_model")
        let byModel = price("model")
        // model 也是占位时才回落 request_model（且要求两者不同）。
        let modelLeg: String
        if hasRequestModel {
            let byRequest = price("request_model")
            modelLeg = """
            COALESCE(\(byModel),
                     CASE WHEN \(isPlaceholderSQL("\(a).model"))
                           AND \(a).request_model IS NOT NULL
                           AND \(a).request_model <> \(a).model
                          THEN \(byRequest) END)
            """
        } else {
            modelLeg = byModel
        }
        return """
        CASE WHEN \(stored) > 0 THEN \(stored)
             ELSE COALESCE(
                CASE WHEN NOT (\(isPlaceholderSQL("\(a).pricing_model"))) THEN \(byPricing)
                     ELSE \(modelLeg)
                END, 0)
        END
        """
    }

    /// 计价基准解析（Swift 侧，供逐行补算用）。与上面 `costSQL` 的 CASE 同一套规则。
    public static func resolvePricingModel(pricingModel: String?, model: String,
                                           requestModel: String?) -> String? {
        func placeholder(_ s: String?) -> Bool {
            let n = (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return n.isEmpty || n == "unknown" || n == "null" || n == "none"
        }
        if !placeholder(pricingModel) { return pricingModel }
        if lookup(model) != nil { return model }
        guard placeholder(model), let rm = requestModel, !rm.isEmpty, rm != model else { return nil }
        return rm
    }

    /// 单行补算（面板明细表用）：db 成本为 0 时按内置表算出四个分项与总价，
    /// 返回 nil 表示保持原值（倍率为 0 的免费行，或内置表也没有该模型）。
    /// `multiplier` 按 `CostMultiplier.value` 读出；`billableInput` 由调用方按 `billableInputSQL` 同一口径算好传入；
    /// `inputTokens` 是库里那一列的原值（含缓存），只用来比 Codex 长上下文的门槛。
    public static func backfilledCosts(
        appType: String, model: String, multiplier: Double, inputTokens: Int64,
        billableInput: Int64, output: Int64, cacheRead: Int64, cacheCreation: Int64
    ) -> (input: String, output: String, cacheRead: String, cacheCreation: String, total: String)? {
        // 倍率 0 = 免费，总价本来就是 0，不是缺价：不补（对齐上游 v4.0.36 跳过零倍率行的补价）。
        guard multiplier != 0, let p = lookup(model) else { return nil }
        let price = CodexLongContext.price(PricingTable.Price(p), appType: appType, model: model, inputTokens: inputTokens)
        let c = price.cost(input: billableInput, output: output, cacheRead: cacheRead, cacheCreation: cacheCreation)
        return (Fmt.usd6(c.input), Fmt.usd6(c.output), Fmt.usd6(c.cacheRead), Fmt.usd6(c.cacheCreation),
                Fmt.usd6((c.input + c.output + c.cacheRead + c.cacheCreation) * multiplier))
    }
}
