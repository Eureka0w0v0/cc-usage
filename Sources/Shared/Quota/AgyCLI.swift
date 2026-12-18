import Foundation

/// 怎么跑 agy 查 Antigravity 额度，照抄 cc-switch v4.0.50：`agy_config.rs`（real_agy_bin、background_command、
/// live_gateway_enabled）、`subscription_agy.rs`（build_usage_command、uses_file_token_storage）、
/// `commands/agy_account.rs`（QUOTA_REUSE_INTERACTIVE、QUOTA_FAILURE_REUSE、托盘 300 秒）。
///
/// 只放规则：参数、环境、到哪儿找 agy、什么时候不查、结果复用多久。真正起进程、读文件的在 App 层（AntigravityQuota）。
/// CC Usage 不拿 agy 的令牌、也不冒充 agy 的客户端去问 Google（上游 9f387c2e9：Google 的条款把这算违规），
/// 额度只问 agy 自己的 `/usage`——它不调模型、不新建会话，启动要七八秒。
enum AgyCLI {
    static let arguments = ["--print", "/usage", "--output-format", "json"]
    /// 跑一次 `/usage` 最多等这么久（上游 TIMEOUT），超时杀掉整个进程组。
    static let runTimeout: TimeInterval = 30
    /// 在登录 shell 里找 agy 最多等多久；找不到的结论记多久（上游 LOGIN_SHELL_MISS_TTL）。
    static let locateTimeout: TimeInterval = 2
    static let loginShellMissTTL: TimeInterval = 60
    /// 上一次 `/usage` 的结果复用多久：用户在界面上点出来的查询 20 秒，菜单栏定时刷新 5 分钟（同上游托盘），失败最多 20 秒。
    static let reuseInteractive: TimeInterval = 20
    static let reuseBackground: TimeInterval = 300
    static let failureReuse: TimeInterval = 20
    /// cc-switch 旧测试版（#8268）装过的启动器脚本开头带的标记：它不是真的 agy，不能拉起。
    static let wrapperMark = "cc-switch-agy-wrapper"

    /// 找 agy 的目录：PATH → ~/.local/bin → Homebrew（Apple 芯片 / Intel）→ ~/.gemini/bin（只装了桌面版时 agy 在这里，
    /// 桌面版不把它加进 PATH，上游 #10162）。都没有再问登录 shell（locateInvocations）。
    static func candidateDirs(path: String?, home: String) -> [String] {
        let pathDirs = (path ?? "").split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        return pathDirs + [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.gemini/bin"]
    }

    /// 文件开头（读 256 字节）带旧启动器标记的不算 agy。
    static func isWrapper(head: Data) -> Bool {
        String(decoding: head.prefix(256), as: UTF8.self).contains(wrapperMark)
    }

    /// 在登录 shell 里问 agy 在哪：先 `-l -c`，zsh / bash 再试一次交互式（nvm、PATH 常写在交互式配置里）。
    static func locateInvocations(shell: String?) -> [[String]] {
        guard let shell, shell.hasPrefix("/") else { return [] }
        let first = ["-l", "-c", "command -v agy"]
        let base = (shell as NSString).lastPathComponent
        return base == "zsh" || base == "bash" ? [first, ["-l", "-i", "-c", "command -v agy"]] : [first]
    }

    /// 登录 shell 输出里最后一行绝对路径（交互式配置可能先打印别的；`command -v` 遇到 alias 打的是定义，不算）。
    static func locatedPath(fromShellOutput output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix("/") }
    }

    /// 子进程环境：继承本进程的，关掉 agy 的自动更新（免得后台跑出更新子进程），去掉会让 agy 改走 Key 模式的两个变量
    /// （只问官方登录）。上游另会带上 CC Switch 设置里的全局代理；CC Usage 没有代理设置，继承的环境里有就照用。
    static func environment(inherited: [String: String]) -> [String: String] {
        var env = inherited
        env["GEMINI_API_KEY"] = nil
        env["GOOGLE_GEMINI_BASE_URL"] = nil
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        return env
    }

    /// ADC 登录，或 agy 把令牌存在文件里（SSH 会话、显式强制）时，钥匙串里没有它的登录，不做钥匙串预检。
    static func skipsKeychainCheck(env: [String: String]) -> Bool {
        if env["AGY_ADC_AUTH"]?.lowercased() == "true" { return true }
        return ["SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "AGY_CLI_FORCE_FILE_TOKEN_STORAGE"].contains { env[$0] != nil }
    }

    /// `~/.gemini/config/config.json` 开着网关（启用的是第三方卡）：agy 走网关、官方登录没在用，`/usage` 只会回空的额度组。
    /// 没有文件、读不了、解析不了都算没开。
    static func gatewayEnabled(configJSON: Data?) -> Bool {
        guard let configJSON,
              let root = try? JSONSerialization.jsonObject(with: configJSON) as? [String: Any],
              let gateway = root["gateway"] as? [String: Any],
              let enabled = gateway["enabled"] as? NSNumber,
              CFGetTypeID(enabled) == CFBooleanGetTypeID() else { return false }
        return enabled.boolValue
    }

    /// 上一次的结果还能用多久：成功的按调用方要的窗口，失败的（含超时）最多 failureReuse。
    static func reuseWindow(succeeded: Bool, requested: TimeInterval) -> TimeInterval {
        succeeded ? requested : min(requested, failureReuse)
    }
}

/// 钥匙串里 agy 的官方登录（service `gemini`、account `antigravity`，agy 用 go-keyring 写），照抄 cc-switch
/// `agy_account/keychain.rs` 的 decode 和 `subscription_agy.rs` 的 keychain_quota_failure。
/// 只在本机看一眼有没有可用的登录，令牌不外传、不落盘：没有可用登录时后台跑 agy 会回退成交互式登录。
enum AgyLogin {
    static let service = "gemini"
    static let account = "antigravity"
    private static let goKeyringPrefix = "go-keyring-base64:"

    /// go-keyring 的格式（`go-keyring-base64:` 加 base64 的 JSON），或裸 JSON；不是 JSON 对象返回 nil。
    static func decode(_ raw: String) -> [String: Any]? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let json: Data?
        if text.hasPrefix(goKeyringPrefix) {
            json = Data(base64Encoded: String(text.dropFirst(goKeyringPrefix.count)))
        } else {
            json = Data(text.utf8)
        }
        guard let json else { return nil }
        return (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
    }

    /// 能不能拿来查额度：有刷新令牌就能（Google 不轮换刷新令牌，agy 自己会换新的访问令牌）；没有的话要有访问令牌，
    /// 而且没写过期时间、或过期时间（RFC3339）还没到。
    static func isUsable(_ raw: String?, now: Date) -> Bool {
        guard let raw, let credential = decode(raw), let token = credential["token"] as? [String: Any] else { return false }
        if let refresh = token["refresh_token"] as? String, !refresh.isEmpty { return true }
        guard let access = token["access_token"] as? String, !access.isEmpty else { return false }
        switch token["expiry"] {
        case nil, is NSNull: return true
        case let expiry as String:
            guard let millis = RFC3339.epochMillis(expiry) else { return false }
            return floorDiv(millis, 1000) > Int64(now.timeIntervalSince1970.rounded(.down))
        default: return false
        }
    }

    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        a >= 0 ? a / b : -((-a + b - 1) / b)
    }
}
