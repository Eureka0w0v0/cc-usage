import Foundation
import os

// cc-usage-widget 官方订阅额度层：照搬 cc-switch `src-tauri/src/services/subscription.rs`
// 的 Claude 分支，读取 Claude Code 的 OAuth 凭据 → 调 Anthropic 官方用量端点
// → 解析出各限流窗口的真实 utilization%（而非拿 token 数除以占位额度猜）。
//
// 凭据来源（按优先级，与 cc-switch 一致）：
//   1. macOS Keychain: `security find-generic-password -s "Claude Code-credentials" -a $USER -w`，
//      没有可用的登录再不带 `-a` 查一次（同名条目可能只存了 MCP 登录，上游 #8764）
//   2. 文件: ~/.claude/.credentials.json
//   JSON 结构（两种 key 名都兼容）：
//   { "claudeAiOauth": { "accessToken": "...", "expiresAt": <ms>, "subscriptionType": "..." } }
//
// 端点：GET https://api.anthropic.com/api/oauth/usage
//   Header: Authorization: Bearer <token>
//           anthropic-beta: oauth-2025-04-20
//           Accept: application/json
//   响应：{ "five_hour": {utilization, resets_at, ...}, "seven_day": {...},
//          "limits": [ {kind, group, percent, scope:{model:{display_name}}, ...}, ... ],
//          "extra_usage": {...}, ... }
//   其中 5 小时窗口 = "five_hour"，每周窗口 = "seven_day"（utilization 为 0–100）；
//   模型专属周限额（Fable/Opus/Sonnet）在新版里改走顶层 `limits[]`，用 `percent`。
//
// 响应体的解析规则全部在 `Sources/Shared/Quota/ClaudeQuotaParsing.swift`（纯函数，可测）；
// 本文件只负责凭据、网络与缓存。

// MARK: - 数据模型

// QuotaTier 定义见 Sources/Shared/Quota/ClaudeQuotaParsing.swift。

/// 这一轮查不到额度的原因（作为 Result 的 Failure，需符合 Error）。分两类（对齐 cc-switch `isTransientUsageError`）：
/// 瞬时的（一会儿就好）保留上次的数；确定性的清掉旧数、在菜单栏弹窗给出原因（见 QuotaCache.settle）。
enum QuotaStatus: Error, Equatable, Sendable {
    case noCredential     // 没有 Claude Code 登录：钥匙串和凭据文件里都没有
    case signedOut        // 有登录记录，但 Claude Code 已判它失效、清空了令牌：要重新登录
    case expired          // token 过期或鉴权失败(401/403)，Claude Code 也没刷新成功
    case rateLimited(retryAfter: TimeInterval?)   // HTTP 429；retryAfter = 服务端说的再等几秒（没给为 nil），只进日志
    case serverError(Int) // 瞬时：HTTP 5xx。和断网分开：令牌过期时 5xx 照样请 Claude Code 刷新（上游这时拿到的是响应）
    case unreachable(String)  // 瞬时：断网、超时、没有响应、钥匙串这次读不了、电脑要睡了
    case failed(String)   // 确定性：响应解析失败、其它 4xx、凭据文件坏了

    /// 瞬时失败：一会儿就好，保留上次的数（上游再加 10 分钟上限；这里保留到重置时刻，见 2026-11-20 规格方案 A）。
    var isTransient: Bool {
        switch self {
        case .rateLimited, .serverError, .unreachable: return true
        case .noCredential, .signedOut, .expired, .failed: return false
        }
    }

    /// 确定性失败在界面上怎么说；瞬时失败没有（继续显示上次的数）。
    var problem: QuotaProblem? {
        switch self {
        case .noCredential, .signedOut: return .signedOut
        case .expired: return .loginExpired
        case .failed: return .failed
        case .rateLimited, .serverError, .unreachable: return nil
        }
    }
}

/// 额度读不到、而且不是一会儿就好的原因：菜单栏弹窗据此提示（文案在 MenuBarPanel）。
enum QuotaProblem: Equatable, Sendable {
    /// 没有可用的 Claude Code 登录（没登过，或登录已失效）：在终端重新登录
    case signedOut
    /// 令牌被拒，Claude Code 也没刷新成功
    case loginExpired
    /// 其它确定性失败（响应解析失败、其它 4xx、凭据文件坏了），原因在日志里
    case failed
}

/// 一次读取交给界面的：现在能显示的各档额度，（确定性失败时）读不到的原因，以及这些数是什么时候读到的。
struct QuotaRead: Equatable, Sendable {
    var tiers: [QuotaTier]
    var problem: QuotaProblem?
    /// 读到 `tiers` 的时刻；没有数、或是旧版本落盘的数时为 nil。主窗口的节奏线按它算时间过了多少（同上游的 queriedAt）：
    /// 拿旧读数跟现在比，放着不动也会从「用快了」漂成「宽裕」。
    var queriedAt: Date? = nil
}

// MARK: - 进程内共享额度缓存

/// 额度缓存的落盘读写：App 用 UserDefaults，测试注入内存版。
struct QuotaSnapshotStore: Sendable {
    var load: @Sendable () -> QuotaSnapshot?
    var save: @Sendable (QuotaSnapshot) -> Void

    static let userDefaultsKey = "quota.claude.snapshot"
    private static let log = Logger(subsystem: "com.ganxing.ccusage", category: "quota")

    static let userDefaults = QuotaSnapshotStore(
        load: {
            guard let data = UserDefaults.standard.data(forKey: userDefaultsKey) else { return nil }
            do {
                return try QuotaSnapshot.decode(data)
            } catch {
                log.error("额度快照读不出来，当作没有：\(error.localizedDescription, privacy: .public)")
                return nil
            }
        },
        save: { snapshot in
            do {
                UserDefaults.standard.set(try snapshot.encoded(), forKey: userDefaultsKey)
            } catch {
                log.error("额度快照存不下：\(error.localizedDescription, privacy: .public)")
            }
        })
}

/// 把 cc-switch 的额度读取/缓存机制搬到 widget，并补上限流退避与落盘。
///
/// cc-switch 侧：查询结果写入内存 `UsageCache`（**不落盘**，进程重启即空），由
/// react-query 以 `REFETCH_INTERVAL = 5 分钟` 的 staleTime/refetchInterval 为闸门决定
/// 是否真的再打官方接口；系统托盘只读这份内存快照、从不自己发请求
/// （见 cc-switch `src-tauri/src/services/usage_cache.rs` + `src/lib/query/subscription.ts`）。
///
/// widget 侧：一份进程内共享缓存 + 查询闸门（QuotaThrottle）。原生额度定时器（若启用）与 embed 的 `get_quota`
/// 桥接两条读取路径都经过这里，平时合计 **≤1 次 / 5min** 命中 `api.anthropic.com/api/oauth/usage`。
/// 被限流（429）和上游一样不暂停，下一个 5 分钟照常查（2026-12-07）：实测限流锁在当时那份令牌上，Claude Code 一换新令牌
/// 就能查；以前按 Retry-After 暂停，令牌换新以后还干等到锁解除。
/// 与上游不同的几点：
/// - 上次成功的额度和上次查询时刻落盘（QuotaSnapshot，2026-11-20），重启后先显示上次的数、5 分钟内不会一启动就再打；
/// - 失败按 cc-switch `resolveDisplayUsage` 分两类——瞬时的保留上次成功数据（上游只保留 10 分钟，这里保留到重置时刻），
///   确定性的清掉旧数并给出原因（见 settle，2026-12-02）；
/// - 电脑睡着（系统睡眠中的维护唤醒、屏幕关着）时不查（见 WakeGate，2026-12-02）。过了重置时刻的档不再显示。
actor QuotaCache {
    static let shared = QuotaCache(store: .userDefaults)

    /// 电脑醒着才查。系统通知由 App 在组装处接上来（WakeMonitor）。
    nonisolated let wake: WakeGate
    /// 上次成功的数（瞬时失败不清空，确定性失败清空）和上一次确定性失败的原因（成功后清掉）。原因只在内存：重启后等第一次
    /// 查询再有（码片的「—」靠落盘的空 tiers）。
    private var last: QuotaRead
    private var throttle: QuotaThrottle
    /// 在途查询（并发去重 + 首屏等待）：启动时菜单栏先发起查询、面板 1–2s 后跟着读，
    /// 若只看节流闸门会拿到「窗口内但缓存还空」的空数组 → 徽标 "—" 干等 20s。
    /// 挂上在途 Task 后，后来者直接 await 同一次网络请求，首屏即真值。
    private var inflight: Task<Result<[QuotaTier], QuotaStatus>, Never>?
    private let store: QuotaSnapshotStore
    private let now: @Sendable () -> Date

    init(store: QuotaSnapshotStore, wake: WakeGate = WakeGate(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.wake = wake
        self.now = now
        let snapshot = store.load()
        last = QuotaRead(tiers: snapshot?.tiers ?? [], problem: nil, queriedAt: snapshot?.queriedAt)
        throttle = QuotaThrottle(lastAttempt: snapshot?.lastAttempt)
    }

    /// 现在能显示的（过了重置时刻的档丢掉）。
    private var current: QuotaRead { live(last) }

    private func live(_ read: QuotaRead) -> QuotaRead {
        QuotaRead(tiers: QuotaSnapshot.live(read.tiers, now: now()), problem: read.problem, queriedAt: read.queriedAt)
    }

    private func persist() {
        store.save(QuotaSnapshot(tiers: last.tiers, lastAttempt: throttle.lastAttempt, queriedAt: last.queriedAt))
    }

    /// 一次查询的结果之后该显示什么（纯函数；发起方回填和搭车方都经它，先后顺序不影响结果）。对齐 cc-switch
    /// `resolveDisplayUsage`：
    /// - 成功 → 换成新数、原因清掉、记下读到的时刻；空结果保留上次的数和它的时刻（本应用原有取舍）。
    /// - 瞬时失败 → 原样保留（上次的数、时刻和原因都不动）。
    /// - 确定性失败 → 清掉旧数、记下原因：旧数已不可信，再显示会把「要重新登录」藏起来（2026-12-02：登录被清空后，
    ///   码片挂着失效前的百分比过了一天）。
    static func settle(_ result: Result<[QuotaTier], QuotaStatus>, last: QuotaRead, now: Date) -> QuotaRead {
        switch result {
        case .success(let fresh) where fresh.isEmpty: return QuotaRead(tiers: last.tiers, problem: nil, queriedAt: last.queriedAt)
        case .success(let fresh): return QuotaRead(tiers: fresh, problem: nil, queriedAt: now)
        case .failure(let status) where status.isTransient: return last
        case .failure(let status): return QuotaRead(tiers: [], problem: status.problem)
        }
    }

    /// 发起一次真实查询并挂为在途。查询前先记下时刻并落盘：查询中途退出、重启后也不会立刻再打。
    private func launch(_ fetch: @Sendable @escaping () async -> Result<[QuotaTier], QuotaStatus>) async -> QuotaRead {
        throttle.recordAttempt(at: now())
        persist()
        let task = Task<Result<[QuotaTier], QuotaStatus>, Never> { await fetch() }
        inflight = task
        let result = await task.value
        inflight = nil
        apply(result)
        return current
    }

    /// 按 settle 回填并落盘（确定性失败清空的旧数也要落盘，免得重启后复活）。
    private func apply(_ result: Result<[QuotaTier], QuotaStatus>) {
        last = Self.settle(result, last: last, now: now())
        persist()
    }

    /// 缓存优先取额度（`get_quota` 桥接与菜单栏定时刷新用）：
    /// - 有查询在途 → await 同一次请求（首屏拿真值，不再撞「窗口内但缓存空」）。
    /// - 电脑睡着，或闸门不放行（5 分钟内）→ 直接返回上次的结果，**绝不打官方接口**，也不记查询时刻。
    /// - 否则发起查询，结果按 settle 处理。
    func read(fetch: @Sendable @escaping () async -> Result<[QuotaTier], QuotaStatus>) async -> QuotaRead {
        if let inflight { return await joinInflight(inflight) }
        guard wake.isAwake, throttle.mayFetch(now: now(), force: false) else { return current }
        return await launch(fetch)
    }

    /// 搭车在途请求时和发起方看到同样的结果：`inflight.value` 是 **原始** 结果，交给 settle 算，而不是「await 后读
    /// self.last」——发起方回填与本方恢复执行同为 actor 上的独立任务，先后顺序无保证；按结果算则与顺序无关
    /// （瞬时失败两边都保留上次的数，确定性失败两边都清空）。
    private func joinInflight(_ task: Task<Result<[QuotaTier], QuotaStatus>, Never>) async -> QuotaRead {
        let result = await task.value
        return live(Self.settle(result, last: last, now: now()))
    }

    /// 强制取一次，用于用户手动动作（如在菜单栏勾选「额度」码片）：不受 5 分钟间隔限制，
    /// 但电脑睡着时照样不打（返回上次的结果）。已有在途请求时复用它。
    /// 仅供低频用户交互调用（不放进定时器）。
    func forceRefresh(fetch: @Sendable @escaping () async -> Result<[QuotaTier], QuotaStatus>) async -> QuotaRead {
        if let inflight { return await joinInflight(inflight) }
        guard wake.isAwake, throttle.mayFetch(now: now(), force: true) else { return current }
        return await launch(fetch)
    }
}

// MARK: - 额度查询入口（菜单栏 PanelModel 与 embed 桥接 get_quota 共用）

/// 纯静态命名空间：两条读取路径都经同一份 `QuotaCache`（查询闸门 + 睡眠闸门 + 在途去重 + 失败分类 + 落盘）
/// ——这正是「菜单栏与面板的额度数字永远一致」的机制所在。
enum QuotaService {
    /// 缓存优先取额度（菜单栏定时刷新、主窗口 get_quota）：节流窗口内、电脑睡着时只读共享缓存，绝不打官方接口。
    static func read() async -> QuotaRead {
        let cache = QuotaCache.shared
        return await cache.read { await fetch(cache).run() }
    }

    /// 强制取一次（不受 5 分钟间隔限制，电脑睡着时除外）：仅供低频用户交互（勾选额度码片）调用。
    static func forceRead() async -> QuotaRead {
        let cache = QuotaCache.shared
        return await cache.forceRefresh { await fetch(cache).run() }
    }

    private static func fetch(_ cache: QuotaCache) -> ClaudeQuotaFetch {
        ClaudeQuotaFetch(recovery: .shared, isAwake: { cache.wake.isAwake })
    }
}

/// 一次真实查询（照抄 cc-switch `get_local_claude_quota`）：读凭据 → 调官方 /api/oauth/usage（令牌被拒，或令牌本地已过期而
/// 这次没查到，就请 Claude Code 刷新、用它缓存的额度）→ 给每个 tier 附上套餐标签。几头都可注入，失败路径能测。
struct ClaudeQuotaFetch: Sendable {
    var readCredential: @Sendable () -> Result<ClaudeCredential, QuotaStatus> = { ClaudeCredentialReader.read() }
    var planDisplayName: @Sendable () -> String? = { ClaudeConfigReader.planDisplayName() }
    var query: @Sendable (String) async -> Result<[QuotaTier], QuotaStatus> = { await ClaudeUsageAPI.query(token: $0) }
    var report: @Sendable (QuotaStatus) -> Void = { ClaudeQuotaFetch.log($0) }
    /// 令牌过期或被拒以后请 Claude Code 刷新（ClaudeLoginRecovery）。没有默认值：测试必须换成假的，免得真去跑 claude。
    let recovery: ClaudeLoginRecovery
    /// 电脑是不是醒着（QuotaCache 的 WakeGate）。请 Claude Code 刷新令牌前再看一眼。没有默认值，理由同上。
    let isAwake: @Sendable () -> Bool
    /// 判令牌过没过期用的当前时刻。
    var now: @Sendable () -> Date = { Date() }

    /// 直接查没查到时，要不要请 Claude Code 跑 `/usage`（照抄 cc-switch `claude_quota_from` + `needs_cli_usage`）：
    /// - 401/403（`.expired`）：要，不管本地看令牌过没过期；
    /// - 断网、超时（`.unreachable`）：不要，原样交回（上游这时是 Err，`?` 直接传播）；
    /// - 其它拿到了响应的失败（429、5xx、其它 4xx、坏响应体）：令牌本地已过期（待刷新或过期）才要。
    ///   2026-12-07：过期令牌连撞 401 后被锁（429），锁只锁那份旧令牌，换新令牌就能查。
    static func needsClaudeCode(_ direct: Result<[QuotaTier], QuotaStatus>, token: ClaudeTokenStatus) -> Bool {
        switch direct {
        case .success: return false
        case .failure(.expired): return true
        case .failure(.unreachable): return false
        case .failure: return token != .valid
        }
    }

    private static let logger = Logger(subsystem: "com.ganxing.ccusage", category: "quota")

    /// 经 QuotaCache 的闸门，最多 5 分钟一次（限流时更少），不用再去重。
    private static func log(_ status: QuotaStatus) {
        switch status {
        case .noCredential: logger.info("没有 Claude 登录，额度不可用")
        case .signedOut:
            logger.error("Claude Code 已退出登录（它判这份登录已失效、清空了令牌），额度读不到；在终端运行 claude auth login 重新登录")
        case .expired: logger.error("Claude 额度查询失败：令牌过期或鉴权失败")
        case .rateLimited(let retryAfter):
            let wait = retryAfter.map { "服务端说再等 \(Int($0)) 秒" } ?? "没给 Retry-After"
            logger.error("Claude 额度查询失败：API 限流 (HTTP 429)，\(wait, privacy: .public)；5 分钟后照常再查")
        case .serverError(let status):
            logger.error("Claude 额度查询失败：API 错误 (HTTP \(status))")
        case .unreachable(let reason), .failed(let reason):
            logger.error("Claude 额度查询失败：\(reason, privacy: .public)")
        }
    }

    /// 失败原因经 report 记下，再原样交给 QuotaCache（瞬时失败保留上次的数，确定性的清掉）。
    func run() async -> Result<[QuotaTier], QuotaStatus> {
        // 读凭据、读 Claude Code 配置都是阻塞操作（spawn security / 读文件），放后台线程
        let (credResult, displayName) = await Task.detached(priority: .utility) { [readCredential, planDisplayName] in
            (readCredential(), planDisplayName())
        }.value
        let cred: ClaudeCredential
        switch credResult {
        case .success(let value):
            cred = value
        case .failure(let status):
            report(status)
            return .failure(status)
        }

        switch await queryOrRecover(cred) {
        case .success(var tiers):
            let plan = ClaudePlan.label(displayName: displayName, subscriptionType: cred.subscriptionType,
                                        rateLimitTier: cred.rateLimitTier)
            for i in tiers.indices { tiers[i].planLabel = plan }
            return .success(tiers)
        case .failure(let status):
            report(status)
            return .failure(status)
        }
    }

    /// 照抄上游：令牌过期了也先拿它直接查一次；没查到、按 needsClaudeCode 是令牌的问题，就请 Claude Code 刷新，用它缓存的额度
    /// （account_quota_with_cache）；缓存不够新就报过期（上游这时交回的也是「过期」那条结果）。每次都照常拿钥匙串里的令牌查。
    private func queryOrRecover(_ credential: ClaudeCredential) async -> Result<[QuotaTier], QuotaStatus> {
        let direct = await query(credential.accessToken)
        guard Self.needsClaudeCode(direct, token: credential.expiry.status(now: now())) else { return direct }
        // 刷新令牌前再看一眼：查询途中刚好入睡的话，刷新会被睡眠扯断、把登录弄丢（2026-12-02）。按瞬时失败交回，醒来再刷新。
        // 上游没有这一层。
        guard isAwake() else { return .failure(.unreachable("电脑要睡了，醒来再请 Claude Code 刷新令牌")) }
        guard let tiers = await recovery.recover() else { return .failure(.expired) }
        return .success(tiers)
    }
}

// MARK: - 凭据读取（照搬 subscription.rs 的 read_claude_credentials）

/// 纯 Foundation、可在后台线程执行的凭据读取器。取舍规则（先当前用户账户、再旧查法、
/// 最后凭据文件）和 JSON 解析都在 `Sources/Shared/Quota/ClaudeCredentialSource.swift`，这里只起进程、读文件。
enum ClaudeCredentialReader {
    /// `security` 最多等多久。钥匙串弹窗要等用户点，不能太短；但也不能无限：这段卡住时 QuotaCache.inflight 不结束，
    /// 所有 get_quota 搭车方一起等。超时当查不到，接着读凭据文件。
    private static let keychainTimeout: TimeInterval = 60

    /// 按优先级读取：Keychain → 文件。返回凭据或降级状态。
    static func read() -> Result<ClaudeCredential, QuotaStatus> {
        // 来源 1：macOS Keychain。上游取 $USER；从访达启动时环境里没有它的话退回登录名（同一个值）。
        let env = ProcessInfo.processInfo.environment["USER"] ?? ""
        let user = env.isEmpty ? NSUserName() : env
        let keychain = ClaudeKeychainLookup.select(user: user, run: runSecurity)
        if case .found(let credential) = keychain { return .success(credential) }
        // 来源 2：~/.claude/.credentials.json（钥匙串没给出可用登录时照旧读它，同上游）
        let path = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".claude/.credentials.json")
        guard FileManager.default.fileExists(atPath: path) else {
            return .failure(statusWithoutFile(keychain))
        }
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .failure(.failed("读取凭据文件失败"))
        }
        switch ClaudeCredentialParser.parse(content) {
        case .success(let credential):
            return .success(credential)
        case .failure(.signedOut):
            return .failure(.signedOut)
        case .failure(.invalidJSON):
            return .failure(.failed("凭据 JSON 解析失败"))
        case .failure(.missingOAuthEntry):
            return .failure(.failed("凭据中缺少 OAuth 条目"))
        case .failure(.missingAccessToken):
            return .failure(.failed("accessToken 为空或缺失"))
        }
    }

    /// 钥匙串没给出可用登录、也没有凭据文件时报什么：登录已失效 → 要重新登录；没有条目 → 没登录；
    /// 钥匙串这次读不了 → 瞬时（不知道有没有登录，不能冒充「没登录」把额度清掉）。
    static func statusWithoutFile(_ keychain: ClaudeKeychainLookup.Outcome) -> QuotaStatus {
        switch keychain {
        case .signedOut: return .signedOut
        case .notFound: return .noCredential
        // found 走不到这里（read 先交回了凭据），归到读不了只为穷举
        case .unreadable, .found: return .unreachable("钥匙串读不了（security 起不来、超时或报错）")
        }
    }

    /// 跑一次 `/usr/bin/security <arguments>`；进程起不来或超时返回 nil。
    private static func runSecurity(_ arguments: [String]) -> SecurityLookupOutput? {
        ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/security"), arguments, timeout: keychainTimeout)
            .map { SecurityLookupOutput(status: $0.status, stdout: $0.stdout) }
    }
}

// MARK: - Claude Code 全局配置里的套餐显示名

/// Claude Code 的全局配置：套餐显示名（`oauthAccount.planDisplayName`，来自 `/api/oauth/profile`，见 ClaudePlan）、
/// 当前登录账号和它缓存的额度（见 ClaudeUsageCache）都在这里。
/// 文件位置同 Claude Code 2.1.316（上游 Slot::global_config 同理）：旧版 `~/.claude/.config.json` 非空就用它，否则 `~/.claude.json`。
/// CLAUDE_CONFIG_DIR 只对终端里起的 Claude Code 生效；本应用从访达启动，和钥匙串只查默认条目一样只看默认位置。
enum ClaudeConfigReader {
    private static let log = Logger(subsystem: "com.ganxing.ccusage", category: "quota")

    /// 全局配置的内容。不存在（没装 Claude Code、API key 登录）返回 nil，属正常情况只记 debug；读不了记错误。
    static func profileData() -> Data? {
        let home = NSHomeDirectory() as NSString
        let legacy = home.appendingPathComponent(".claude/.config.json")
        let path = fileSize(legacy) > 0 ? legacy : home.appendingPathComponent(".claude.json")
        guard FileManager.default.fileExists(atPath: path) else {
            log.debug("没有 Claude Code 全局配置")
            return nil
        }
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            log.error("读取 Claude Code 全局配置失败：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 读不到返回 nil，套餐名回落到按凭据推断。
    static func planDisplayName() -> String? {
        guard let data = profileData() else { return nil }
        let name = ClaudePlan.displayName(fromClaudeConfig: data)
        if name == nil { log.debug("Claude Code 配置里没有 planDisplayName，套餐名按凭据推断") }
        return name
    }

    /// 文件大小；不存在或读不到属性都按 0（旧版配置文件绝大多数人没有，属正常情况，不记日志）。
    private static func fileSize(_ path: String) -> Int {
        guard FileManager.default.fileExists(atPath: path),
              let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return 0 }
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }
}

// MARK: - 官方用量 API（照搬 subscription.rs 的 query_claude_quota）

enum ClaudeUsageAPI {
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    static func query(token: String) async -> Result<[QuotaTier], QuotaStatus> {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            return .failure(.unreachable("网络错误: \(error.localizedDescription)"))
        }

        guard let http = resp as? HTTPURLResponse else {
            return .failure(.unreachable("无 HTTP 响应"))
        }
        return interpret(status: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                         body: data, now: Date())
    }

    /// HTTP 响应 → 额度或失败原因（纯函数，可测）。401/403 是令牌问题；429 带上服务端说的再等几秒（只进日志）。
    /// 其它失败按 cc-switch `isTransientUsageError` 分：5xx 是瞬时的（保留上次的数），其它 4xx 和响应体解析失败是确定性的
    /// （清掉旧数、给出原因）。
    static func interpret(status: Int, retryAfter: String?, body: Data, now: Date) -> Result<[QuotaTier], QuotaStatus> {
        if status == 401 || status == 403 {
            return .failure(.expired)
        }
        if status == 429 {
            return .failure(.rateLimited(retryAfter: RetryAfter.seconds(retryAfter, now: now)))
        }
        if (500..<600).contains(status) {
            return .failure(.serverError(status))
        }
        guard (200..<300).contains(status) else {
            return .failure(.failed("API 错误 (HTTP \(status))"))
        }
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return .failure(.failed("解析 API 响应失败"))
        }
        return .success(ClaudeQuotaParser.parse(root))
    }
}
