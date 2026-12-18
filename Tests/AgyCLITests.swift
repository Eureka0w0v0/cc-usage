import XCTest

// 跑 agy 的规则（AgyCLI / AgyLogin），照抄 cc-switch v4.0.50：agy_config.rs 的 real_agy_bin、background_command、
// live_gateway_enabled，subscription_agy.rs 的 build_usage_command、uses_file_token_storage、keychain_quota_failure，
// commands/agy_account.rs 的 query_live_with_cache。都是纯规则，不起进程、不碰钥匙串。
final class AgyCLITests: XCTestCase {
    // 找 agy 的顺序：PATH 里的目录 → ~/.local/bin → Homebrew 两处 → ~/.gemini/bin（只装了桌面版时 agy 在这里，#10162）。
    // 负责杀的变异体：漏了 ~/.gemini/bin / 顺序颠倒 / PATH 里的空段当成当前目录。
    func testCandidateDirectoriesFollowUpstream() {
        XCTAssertEqual(AgyCLI.candidateDirs(path: "/a::/b", home: "/Users/x"),
                       ["/a", "/b", "/Users/x/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/Users/x/.gemini/bin"])
        XCTAssertEqual(AgyCLI.candidateDirs(path: nil, home: "/h"),
                       ["/h/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/h/.gemini/bin"])
    }

    // cc-switch 旧测试版装过的启动器脚本（开头 256 字节里带标记）不算 agy，不能拉起。
    func testLegacyWrapperIsNotAgy() {
        XCTAssertTrue(AgyCLI.isWrapper(head: Data("#!/bin/sh\n# cc-switch-agy-wrapper\nexec real\n".utf8)))
        XCTAssertFalse(AgyCLI.isWrapper(head: Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00])))
    }

    // 登录 shell 兜底：先 `-l -c`，zsh / bash 再试一次交互式；输出里取最后一行绝对路径（交互式配置可能先打印别的）。
    // 负责杀的变异体：非 zsh/bash 也跑交互式 / 取第一行 / 把 alias 定义当路径。
    func testLoginShellProbe() {
        XCTAssertEqual(AgyCLI.locateInvocations(shell: "/bin/zsh"),
                       [["-l", "-c", "command -v agy"], ["-l", "-i", "-c", "command -v agy"]])
        XCTAssertEqual(AgyCLI.locateInvocations(shell: "/opt/homebrew/bin/fish"), [["-l", "-c", "command -v agy"]])
        XCTAssertEqual(AgyCLI.locateInvocations(shell: nil), [])
        XCTAssertEqual(AgyCLI.locatedPath(fromShellOutput: "welcome\n/usr/local/bin/agy\n  /Users/x/.gemini/bin/agy \n"),
                       "/Users/x/.gemini/bin/agy")
        XCTAssertNil(AgyCLI.locatedPath(fromShellOutput: "agy: aliased to agy --fast\n"))
    }

    // 子进程环境：继承本进程的，关掉 agy 自动更新，去掉会让 agy 改走 Key 模式的两个变量。
    // 负责杀的变异体：没关自动更新（后台跑出更新子进程）/ 留着 GEMINI_API_KEY（查到的不是官方登录）。
    func testEnvironment() {
        let env = AgyCLI.environment(inherited: ["PATH": "/usr/bin", "GEMINI_API_KEY": "k",
                                                 "GOOGLE_GEMINI_BASE_URL": "http://x", "HTTPS_PROXY": "http://p"])
        XCTAssertEqual(env, ["PATH": "/usr/bin", "HTTPS_PROXY": "http://p", "AGY_CLI_DISABLE_AUTO_UPDATE": "true"])
        XCTAssertEqual(AgyCLI.arguments, ["--print", "/usage", "--output-format", "json"])
    }

    // ADC 登录、文件存令牌（SSH 会话里 agy 不用钥匙串，或显式强制）时不查钥匙串里的登录。
    func testWhenTheKeychainCheckIsSkipped() {
        XCTAssertFalse(AgyCLI.skipsKeychainCheck(env: [:]))
        XCTAssertFalse(AgyCLI.skipsKeychainCheck(env: ["AGY_ADC_AUTH": "false"]))
        for env in [["AGY_ADC_AUTH": "TRUE"], ["SSH_CONNECTION": "1 2 3 4"], ["SSH_CLIENT": ""], ["SSH_TTY": "/dev/ttys001"],
                    ["AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"]] {
            XCTAssertTrue(AgyCLI.skipsKeychainCheck(env: env), "\(env)")
        }
    }

    // 网关开着（启用的是第三方卡）时 agy 走网关、官方登录没在用：`/gateway/enabled` 为 true 才算，读不了、不是 JSON 都算没开。
    func testGatewayDetection() {
        XCTAssertTrue(AgyCLI.gatewayEnabled(configJSON: Data(#"{"gateway":{"enabled":true,"url":"x"}}"#.utf8)))
        for junk in [nil, Data(), Data("x".utf8), Data(#"{"gateway":{"enabled":"true"}}"#.utf8),
                     Data(#"{"gateway":{"enabled":false}}"#.utf8), Data(#"{"gateway":true}"#.utf8)] as [Data?] {
            XCTAssertFalse(AgyCLI.gatewayEnabled(configJSON: junk))
        }
    }

    // 钥匙串里 agy 的登录（service `gemini`、account `antigravity`）：go-keyring 格式（`go-keyring-base64:` + base64 JSON）
    // 或裸 JSON。有刷新令牌就能用；没有的话要有访问令牌且没过期（没写过期时间也算没过期）。
    // 负责杀的变异体：不认 go-keyring 前缀 / 空刷新令牌也算 / 过期的访问令牌也算 / 没写过期时间算过期。
    func testUsableLogin() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)   // 2027-01-15T08:00:00Z
        func keyring(_ json: String) -> String { "go-keyring-base64:" + Data(json.utf8).base64EncodedString() }
        let usable = [
            keyring(#"{"token":{"refresh_token":"r","expiry":"2000-01-01T00:00:00Z"}}"#),
            #"{"token":{"refresh_token":"r"}}"#,
            #"{"token":{"access_token":"a","expiry":"2027-01-15T08:00:01Z"}}"#,
            #"{"token":{"access_token":"a"}}"#,
            #"{"token":{"access_token":"a","expiry":null}}"#,
        ]
        for raw in usable { XCTAssertTrue(AgyLogin.isUsable(raw, now: now), raw) }
        let unusable: [String?] = [
            nil, "", "not JSON", "go-keyring-base64:%%%", keyring("[]"),
            #"{"writer_id":"fixture","auth_method":"consumer"}"#,
            #"{"token":{"refresh_token":""}}"#,
            #"{"token":{"access_token":"a","expiry":"2027-01-15T08:00:00Z"}}"#,
            #"{"token":{"access_token":"a","expiry":"tomorrow"}}"#,
            #"{"token":{"access_token":"a","expiry":1900000000}}"#,
            #"{"token":{"access_token":""}}"#,
        ]
        for raw in unusable { XCTAssertFalse(AgyLogin.isUsable(raw, now: now), String(describing: raw)) }
    }

    // 复用上一次 /usage 的结果：成功的按调用方给的窗口（界面 20 秒、菜单栏定时 5 分钟），失败的最多 20 秒。
    func testReuseWindow() {
        XCTAssertEqual(AgyCLI.reuseWindow(succeeded: true, requested: 300), 300)
        XCTAssertEqual(AgyCLI.reuseWindow(succeeded: false, requested: 300), 20)
        XCTAssertEqual(AgyCLI.reuseWindow(succeeded: false, requested: 5), 5)
        XCTAssertEqual(AgyCLI.reuseInteractive, 20)
        XCTAssertEqual(AgyCLI.reuseBackground, 300)
        XCTAssertEqual(AgyCLI.runTimeout, 30)
    }
}
