import XCTest
import SQLite3

/// cc-switch v4.0.40（#9820）起每次开库都把库切成 WAL。它正常退出后 `-wal` / `-shm` 两个旁文件被删掉，
/// 系统自带的 SQLite 用只读连接（mode=ro）去读，第一条语句就报 SQLITE_CANTOPEN——CC Usage 整块读不到库。
/// 这组用例钉住：关着的 WAL 库要能读、读出来与普通库逐项相同、不替它建旁文件；cc-switch 开着时
/// （WAL 里有还没 checkpoint 的行）要读得到那些行。
final class WALReadOnlyTests: XCTestCase {
    private var paths: [String] = []
    private let cal = Fixture.cal

    override func tearDownWithError() throws {
        for p in paths {
            for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: p + suffix) }
        }
        Fixture.cleanTempDirs()
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// 一份覆盖各条读路径的数据：多应用明细、整日 rollup、未定价要靠内置表补价的行、供应商名。
    private func makeSampleDB(_ name: String) throws -> String {
        let path = try Fixture.makeDB(name)
        paths.append(path)
        try Fixture.exec(path, "INSERT INTO providers(id, name, app_type) VALUES('prov-a','Provider A','claude');")
        try Fixture.insertLog(path, id: "w1", input: 1_000, output: 200, cacheRead: 3_000, cacheCreation: 400,
                              cost: 0.5, createdAt: Fixture.ts(2026, 6, 10, 9), providerId: "prov-a")
        // 成本为 0、模型在内置表里：查询现场按内置价补算（要靠 openRO 里建的 TEMP 兜底表）
        try Fixture.insertLog(path, id: "w2", input: 2_000, output: 300, createdAt: Fixture.ts(2026, 6, 10, 10))
        try Fixture.insertLog(path, id: "w3", app: "codex", model: "gpt-5.6-sol", input: 5_000, output: 100,
                              cacheRead: 4_000, cost: 0.2, createdAt: Fixture.ts(2026, 6, 11, 8),
                              providerId: "_codex_session", semantics: 0)
        try Fixture.insertRollup(path, date: "2026-06-01", requests: 3, input: 900, output: 90, cacheRead: 700,
                                 cost: 0.3, providerId: "prov-a")
        return path
    }

    /// 复制一份，切成 WAL 再关掉：和 cc-switch v4.0.40 正常退出后的样子一样（只剩主文件）。
    private func closedWALCopy(of path: String) throws -> String {
        let wal = (NSTemporaryDirectory() as NSString).appendingPathComponent("ccusage-test-wal-\(UUID().uuidString).db")
        paths.append(wal)
        try FileManager.default.copyItem(atPath: path, toPath: wal)
        try Fixture.exec(wal, "PRAGMA journal_mode=WAL;")
        XCTAssertFalse(exists(wal + "-wal"), "前提：最后一个连接关闭时 WAL 已 checkpoint 并删除")
        XCTAssertFalse(exists(wal + "-shm"))
        return wal
    }

    /// 各条读路径的结果拼成一个字符串（走发版的桥接负载），两份库逐项比。
    private func readEverything(_ path: String) throws -> String {
        let store = try Fixture.store(path)
        let all = LogQueryFilter()
        let out: [String: Any] = [
            "summary": BridgePayload.summary(try store.rangeSummary(UsageFilter(), calendar: cal)),
            "snapshot": BridgePayload.summary(try store.snapshot(filter: UsageFilter(start: Fixture.ts(2026, 6, 1),
                                                                                     end: Fixture.ts(2026, 6, 20)),
                                                                  now: Date(timeIntervalSince1970: TimeInterval(Fixture.ts(2026, 6, 20))),
                                                                  calendar: cal).today),
            "providers": try store.providerStats(all, calendar: cal).map(BridgePayload.providerStat),
            "models": try store.modelStats(all, calendar: cal).map(BridgePayload.modelStat),
            "logs": try store.requestLogs(all, page: 0, pageSize: 50).rows.map(BridgePayload.requestLog),
            "detail": try store.requestDetail("w2").map { BridgePayload.requestLog($0) as Any } ?? NSNull(),
            "firstDate": try store.firstUsageDate(UsageFilter(), calendar: cal).map { $0 as Any } ?? NSNull(),
        ]
        let data = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// 杀「不做回退」：cc-switch 关着时（WAL、没有旁文件）每条读路径都要读得到，且与普通库逐项相同
    /// （含内置兜底价补出来的成本），读完也不在 cc-switch 的目录里留下旁文件。
    func testClosedWALDatabaseReadsLikeTheSameDataInRollbackMode() throws {
        let plain = try makeSampleDB("wal-plain")
        let wal = try closedWALCopy(of: plain)
        let expected = try readEverything(plain)
        XCTAssertTrue(expected.contains("\"totalRequests\":6"), "夹具自检：3 条明细 + rollup 3 次")
        XCTAssertEqual(try readEverything(wal), expected)
        XCTAssertFalse(exists(wal + "-wal"), "只读：不替 cc-switch 建旁文件")
        XCTAssertFalse(exists(wal + "-shm"))
    }

    /// 杀「总用 immutable」：cc-switch 开着时新写的行还在 WAL 里没 checkpoint，immutable 会无视它们。
    func testRowsStillInTheWALOfARunningWriterAreVisible() throws {
        let path = try closedWALCopy(of: try makeSampleDB("wal-writer"))
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &writer, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, """
            PRAGMA wal_autocheckpoint=0;
            INSERT INTO proxy_request_logs(request_id, input_tokens, created_at) VALUES('in-wal', 7, \(Fixture.ts(2026, 6, 12)));
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(exists(path + "-wal"), "前提：writer 开着，新行留在 WAL 里")

        let store = try Fixture.store(path)
        XCTAssertEqual(try store.rangeSummary(UsageFilter(), calendar: cal).requests, 7)
        XCTAssertNotNil(try store.requestDetail("in-wal"))
    }

    /// 库文件不存在：照旧报打开错误（回退只针对「WAL、没有 -wal」这一种情况）。
    func testMissingDatabaseStillFailsToOpen() throws {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("ccusage-test-missing-\(UUID().uuidString).db")
        paths.append(path)
        let store = try Fixture.store(path)
        XCTAssertThrowsError(try store.rangeSummary(UsageFilter(), calendar: cal)) { error in
            guard case UsageStoreError.open = error else { return XCTFail("应是打开错误，实际 \(error)") }
        }
        XCTAssertFalse(exists(path), "只读打开不该建出库文件")
    }

    /// 判断规则的真值表：只有「打不开」（主码 CANTOPEN，扩展码也算）且没有 -wal 才重开。
    /// 杀「不比主码 / 不认扩展码 / 不看 -wal / 别的错误也重开」。
    func testReopenRuleTruthTable() {
        XCTAssertTrue(UsageStore.shouldReopenImmutable(probe: SQLITE_CANTOPEN, walExists: false))
        XCTAssertTrue(UsageStore.shouldReopenImmutable(probe: SQLITE_CANTOPEN | (1 << 8), walExists: false),
                      "扩展码 SQLITE_CANTOPEN_NOTEMPDIR")
        XCTAssertFalse(UsageStore.shouldReopenImmutable(probe: SQLITE_CANTOPEN, walExists: true))
        for rc in [SQLITE_OK, SQLITE_BUSY, SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_IOERR, SQLITE_READONLY] {
            XCTAssertFalse(UsageStore.shouldReopenImmutable(probe: rc, walExists: false), "rc=\(rc)")
        }
    }

    /// 杀「看错文件 / 不看 -wal」：问的必须是 `<库>-wal`；同一份关着的 WAL 库，只要判断为 -wal 在，
    /// 就不改 immutable——连接照常返回，查询如实报 CANTOPEN。
    func testWALSideFilePresenceBlocksImmutableReopen() throws {
        let path = try closedWALCopy(of: try makeSampleDB("wal-sidefile"))
        func count(walExists: Bool) throws -> Int32 {
            let db = try UsageStore.openReadOnly(path, walExists: { asked in
                XCTAssertEqual(asked, path + "-wal")
                return walExists
            })
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let rc = sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM proxy_request_logs", -1, &stmt, nil)
            guard rc == SQLITE_OK else { return -(rc & 0xFF) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return sqlite3_column_int(stmt, 0)
        }
        XCTAssertEqual(try count(walExists: false), 3)
        XCTAssertEqual(try count(walExists: true), -SQLITE_CANTOPEN)
    }
}
