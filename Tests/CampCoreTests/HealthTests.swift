import Foundation
import Testing
@testable import CampCore

@Suite struct SlowQueryLogTests {
    static let mariadb = """
    /opt/camp/sbin/mariadbd, Version: 11.4.4-MariaDB (Source distribution). started with:
    Tcp port: 3306  Unix socket: /Library/Application Support/Camp/tmp/mysql.sock
    Time\t\t    Id Command\tArgument
    # Time: 241209 15:55:23
    # User@Host: root[root] @ localhost []
    # Thread_id: 8  Schema: wordpress  QC_hit: No
    # Query_time: 2.000223  Lock_time: 0.000012  Rows_sent: 1  Rows_examined: 0
    # Rows_affected: 0  Bytes_sent: 63
    SET timestamp=1733759723;
    SELECT SLEEP(2);
    # User@Host: wp[wp] @ localhost [127.0.0.1]
    # Thread_id: 9  Schema:   QC_hit: No
    # Query_time: 1.500000  Lock_time: 0.000100  Rows_sent: 10  Rows_examined: 250000
    use shop;
    SET timestamp=1733759724;
    SELECT *
      FROM orders
     WHERE note LIKE '%x%';
    """

    @Test func parsesMariaDBEntries() {
        let entries = SlowQueryLog.parse(Self.mariadb)
        #expect(entries.count == 2)
        let first = entries[0]
        #expect(first.user == "root@localhost")
        #expect(first.threadId == 8)
        #expect(first.schema == "wordpress")
        #expect(first.queryTime == 2.000223)
        #expect(first.lockTime == 0.000012)
        #expect(first.rowsSent == 1)
        #expect(first.sql == "SELECT SLEEP(2);")
        #expect(first.date == Date(timeIntervalSince1970: 1733759723))

        let second = entries[1]
        #expect(second.user == "wp@localhost")
        #expect(second.schema == "shop")
        #expect(second.rowsExamined == 250000)
        #expect(second.sql == "SELECT *\n  FROM orders\n WHERE note LIKE '%x%';")
        #expect(second.id == 1)
    }

    @Test func skipsPartialEntryAtStart() {
        let text = """
        _examined: 0
        SELECT 1;
        # User@Host: root[root] @ localhost []  Id:    12
        # Query_time: 3.1  Lock_time: 0  Rows_sent: 0  Rows_examined: 0
        SET timestamp=1733759800;
        UPDATE t SET a = 1;
        """
        let entries = SlowQueryLog.parse(text)
        #expect(entries.count == 1)
        #expect(entries.first?.threadId == 12)
        #expect(entries.first?.sql == "UPDATE t SET a = 1;")
    }

    @Test func parsesMySQLStyleTime() {
        let text = """
        # Time: 2024-12-09T15:55:23.123456Z
        # User@Host: root[root] @ localhost []  Id:     5
        # Query_time: 1.2  Lock_time: 0.0 Rows_sent: 0  Rows_examined: 0
        SELECT 2;
        """
        let entry = SlowQueryLog.parse(text).first
        #expect(entry?.date != nil)
        #expect(entry?.sql == "SELECT 2;")
    }

    @Test func myCnfWritesTheSlowLogCampReads() throws {
        let text = try TemplateStore.text("my.cnf.tmpl")
        #expect(text.contains("slow_query_log = 1"))
        #expect(text.contains("slow_query_log_file = \"{{LOGS}}/mariadb-slow.log\""))
        #expect(text.contains("long_query_time = \(Int(SlowQueryLog.thresholdSeconds))"))
    }

    @Test func emptyAndHeaderOnly() {
        #expect(SlowQueryLog.parse("").isEmpty)
        #expect(SlowQueryLog.parse("mariadbd, Version: 11 started with:\nTcp port: 0\nTime Id Command Argument\n").isEmpty)
    }

    @Test func tailStartsAtLineBoundary() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("camp-tail-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        try "first line\nsecond line\nthird\n".write(to: url, atomically: true, encoding: .utf8)
        #expect(LogFile.tail(of: url, maxBytes: 1000) == "first line\nsecond line\nthird\n")
        #expect(LogFile.tail(of: url, maxBytes: 15) == "third\n")
        #expect(LogFile.stamp(of: url) != nil)
        try LogFile.truncate(url)
        #expect(LogFile.tail(of: url, maxBytes: 1000) == "")
        #expect(LogFile.tail(of: url.appendingPathExtension("missing"), maxBytes: 10) == "")
    }
}

@Suite struct HealthMonitorTests {
    static let start = Date(timeIntervalSince1970: 1_000_000)

    static func history(cpu: [Double], memoryMB: UInt64 = 100, service: CampService = .mariadb) -> HealthHistory {
        var history = HealthHistory(capacity: 10)
        for (index, value) in cpu.enumerated() {
            history.record(
                [service: ServiceMetrics(cpuPercent: value, memoryBytes: memoryMB * 1_048_576)],
                at: start.addingTimeInterval(Double(index) * 2)
            )
        }
        return history
    }

    @Test func historyKeepsCapacityAndDropsStopped() {
        var history = Self.history(cpu: Array(repeating: 1, count: 15))
        #expect(history.samples(for: .mariadb).count == 10)
        #expect(history.samples(for: .mariadb).first?.date == Self.start.addingTimeInterval(10))
        history.record([:])
        #expect(history.samples(for: .mariadb).isEmpty)
    }

    @Test func sustainedCPURaisesAlert() {
        var thresholds = HealthThresholds.standard
        thresholds.sustainedSamples = 3
        let busy = Self.history(cpu: [10, 90, 95, 100])
        let alerts = HealthMonitor.alerts(history: busy, slowQueries: [], thresholds: thresholds, now: Self.start)
        #expect(alerts.map(\.id) == ["mariadb-cpu"])
        #expect(alerts.first?.message.contains("95%") == true)

        let spike = Self.history(cpu: [90, 10, 95])
        #expect(HealthMonitor.alerts(history: spike, slowQueries: [], thresholds: thresholds, now: Self.start).isEmpty)

        let short = Self.history(cpu: [99, 99])
        #expect(HealthMonitor.alerts(history: short, slowQueries: [], thresholds: thresholds, now: Self.start).isEmpty)
    }

    @Test func memoryRaisesAlert() {
        let history = Self.history(cpu: [1], memoryMB: 2048, service: .apache)
        let alerts = HealthMonitor.alerts(history: history, slowQueries: [], thresholds: .standard, now: Self.start)
        #expect(alerts.map(\.id) == ["apache-memory"])
    }

    @Test func slowQueriesWithinWindowRaiseAlert() {
        let now = Self.start
        var thresholds = HealthThresholds.standard
        thresholds.slowQueries = 2
        let recent = [
            SlowQuery(date: now.addingTimeInterval(-30), queryTime: 1.5, sql: "a"),
            SlowQuery(date: now.addingTimeInterval(-10), queryTime: 4.25, sql: "b"),
        ]
        let old = [SlowQuery(date: now.addingTimeInterval(-3600), queryTime: 9, sql: "c")]
        let alerts = HealthMonitor.alerts(history: HealthHistory(), slowQueries: recent + old, thresholds: thresholds, now: now)
        #expect(alerts.map(\.id) == ["mariadb-slowQueries"])
        #expect(alerts.first?.message.contains("2 slow queries") == true)
        #expect(alerts.first?.message.contains("4.2") == true || alerts.first?.message.contains("4.3") == true)
        #expect(HealthMonitor.alerts(history: HealthHistory(), slowQueries: old, thresholds: thresholds, now: now).isEmpty)
    }

    @Test func newAlertsOnlyOncePerEpisode() {
        let cpu = HealthAlert(service: .apache, kind: .cpu, message: "a")
        let memory = HealthAlert(service: .apache, kind: .memory, message: "b")
        #expect(HealthMonitor.newAlerts([cpu], since: []).map(\.id) == ["apache-cpu"])
        #expect(HealthMonitor.newAlerts([cpu, memory], since: [cpu]).map(\.id) == ["apache-memory"])
        #expect(HealthMonitor.newAlerts([cpu], since: [cpu, memory]).isEmpty)
    }

    @Test func thresholdsRoundTrip() throws {
        let defaults = try #require(UserDefaults(suiteName: "camp-tests-\(UUID().uuidString)"))
        #expect(HealthThresholds.load(from: defaults) == .standard)
        #expect(!HealthThresholds.standard.notify)
        var custom = HealthThresholds.standard
        custom.cpuPercent = 150
        custom.notify = true
        custom.save(to: defaults)
        #expect(HealthThresholds.load(from: defaults) == custom)
    }
}
