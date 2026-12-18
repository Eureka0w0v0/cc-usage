import Foundation
import os

/// Antigravity 官方额度，照抄 cc-switch v4.0.50（`get_agy_subscription_quota` + `query_live_with_cache`）：
/// 只问 agy 自己的 `/usage`（`agy --print /usage --output-format json`），查的是 agy 现在登着的号。
///
/// 2026-12-08 之前这里自己从 Antigravity 的 state.vscdb 取刷新令牌、拿 Antigravity 内置的 OAuth 客户端换访问令牌、
/// 再带着 agy 的 User-Agent 直查 cloudcode-pa。上游 9f387c2e9（11-27）整套删掉了：Google 的条款把第三方工具借用
/// Antigravity 的 OAuth 客户端算违规。现在 CC Usage 不发任何自己的请求，规则在 `Sources/Shared/Quota/AgyCLI.swift`。
///
/// 一次查询：网关在用（官方登录没在用）、没装 agy → 不显示；钥匙串里没有可用的 agy 登录 → 不跑 agy（后台跑会回退成
/// 交互式登录）；否则跑一次 agy。结果短时复用（界面 20 秒、菜单栏定时 5 分钟、失败最多 20 秒），同时来的查询共用一次运行。
/// 电脑睡着时不跑（本应用加的一层，同 Claude 额度的 WakeGate）。
actor AntigravityQuota {
    static let shared = AntigravityQuota(.live(isAwake: { QuotaCache.shared.wake.isAwake }))

    /// 钥匙串里那条 agy 登录读出来的样子。
    enum LoginRead: Sendable, Equatable {
        /// 读到了（nil = 没有这一条）
        case found(String?)
        /// security 起不来、超时或报了别的错
        case unreadable
    }

    /// 跑一次 agy 的结果。
    enum AgyRun: Sendable, Equatable {
        case finished(status: Int32, stdout: Data)
        case timedOut
        case failedToStart
    }

    /// 这一轮查不到的原因（只进日志）。超时是瞬时的：界面保留上次的数；其余是确定性的：清掉旧数（同上游 resolveDisplayUsage）。
    enum Failure: Error, Equatable, Sendable {
        case gatewayInUse            // 网关在用，官方登录没在用（上游 not_found：不显示）
        case notInstalled            // 没找到 agy（上游 not_found）
        case signedOut               // 钥匙串里没有可用的 agy 登录（上游 Expired：先在 agy 里登录）
        case keychainUnreadable      // 读不了钥匙串
        case launchFailed            // agy 起不来
        case timedOut                // 30 秒没跑完（上游 Err：瞬时）
        case noQuota(exit: Int32)    // 退出码非 0，或输出里没有认识的额度

        var isTransient: Bool { self == .timedOut }
    }

    /// 外部世界都从这里注入，测试不碰真实环境。
    struct Environment: Sendable {
        var locate: @Sendable () -> URL?
        var gatewayInUse: @Sendable () -> Bool
        var skipsKeychainCheck: @Sendable () -> Bool
        var readLogin: @Sendable () -> LoginRead
        var runUsage: @Sendable (URL) -> AgyRun
        var isAwake: @Sendable () -> Bool
        var now: @Sendable () -> Date
        var onFailure: @Sendable (Failure) -> Void
    }

    private static let log = Logger(subsystem: "com.ganxing.ccusage", category: "quota")

    private let env: Environment
    /// 上一次 `/usage` 的结果和查完的时刻（上游 LiveQuery）。
    private var last: (at: Date, result: Result<[AntigravityTier], Failure>)?
    private var running: Task<Result<[AntigravityTier], Failure>, Never>?
    private var lastReported: Failure?

    init(_ env: Environment) {
        self.env = env
    }

    /// 现在该显示的档：nil = 这一轮没有新结论（电脑睡着、查询超时），界面保留上次的；[] = 清掉（不显示、没登录、查询失败）。
    /// `interactive`：用户在界面上点出来的查询（展开设置分组、勾选码片），结果只复用 20 秒；菜单栏定时刷新复用 5 分钟。
    func latest(interactive: Bool) async -> [AntigravityTier]? {
        guard env.isAwake() else { return nil }
        if let running { return Self.shown(await running.value) }
        if let last {
            let succeeded = (try? last.result.get()) != nil
            let window = AgyCLI.reuseWindow(succeeded: succeeded,
                                            requested: interactive ? AgyCLI.reuseInteractive : AgyCLI.reuseBackground)
            if env.now().timeIntervalSince(last.at) < window { return Self.shown(last.result) }
        }
        let task = Task { [env] in await Self.offloaded { Self.query(env) } }
        running = task
        let result = await task.value
        running = nil
        last = (env.now(), result)
        report(result)
        return Self.shown(result)
    }

    private static func shown(_ result: Result<[AntigravityTier], Failure>) -> [AntigravityTier]? {
        switch result {
        case .success(let tiers): return tiers
        case .failure(let failure): return failure.isTransient ? nil : []
        }
    }

    /// 一次查询，顺序同上游：网关 → 找 agy → 钥匙串预检 → 跑 agy。阻塞，只在 GCD 线程上调。
    private static func query(_ env: Environment) -> Result<[AntigravityTier], Failure> {
        if env.gatewayInUse() { return .failure(.gatewayInUse) }
        guard let bin = env.locate() else { return .failure(.notInstalled) }
        if !env.skipsKeychainCheck() {
            switch env.readLogin() {
            case .unreadable: return .failure(.keychainUnreadable)
            case .found(let raw): guard AgyLogin.isUsable(raw, now: env.now()) else { return .failure(.signedOut) }
            }
        }
        switch env.runUsage(bin) {
        case .failedToStart: return .failure(.launchFailed)
        case .timedOut: return .failure(.timedOut)
        case .finished(let status, let stdout):
            guard status == 0, let tiers = AntigravityQuotaParsing.parseUsage(stdout) else {
                return .failure(.noQuota(exit: status))
            }
            return .success(tiers)
        }
    }

    /// 同一个原因只报一次：菜单栏定时一直在查，一整天没登录不能写几千条一样的日志。成功一次就清掉。
    private func report(_ result: Result<[AntigravityTier], Failure>) {
        guard case .failure(let failure) = result else {
            lastReported = nil
            return
        }
        guard failure != lastReported else { return }
        lastReported = failure
        env.onFailure(failure)
    }

    /// 阻塞的活（起子进程、读钥匙串）放到 GCD 线程上：Swift 并发的协作线程总共就几个，跑 agy 要七八秒。
    private static func offloaded<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }
}

// MARK: - 真实环境（只在 App 里组装）

extension AntigravityQuota.Environment {
    static func live(isAwake: @escaping @Sendable () -> Bool) -> Self {
        let log = Logger(subsystem: "com.ganxing.ccusage", category: "quota")
        let locator = AgyLocator()
        return Self(
            locate: { locator.locate() },
            gatewayInUse: {
                let path = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini/config/config.json")
                return AgyCLI.gatewayEnabled(configJSON: FileManager.default.contents(atPath: path))
            },
            skipsKeychainCheck: { AgyCLI.skipsKeychainCheck(env: ProcessInfo.processInfo.environment) },
            readLogin: { readKeychainLogin() },
            runUsage: { bin in
                switch ProcessRunner.runInOwnGroup(bin, AgyCLI.arguments,
                                                   environment: AgyCLI.environment(inherited: ProcessInfo.processInfo.environment),
                                                   currentDirectory: FileManager.default.temporaryDirectory,
                                                   timeout: AgyCLI.runTimeout) {
                case .finished(let out): return .finished(status: out.status, stdout: out.stdout)
                case .timedOut: return .timedOut
                case .failedToStart: return .failedToStart
                }
            },
            isAwake: isAwake,
            now: { Date() },
            onFailure: { failure in
                switch failure {
                case .gatewayInUse: log.debug("Antigravity 在用网关（第三方供应商），官方额度不查")
                case .notInstalled: log.debug("没找到 agy，Antigravity 额度不可用")
                case .signedOut: log.error("钥匙串里没有可用的 Antigravity 登录：在终端运行 agy 并登录后再查额度")
                case .keychainUnreadable: log.error("读不了钥匙串里的 Antigravity 登录")
                case .launchFailed: log.error("agy 起不来，Antigravity 额度查询失败")
                case .timedOut: log.error("agy /usage 超过 \(Int(AgyCLI.runTimeout)) 秒没结束，已杀掉")
                case .noQuota(let exit): log.error("agy /usage 没返回额度（退出码 \(exit)）：在 agy 里登录后再试")
                }
            })
    }

    /// `security find-generic-password -s gemini -a antigravity -w`：44 = 没有这条；别的非零退出码 = 读不了。
    private static func readKeychainLogin() -> AntigravityQuota.LoginRead {
        guard let out = ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/security"),
                                          ["find-generic-password", "-s", AgyLogin.service, "-a", AgyLogin.account, "-w"],
                                          timeout: 15) else { return .unreadable }
        switch out.status {
        case 0:
            let value = String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
            return .found(value.isEmpty ? nil : value)
        case 44: return .found(nil)   // errSecItemNotFound
        default: return .unreadable
        }
    }
}

/// 找真正的 agy 可执行文件（上游 real_agy_bin）：候选目录里第一个是可执行普通文件、又不是旧启动器脚本的；都没有再问登录 shell。
/// 登录 shell 找到的记住（文件还在就一直用），找不到的结论 60 秒内不再问（上游 LOGIN_SHELL_MISS_TTL）。
final class AgyLocator: @unchecked Sendable {
    private let lock = NSLock()
    private var shellHit: String?
    private var shellMissAt: Date?

    func locate() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        for dir in AgyCLI.candidateDirs(path: env["PATH"], home: home) {
            let path = (dir as NSString).appendingPathComponent("agy")
            if Self.isRealAgy(path) { return URL(fileURLWithPath: path) }
        }
        return loginShellAgy(shell: env["SHELL"]).map { URL(fileURLWithPath: $0) }
    }

    private func loginShellAgy(shell: String?) -> String? {
        let cached: String?? = lock.withLock {
            if let hit = shellHit, Self.isRealAgy(hit) { return .some(hit) }
            if let missAt = shellMissAt, Date().timeIntervalSince(missAt) < AgyCLI.loginShellMissTTL { return .some(nil) }
            return nil
        }
        if let cached { return cached }
        var found: String?
        for args in AgyCLI.locateInvocations(shell: shell) where found == nil {
            guard let shell, let out = ProcessRunner.run(URL(fileURLWithPath: shell), args, timeout: AgyCLI.locateTimeout),
                  out.status == 0 else { continue }
            found = AgyCLI.locatedPath(fromShellOutput: String(decoding: out.stdout, as: UTF8.self)).flatMap {
                Self.isRealAgy($0) ? $0 : nil
            }
        }
        lock.withLock {
            shellHit = found
            shellMissAt = found == nil ? Date() : nil
        }
        return found
    }

    private static func isRealAgy(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else { return false }
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 256)) ?? Data()
        return !AgyCLI.isWrapper(head: head)
    }
}
