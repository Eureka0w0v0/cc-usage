import Foundation

// Claude Code 的 OAuth 凭据从哪儿取、怎么取舍（对齐 cc-switch `subscription.rs` 的
// read_claude_credentials / read_claude_credentials_from_keychain_with，含 #8764）。
//
// 只放规则：试哪几次、带什么参数、拿到的条目算不算数。真正起 `security` 进程的 runner
// 由 App 层注入（QuotaService），这样规则能在单测里逐条钉住，不碰真钥匙串。

/// 一份可用的 Claude 凭据。expiry 是凭据里写的过期时刻，用的时候按当前时刻判过没过期（照抄 cc-switch
/// parse_claude_credentials_json）：过期了也照样拿令牌查一次，没查到再请 Claude Code 刷新（见 ClaudeQuotaFetch）。
struct ClaudeCredential: Sendable, Equatable {
    let accessToken: String
    let subscriptionType: String?
    /// 套餐档位，如 `default_claude_max_20x`（非机密字段，只用来显示套餐名，见 ClaudePlan）。
    let rateLimitTier: String?
    var expiry: ClaudeTokenExpiry = .unknown
}

/// 令牌现在的状态：cc-switch `CredentialStatus` 里和令牌有关的三种。
enum ClaudeTokenStatus: Sendable, Equatable {
    case valid
    /// 访问令牌过期了，但刷新令牌还能用：Claude Code 下次运行时自己会换新的（上游 RefreshPending）
    case refreshPending
    /// 过期了，也没有能用的刷新令牌
    case expired
}

/// 凭据里写的过期时刻，换算成 epoch 秒（读法照抄 cc-switch `is_token_expired`，读不懂的当没写、不算过期）。
/// 解析时不碰时钟，用的时候按当前时刻判（status(now:)）。
struct ClaudeTokenExpiry: Sendable, Equatable {
    var accessExpiresAt: UInt64?
    var hasRefreshToken: Bool
    var refreshExpiresAt: UInt64?

    static let unknown = ClaudeTokenExpiry(accessExpiresAt: nil, hasRefreshToken: false, refreshExpiresAt: nil)

    init(accessExpiresAt: UInt64?, hasRefreshToken: Bool, refreshExpiresAt: UInt64?) {
        self.accessExpiresAt = accessExpiresAt
        self.hasRefreshToken = hasRefreshToken
        self.refreshExpiresAt = refreshExpiresAt
    }

    /// 凭据 JSON 里的 OAuth 条目（`claudeAiOauth`）→ 过期信息。
    init(entry: [String: Any]) {
        self.init(accessExpiresAt: Self.seconds(entry["expiresAt"]),
                  hasRefreshToken: (entry["refreshToken"] as? String).map { !$0.isEmpty } ?? false,
                  refreshExpiresAt: Self.seconds(entry["refreshTokenExpiresAt"]))
    }

    /// 同上游：没过期 → 有效；过期了、刷新令牌还在且没过期 → 待刷新；否则 → 过期。
    /// 上游比较的是整秒（`ts_secs < now_secs`），正好到点不算过期。
    func status(now: Date) -> ClaudeTokenStatus {
        let nowSeconds = UInt64(max(0, now.timeIntervalSince1970))
        guard let accessExpiresAt, accessExpiresAt < nowSeconds else { return .valid }
        let refreshExpired = refreshExpiresAt.map { $0 < nowSeconds } ?? false
        return hasRefreshToken && !refreshExpired ? .refreshPending : .expired
    }

    /// 上游的读法：非负整数大于 1e12 当毫秒、否则当秒；字符串先按 RFC3339（chrono parse_from_rfc3339），再按不带时区的
    /// `YYYY-MM-DDTHH:MM:SS[.f]`（按 UTC）；小数、负数、布尔、读不懂的一律 nil。
    static func seconds(_ value: Any?) -> UInt64? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), !CFNumberIsFloatType(number),
                  number.int64Value >= 0 else { return nil }
            let raw = UInt64(number.int64Value)
            return raw > 1_000_000_000_000 ? raw / 1000 : raw
        }
        guard let text = value as? String, let millis = RFC3339.epochMillis(text) ?? naiveUTCMillis(text),
              millis >= 0 else { return nil }
        return UInt64(millis / 1000)
    }

    /// chrono `NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S%.f")` 按 UTC：日期和时间之间只认 `T`，不带时区。
    private static func naiveUTCMillis(_ text: String) -> Int64? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 19, bytes[10] == UInt8(ascii: "T") else { return nil }
        return RFC3339.epochMillis(text + "Z")
    }
}

/// 凭据 JSON 的解析（钥匙串条目与 `~/.claude/.credentials.json` 同一格式）：
/// `{ "claudeAiOauth": { "accessToken": "...", "subscriptionType": "...", "rateLimitTier": "..." } }`，
/// 旧版的键名 `claude.ai_oauth` 同样认。
enum ClaudeCredentialParser {
    enum Failure: Error, Equatable {
        case invalidJSON
        case missingOAuthEntry
        /// 有 Claude 登录，但 Claude Code 已判它失效、清空了令牌：要重新登录。
        case signedOut
        case missingAccessToken
    }

    static func parse(_ json: String) -> Result<ClaudeCredential, Failure> {
        let text = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .failure(.invalidJSON) }
        guard let entry = (root["claudeAiOauth"] ?? root["claude.ai_oauth"]) as? [String: Any]
        else { return .failure(.missingOAuthEntry) }
        // Claude Code 判失效登录只看这一条（CLI 2.1.332：`claudeAiOauth.refreshToken === ""`）：刷新被服务端拒绝
        // （invalid_grant）或登录到期时，它清空两个令牌、留下其余字段，`claude auth status` 随即报未登录。照它的判定认。
        if entry["refreshToken"] as? String == "" { return .failure(.signedOut) }
        guard let token = entry["accessToken"] as? String, !token.isEmpty
        else { return .failure(.missingAccessToken) }
        return .success(ClaudeCredential(accessToken: token,
                                         subscriptionType: entry["subscriptionType"] as? String,
                                         rateLimitTier: entry["rateLimitTier"] as? String,
                                         expiry: ClaudeTokenExpiry(entry: entry)))
    }
}

/// `security find-generic-password … -w` 跑一次的结果：退出码 + 标准输出。
struct SecurityLookupOutput: Sendable {
    let status: Int32
    let stdout: Data
}

/// 从 macOS 钥匙串挑出 Claude Code 的登录。
///
/// 钥匙串里可能有好几条同名（`Claude Code-credentials`）条目，其中有的只存了 MCP 登录
/// （`mcpOAuth`）。只按服务名查时取到哪条不确定，取到那种旧条目就会误报「没有凭据」
/// （上游 #8762）。所以先按当前用户的账户查，查不到可用的登录再退回只按服务名查。
enum ClaudeKeychainLookup {
    static let service = "Claude Code-credentials"
    /// `security` 找不到条目时的退出码（errSecItemNotFound）。
    static let itemNotFound: Int32 = 44

    /// 依次要跑的参数：有用户名时先带 `-a <用户名>`，最后总有一次不带账户的旧查法。
    static func attempts(user: String?) -> [[String]] {
        let base = ["find-generic-password", "-s", service]
        var out: [[String]] = []
        if let user, !user.isEmpty { out.append(base + ["-a", user, "-w"]) }
        out.append(base + ["-w"])
        return out
    }

    /// 钥匙串查下来的结论。除了 `found`，调用方都再去读凭据文件（同上游）；文件也没有时按这个结论报原因。
    enum Outcome: Equatable {
        /// 有一份可用的 Claude 登录
        case found(ClaudeCredential)
        /// 有 Claude 登录的条目，但 Claude Code 已判它失效：要重新登录
        case signedOut
        /// 没有带 Claude 登录的条目
        case notFound
        /// `security` 起不来、超时或报了别的错：这次读不了，不知道有没有登录
        case unreadable
    }

    /// 按顺序试，有可用登录的条目优先：
    /// - 退出码 0 且解析出 token → 用它；
    /// - 退出码 44（没有这条）、输出不是 UTF-8、解析不出 token、登录已失效 → 试下一个（失效登录记下来）；
    /// - runner 返回 nil（进程起不来）或其它退出码 → 不再试钥匙串。
    /// 都没有可用登录时：见过失效登录就是 `signedOut`，否则按最后的情况是 `notFound` 或 `unreadable`。
    static func select(user: String?,
                       run: (_ arguments: [String]) -> SecurityLookupOutput?) -> Outcome {
        var sawSignedOut = false
        for arguments in attempts(user: user) {
            guard let output = run(arguments) else { return sawSignedOut ? .signedOut : .unreadable }
            if output.status == itemNotFound { continue }
            guard output.status == 0 else { return sawSignedOut ? .signedOut : .unreadable }
            guard let json = String(data: output.stdout, encoding: .utf8) else { continue }
            switch ClaudeCredentialParser.parse(json) {
            case .success(let credential): return .found(credential)
            case .failure(.signedOut): sawSignedOut = true
            case .failure: continue
            }
        }
        return sawSignedOut ? .signedOut : .notFound
    }
}
