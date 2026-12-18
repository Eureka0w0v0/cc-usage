import AppKit
import os

/// 把系统和屏幕的睡眠 / 唤醒通知接到额度查询的闸门（WakeGate）上。只接线，规则在 Sources/Shared/Quota/WakeGate.swift。
enum WakeMonitor {
    private static let log = Logger(subsystem: "com.ganxing.ccusage", category: "quota")

    /// 在组装处调一次。观察者跟应用同生命周期，不移除。闸门在暂停 / 放行之间切换时记一条 notice（落盘，事后能查）。
    static func start(_ gate: WakeGate) {
        let center = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, WakeEvent)] = [
            (NSWorkspace.willSleepNotification, .systemWillSleep),
            (NSWorkspace.didWakeNotification, .systemDidWake),
            (NSWorkspace.screensDidSleepNotification, .screensDidSleep),
            (NSWorkspace.screensDidWakeNotification, .screensDidWake),
        ]
        for (name, event) in events {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                let change = gate.apply(event)
                guard change.wasAwake != change.isAwake else { return }
                let what = change.isAwake ? "电脑醒了，恢复额度查询" : "电脑睡眠或屏幕关了，暂停额度查询和令牌刷新"
                log.notice("\(what, privacy: .public)（\(String(describing: event), privacy: .public)）")
            }
        }
    }
}
