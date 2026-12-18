import XCTest

/// MBApp 上的声明：设置面板靠它们循环成分组，持久化键和显示顺序都不能跟着重构漂。
final class MBAppTests: XCTestCase {
    /// rawValue 必须等于库里的 app_type，顺序就是菜单栏里各段的排列。
    func testMenuBarOrderIsUnchanged() {
        XCTAssertEqual(MBApp.allCases.map(\.rawValue),
                       ["claude", "codex", "gemini", "opencode", "agy", "grokbuild", "pi", "mcode", "kimi", "omp", "dsh",
                        "copilot", "workbuddy", "codebuddy", "zcode", "qoder"])
    }

    /// 负责杀的变异体：设置面板直接 ForEach(allCases)，Antigravity 跑到 OpenCode 后面。
    func testSettingsOrderKeepsAntigravityAfterMiniMax() {
        XCTAssertEqual(MBApp.settingsOrder.map(\.title),
                       ["Claude", "Codex", "Gemini", "OpenCode", "Grok", "Pi", "MiniMax Code", "Antigravity",
                        "Kimi Code", "Oh My Pi", "DeepSeek Harness", "Copilot CLI", "WorkBuddy",
                        "CodeBuddy CLI", "ZCode", "Qoder CLI"])
    }

    func testSettingsOrderListsEveryAppOnce() {
        XCTAssertEqual(MBApp.settingsOrder.count, MBApp.allCases.count)
        XCTAssertEqual(Set(MBApp.settingsOrder), Set(MBApp.allCases))
    }

    /// 展开状态的持久化键逐字保留：agy → mb.group.antigravity、grokbuild → mb.group.grok 是历史名。
    func testExpansionKeysKeepTheirPersistedStrings() {
        let keys = Dictionary(uniqueKeysWithValues: MBApp.allCases.map { ($0, $0.expansionKey) })
        XCTAssertEqual(keys, [.claude: "mb.group.claude", .codex: "mb.group.codex", .gemini: "mb.group.gemini",
                              .opencode: "mb.group.opencode", .agy: "mb.group.antigravity", .grokbuild: "mb.group.grok",
                              .pi: "mb.group.pi", .mcode: "mb.group.mcode", .kimi: "mb.group.kimi", .omp: "mb.group.omp",
                              .dsh: "mb.group.dsh", .copilot: "mb.group.copilot",
                              .workbuddy: "mb.group.workbuddy", .codebuddy: "mb.group.codebuddy",
                              .zcode: "mb.group.zcode", .qoder: "mb.group.qoder"])
    }

    func testQuotaNotes() {
        for app in [MBApp.claude, .codex, .agy] { XCTAssertNil(app.quotaNote, "\(app) 有额度数据") }
        for app in [MBApp.gemini, .opencode, .grokbuild, .pi, .mcode] { XCTAssertEqual(app.quotaNote, "No quota API") }
        for app in [MBApp.kimi, .omp, .dsh, .copilot, .workbuddy, .codebuddy, .zcode, .qoder] {
            XCTAssertEqual(app.quotaNote, "Not supported")
        }
    }

    /// 每家的图标要么是包里真有的模板图，要么明说没有（Pi）。负责杀的变异体：新分组的图标名写错 / 忘了放图。
    func testIconAssetsExistInBrandIcons() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../Sources/App/BrandIcons").standardizedFileURL
        for app in MBApp.allCases {
            guard let asset = app.iconAsset else {
                XCTAssertEqual(app, .pi, "只有 Pi 没有图标")
                continue
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(asset).png").path),
                          "\(app) 的图标 \(asset).png 不在 BrandIcons 里")
        }
        XCTAssertEqual(MBApp.copilot.iconAsset, "brand-copilot")
        XCTAssertEqual(MBApp.workbuddy.iconAsset, "brand-workbuddy")
        XCTAssertEqual([MBApp.codebuddy, .zcode, .qoder].map(\.iconAsset), ["brand-codebuddy", "brand-zcode", "brand-qoder"])
    }

    /// 其余持久化键：重构时最容易顺手「修」掉的就是这些字符串。
    func testPersistedSettingKeys() {
        XCTAssertEqual(MBKey.appChips, "mb.appChips")
        XCTAssertEqual(MBKey.groupAll, "mb.group.all")
        XCTAssertEqual(MBKey.quota5H, "mb.quota.5h")
        XCTAssertEqual(MBKey.quotaWeek, "mb.quota.week")
        XCTAssertEqual(MBKey.tokToday, "mb.tokens.today")
        XCTAssertEqual(MBKey.costMonth, "mb.cost.month")
    }
}
