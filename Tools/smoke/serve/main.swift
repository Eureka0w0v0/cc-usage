import Foundation

// 冒烟用的桥接进程：stdin 每行 {"cmd","args"}，stdout 每行 {"result"} 或 {"error"}。数据是冻结库，
// 叠加层目录都指到冻结目录，不读用户环境。额度不走网络和钥匙串，给一份假的。
setlinebuf(stdout)
let frozen = CommandLine.arguments[1]
let session = SessionOverlay(projectsDir: frozen + "/claude/projects", minRefreshInterval: 0, ccSwitchVersion: { "4.0.12" })
let omp = OmpOverlay(sessionsDir: frozen + "/omp/sessions", minRefreshInterval: 0)
let bridge = SmokeBridge(store: UsageStore(path: frozen + "/db/live.db", sources: [session, omp]))

func encode(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) else {
        return #"{"error":"payload is not JSON serializable"}"#
    }
    return String(decoding: data, as: UTF8.self)
}

while let line = readLine() {
    guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
          let cmd = request["cmd"] as? String else {
        print(#"{"error":"bad invoke payload"}"#)
        continue
    }
    if cmd == "get_quota" {
        // 页面时钟钉在冻结时刻，重置时刻按它算。三档正好是三种节奏：5H 时间过了 60%、用了 42%（宽裕）；Week 过了 70%、
        // 用了 78%（偏快）；Fable 过了 70%、用了 95%（极快）。Opus 没有重置时刻，不画节奏线。
        let nowMs = ((request["args"] as? [String: Any])?["nowMs"] as? NSNumber)?.doubleValue
        let now = nowMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        func tier(_ name: String, _ used: Double, resetsInHours: Double?) -> QuotaTier {
            QuotaTier(name: name, utilization: used, resetsAt: resetsInHours.map { now.addingTimeInterval($0 * 3600) },
                      planLabel: "Smoke")
        }
        let tiers = [tier("five_hour", 42, resetsInHours: 2), tier("seven_day", 78, resetsInHours: 50),
                     tier("seven_day_fable", 95, resetsInHours: 50), tier("seven_day_opus", 12, resetsInHours: nil)]
        print(encode(["result": BridgePayload.quota(tiers, queriedAt: now.addingTimeInterval(-60))]))
        continue
    }
    do {
        print(encode(["result": try bridge.run(cmd, request["args"] as? [String: Any] ?? [:])]))
    } catch {
        print(encode(["error": "\(error)"]))
    }
}
