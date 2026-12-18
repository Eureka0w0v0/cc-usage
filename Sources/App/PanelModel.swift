import SwiftUI
import WidgetKit
import Combine
import AppKit

// MARK: - 视图模型（含每 N 秒自动刷新）

@MainActor
final class PanelModel: ObservableObject {
    @Published var snap: UsageSnapshot?
    @Published var error: String?

    // 菜单栏专用汇总（始终「全部来源/模型」，不随主窗口的来源/模型筛选变化）：今日 / 近 7 天 / 近 30 天
    // （按自然日回溯，见 UsageWindow.lookbackStart）。
    // 口径 = store.rangeSummary（logs + rollups 两表合并），与 cc-switch 对应区间数字一致。
    @Published var mbToday: UsageSummary?
    @Published var mbWeek: UsageSummary?
    @Published var mbMonth: UsageSummary?
    /// 各家的额度读数，三个来源的类型在写进来时转成 QuotaReading。
    /// - Claude：官方订阅额度窗口（five_hour / seven_day），有「额度」码片开启时才查；实际是否命中官方接口由
    ///   QuotaCache 5 分钟节流决定。
    /// - Codex：限额窗口快照，勾了 codex.quota.* 或展开设置分组才扫描。
    /// - Antigravity：官方额度各档，勾了 agy.quota.* 或展开设置分组才联网查。
    @Published var quota: [MBApp: [QuotaReading]] = [:]
    /// Claude 套餐显示名（如 "Max 20x"），随额度一起从凭据里读出来；还没拉过额度时为 nil、界面上不显示。
    @Published var claudePlanLabel: String?
    /// Claude 额度读不到、而且不是一会儿就好的原因（没登录、登录过期没刷新成功…），弹窗据此提示；读到了就是 nil。
    @Published var claudeQuotaProblem: QuotaProblem?

    // 菜单栏码片开关——放在 @Published（而非视图里的 @AppStorage）里，因为 MenuBarExtra 的 label
    // 对 @AppStorage 变化不可靠响应，但对本 model 的 @Published 变化一定响应（Tokens 数已验证）。
    // didSet 落盘 UserDefaults；勾选额度即刻强制取一次。
    @Published var mbTokToday: Bool  { didSet { persist(MBKey.tokToday,  mbTokToday) } }
    @Published var mbTokWeek: Bool   { didSet { persist(MBKey.tokWeek,   mbTokWeek) } }
    @Published var mbTokMonth: Bool  { didSet { persist(MBKey.tokMonth,  mbTokMonth) } }
    @Published var mbCostToday: Bool { didSet { persist(MBKey.costToday, mbCostToday) } }
    @Published var mbCostWeek: Bool  { didSet { persist(MBKey.costWeek,  mbCostWeek) } }
    @Published var mbCostMonth: Bool { didSet { persist(MBKey.costMonth, mbCostMonth) } }
    @Published var mbQuota5H: Bool   { didSet { persist(MBKey.quota5H,   mbQuota5H);   if mbQuota5H { refreshQuotaNow() } } }
    @Published var mbQuotaWeek: Bool { didSet { persist(MBKey.quotaWeek, mbQuotaWeek); if mbQuotaWeek { refreshQuotaNow() } } }
    /// 菜单栏 ⚡ 图标开关。全关 + 码片全空时 label 会兜底显示 "CC"，状态项不会隐身。
    @Published var mbShowIcon: Bool  { didSet { persist(MBKey.icon, mbShowIcon) } }
    /// 额度码片画进度条（默认）还是写百分比数字。条更窄也更好扫，但精确值就看不到了，
    /// 是主观取舍 → 给个开关，不替用户拍板。
    @Published var mbQuotaBar: Bool  { didSet { persist(MBKey.quotaBar, mbQuotaBar) } }

    /// 按 AI 分组的码片选中集（ChipKey 的 rawValue）。
    /// didSet 落盘 + 立即补一轮 reload，让新勾选的数字马上出现。
    @Published var mbAppChips: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(mbAppChips).sorted(), forKey: MBKey.appChips)
            resetWidthCap()   // 勾选变化：解除上限，按新内容全宽重估
            if started { reload() }
        }
    }

    /// 单个 AI 的 D/W/M 汇总（只算勾了码片的 app，reload 时装配）。
    @Published var mbAppSummaries: [String: MenuBarDataLoader.AppPeriods] = [:]

    /// 菜单栏宽度上限：nil = 全宽（默认）。规则在 WidthGovernor；放在 @Published 里是因为 MenuBarExtra 的
    /// label 只对本 model 的 @Published 变化可靠响应（见上面码片开关的注释）。
    @Published var mbWidthCap: CGFloat? = nil
    // 读写都在 MenuBarWidthGovernor.swift 的 extension 里，故不能 private。
    var widthGovernor = WidthGovernor()
    private var visTimer: AnyCancellable?
    weak var statusWindow: NSWindow?     // 状态项窗口（长命），找到一次就留着
    var panelWindowClass: AnyClass?      // 面板窗口的类对象，比对指针即可，免去每秒建串

    var mbAnyQuotaOn: Bool { mbQuota5H || mbQuotaWeek }
    private func persist(_ key: String, _ val: Bool) {
        UserDefaults.standard.set(val, forKey: key)
    }

    func chipOn(_ key: ChipKey) -> Bool { mbAppChips.contains(key) }
    /// 设置面板 checkbox 的绑定入口（Set 成员 ↔ Toggle）。
    func chipBinding(_ key: ChipKey) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.mbAppChips.contains(key) ?? false },
            set: { [weak self] on in
                guard let self else { return }
                if on { self.mbAppChips.insert(key.rawValue) } else { self.mbAppChips.remove(key.rawValue) }
            }
        )
    }

    init(store: UsageStore) {
        self.store = store
        let d = UserDefaults.standard
        func load(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) == nil ? def : d.bool(forKey: k) }
        mbTokToday  = load(MBKey.tokToday,  true)   // 默认：今日 Tokens + 今日花费（与旧版一致）
        mbTokWeek   = load(MBKey.tokWeek,   false)
        mbTokMonth  = load(MBKey.tokMonth,  false)
        mbCostToday = load(MBKey.costToday, true)
        mbCostWeek  = load(MBKey.costWeek,  false)
        mbCostMonth = load(MBKey.costMonth, false)
        mbQuota5H   = load(MBKey.quota5H,   false)
        mbQuotaWeek = load(MBKey.quotaWeek, false)
        mbShowIcon  = load(MBKey.icon,      true)
        mbQuotaBar  = load(MBKey.quotaBar,   true)
        mbAppChips  = Set(d.stringArray(forKey: MBKey.appChips) ?? [])
        Self.migrateLegacyDefaults(d, chips: &mbAppChips)
        // embed 面板持久化的刷新间隔（ms，set_setting 写入）：启动时接管为全局节奏，
        // 菜单栏与面板从第一秒起就一致。没存过则维持默认 5s。
        if let ms = d.object(forKey: EmbedKey.refreshIntervalMs) as? Int {
            intervalSeconds = max(0, ms / 1000)
        }
    }

    /// 旧版遗留 UserDefaults 的一次性清理 / 键迁移（启动即跑，幂等）。
    private static func migrateLegacyDefaults(_ d: UserDefaults, chips: inout Set<String>) {
        // v1.4 改纯反应式后零引用的宽度记忆：按 app 分桶的容量边界（mb.ctxBounds）与
        // v1.3 的安全宽度（mb.maxSafeWidth / mb.squeezeWidth）——陈旧的窄上限会错误截断新内容
        for legacy in ["mb.ctxBounds", "mb.maxSafeWidth", "mb.squeezeWidth"] { d.removeObject(forKey: legacy) }
        // Codex 周窗口标签 W → 7D（W 让位给「本周用量」），码片 key 跟着变，别丢勾选
        if chips.remove("codex.quota.W") != nil {
            chips.insert("codex.quota.7D")
            d.set(Array(chips).sorted(), forKey: MBKey.appChips)
        }
        // v2.1.0：Antigravity 的键从自起的 antigravity 改成库里的 app_type agy，额度从「家族」改成「桶」
        let migrated = MenuBarChipMigration.migrateAntigravity(chips)
        if migrated != chips {
            chips = migrated
            d.set(Array(chips).sorted(), forKey: MBKey.appChips)
        }
    }

    /// embed 面板刷新选择器写穿过来的间隔（ms），0 = 关闭自动刷新。
    /// 与面板用同一个值 → 菜单栏 D/W/M、额度码片与面板数字同节奏更新。
    func applyEmbedRefreshInterval(ms: Int) {
        let secs = max(0, ms / 1000)
        if intervalSeconds != secs { intervalSeconds = secs }
    }

    /// 0 = 面板关闭自动刷新（菜单栏仍按 menuBarFallbackSeconds 兜底节奏更新）。
    @Published var intervalSeconds: Int = 5 { didSet { restartTimer() } }

    /// 面板选 off 时菜单栏的兜底节奏：面板可以不刷，常驻的菜单栏数字/额度不能永远冻结。
    static let menuBarFallbackSeconds = 60

    /// GitHub Releases 新版本检查（菜单栏提示行 / 主窗徽标共用，子视图直接观察它）。
    let updater = UpdateChecker()

    private var timer: AnyCancellable?
    private let store: UsageStore
    private var started = false
    private var isReloading = false
    private var pendingReload = false

    func start() {
        guard !started else { return }
        started = true
        reload()
        restartTimer()
        if mbAnyQuotaOn { refreshQuotaNow() }   // 启动时若已开启额度码片，立即取一次
        if mbAppChips.hasQuotaChip(.agy) { refreshAntigravityNow(interactive: false) }
        updater.start()
        // 状态项可见性巡检：真被挤掉后 2s 内按实测空位一步压回；全屏/锁屏等遮蔽不动宽度
        observeMenuBarConcealment()
        visTimer = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.checkStatusItemVisibility() }
        // 屏幕变化：可用空间真的变了，解除上限重新按全宽评估（有空间就别截断）。
        let clearCap: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.resetWidthCap() }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { _ in clearCap() }
        // 前台 app 变化：菜单栏可用空间可能被让出来了，值得重新争取（只抬天花板，理由见 raiseCeiling）。
        let raiseCeiling: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.widthGovernor.raiseCeiling() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { _ in raiseCeiling() }
    }

    /// 立即强制取一次官方额度（不受 5 分钟间隔限制；电脑睡着时仍只给上次的数），用于用户在菜单栏勾选「额度」码片时的即时反馈。
    func refreshQuotaNow() {
        Task { [weak self] in
            let read = await QuotaService.forceRead()
            self?.applyClaudeQuota(read)
        }
    }

    func applyClaudeQuota(_ read: QuotaRead) {
        quota[.claude] = read.tiers.map(QuotaReading.init)
        claudePlanLabel = read.tiers.lazy.compactMap(\.planLabel).first
        claudeQuotaProblem = read.problem
    }

    /// 取 Antigravity 官方额度（跑 agy 的 `/usage`，结果在 AntigravityQuota 里短时复用）。`interactive`：用户展开设置分组、
    /// 勾选码片时为 true（结果只复用 20 秒）；菜单栏定时刷新为 false（复用 5 分钟）。拿到 nil（睡着、超时）时保留上次的数。
    private var antigravityFetching = false
    func refreshAntigravityNow(interactive: Bool) {
        guard !antigravityFetching else { return }
        antigravityFetching = true
        Task { [weak self] in
            let tiers = await AntigravityQuota.shared.latest(interactive: interactive)
            await MainActor.run {
                guard let self else { return }
                if let tiers { self.quota[.agy] = tiers.map(QuotaReading.init) }
                self.antigravityFetching = false
            }
        }
    }

    private func restartTimer() {
        timer?.cancel()
        // 面板选 off 时不再停摆，降到兜底节奏——菜单栏数字/额度码片继续呼吸
        let period = intervalSeconds > 0 ? intervalSeconds : Self.menuBarFallbackSeconds
        timer = Timer.publish(every: Double(period), on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.reload() }
    }

    /// 一次后台 reload 的产出（值类型，跨线程安全）。
    private struct ReloadOutput: Sendable {
        var data: MenuBarDataLoader.Output?
        var codexWindows: [QuotaReading] = []
        var errorText: String?
    }

    func reload() {
        // 全部 SQL + 会话 JSONL 扫描下放后台：冷启动的 overlay 全量扫可达秒级，
        // 不能卡主线程。在途时只记一笔待办、完成后立即补一轮——刷新不会被吞。
        if isReloading { pendingReload = true; return }
        isReloading = true

        let loader = MenuBarDataLoader(store: store)
        let chips = mbAppChips   // 值拷贝进后台闭包，避免在途中被设置面板改动
        // Codex 窗口列表：勾了码片要用，设置面板展开 Codex 分组也要用（得先有列表才能给出勾选项）。
        // 扫描本身是主线程碰不得的活（~/.codex/sessions 递归枚举 + 尾读），一律在这条后台链上做。
        let wantCodex = chips.hasQuotaChip(.codex) || UserDefaults.standard.bool(forKey: MBKey.groupCodex)

        Task { [weak self] in
            let out = await Task.detached(priority: .userInitiated) { () -> ReloadOutput in
                var o = ReloadOutput()
                do {
                    o.data = try loader.load(chips: chips)
                    // codex.quota.<窗口标签>（如 codex.quota.5H / codex.quota.30D）
                    if wantCodex { o.codexWindows = CodexQuota.latest() }
                } catch {
                    o.errorText = "\(error)"
                }
                return o
            }.value

            guard let self else { return }
            if let err = out.errorText {
                self.error = err
            } else if let data = out.data {
                self.snap = data.snap
                self.mbToday = data.today
                self.mbWeek = data.week
                self.mbMonth = data.month
                self.mbAppSummaries = data.appSummaries
                self.quota[.codex] = out.codexWindows
                self.error = nil
                // Antigravity 跑 agy 的 `/usage`（七八秒），独立 Task 不阻塞 reload；有勾选时才发起，
                // 结果在 AntigravityQuota 里复用 5 分钟，定时刷新不会每轮都起 agy。
                if self.mbAppChips.hasQuotaChip(.agy) {
                    self.refreshAntigravityNow(interactive: false)
                }
                self.reloadWidgetsThrottled()
                // 官方额度：仅当有额度码片开启时才查（默认关 → 不读凭据、不联网）。
                // 走 QuotaCache（查询闸门 + 睡眠闸门 + 失败分类 + 落盘），与 embed 的 get_quota 共享同一份缓存；
                // 瞬时失败保留上次值、确定性失败清空并给出原因，限流(429)后下一个 5 分钟照常再查。独立 Task：网络耗时不阻塞下轮 reload。
                if self.mbAnyQuotaOn {
                    Task { [weak self] in
                        let read = await QuotaService.read()
                        self?.applyClaudeQuota(read)
                    }
                }
            }
            self.isReloading = false
            if self.pendingReload { self.pendingReload = false; self.reload() }
        }
    }

    // WidgetKit 有系统刷新预算，跟着 reload() 每 5s 打一次会被系统直接限流忽略；
    // 桌面小组件自身的时间线是 15 分钟，这里 5 分钟提醒一次绰绰有余。
    private var lastWidgetReload: Date?
    private func reloadWidgetsThrottled() {
        let now = Date()
        if let last = lastWidgetReload, now.timeIntervalSince(last) < 5 * 60 { return }
        lastWidgetReload = now
        WidgetCenter.shared.reloadAllTimelines()
    }
}
