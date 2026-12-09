import Foundation
import Testing
@testable import CampCore

@Suite struct RequestInspectorTests {
    static let utc = TimeZone(identifier: "UTC")!

    @Test func decodesRequestLines() {
        let text = """
        {"id":"a1","start":1733759723.25,"end":1733759723.5,"method":"POST","uri":"/wp-login.php?x=1","host":"127.0.0.1:8080","status":302,"pid":501,"memory_peak":2097152,"request_headers":{"Host":"127.0.0.1:8080","Authorization":"(hidden by Camp)"},"response_headers":["Location: /wp-admin/"],"error":null}
        not json
        {"id":"b2","start":1733759724,"end":1733759724.001,"request_headers":[],"response_headers":[]}
        """
        let requests = RequestInspector.parseRequests(text)
        #expect(requests.count == 2)
        let first = requests[0]
        #expect(first.method == "POST")
        #expect(first.path == "/wp-login.php")
        #expect(first.status == 302)
        #expect(first.memoryPeak == 2097152)
        #expect(first.requestHeaders["Authorization"] == "(hidden by Camp)")
        #expect(first.responseHeaders == ["Location: /wp-admin/"])
        #expect(first.formattedDuration == "250 ms")
        // PHP writes an empty header array as [], which still decodes.
        #expect(requests[1].requestHeaders.isEmpty)
        #expect(requests[1].method == "GET")
        #expect(requests[1].status == 200)
    }

    static let generalLog = """
    /opt/camp/sbin/mariadbd, Version: 11.8.2-MariaDB (Source distribution). started with:
    Tcp port: 3306  Unix socket: /Library/Application Support/Camp/tmp/mysql.sock
    Time\t\t    Id Command\tArgument
    241209 15:55:23\t     8 Connect\troot@localhost on wordpress using Socket
    \t\t     8 Query\tSET NAMES utf8mb4
    \t\t     8 Query\tSELECT *
      FROM wp_options
     WHERE autoload = 'yes'
    \t\t     9 Connect\troot@localhost on  using Socket
    \t\t     9 Query\tSELECT 1
    \t\t     9 Quit\t
    241209 15:55:24\t     8 Execute\tSELECT * FROM wp_posts WHERE ID = 7
    \t\t     8 Quit\t
    241209  9:01:02\t    10 Connect\troot@localhost on shop using Socket
    \t\t    10 Init DB\tshop
    \t\t    10 Query\tUPDATE carts SET n = 1
    """

    @Test func parsesGeneralLog() {
        let events = RequestInspector.parseGeneralLog(Self.generalLog, timeZone: Self.utc)
        #expect(events.map(\.command) == [
            "Connect", "Query", "Query", "Connect", "Query", "Quit", "Execute", "Quit", "Connect", "Init DB", "Query",
        ])
        #expect(events[0].thread == 8)
        #expect(events[0].date == Date(timeIntervalSince1970: 1733759723))
        #expect(events[1].date == Date(timeIntervalSince1970: 1733759723))
        #expect(events[2].argument == "SELECT *\n  FROM wp_options\n WHERE autoload = 'yes'")
        #expect(events[6].date == Date(timeIntervalSince1970: 1733759724))
        #expect(events[8].thread == 10)
        #expect(events[8].date != nil)
    }

    @Test func attachesQueriesByConnection() {
        let events = RequestInspector.parseGeneralLog(Self.generalLog, timeZone: Self.utc)
        let requests = [
            InspectedRequest(id: "page", start: 1733759723.2, end: 1733759724.4),
            // Started later but overlapping: wins thread 9, which opened at :23
            // while both were running.
            InspectedRequest(id: "ajax", start: 1733759723.6, end: 1733759723.9),
            InspectedRequest(id: "static", start: 1733759800, end: 1733759800.1),
        ]
        let attached = RequestInspector.attachQueries(to: requests, events: events)
        let byId = Dictionary(uniqueKeysWithValues: attached.map { ($0.id, $0) })
        // Thread 8 connected at :23 too, so it also goes to the later "ajax"
        // request; whole-second timestamps cannot tell them apart.
        #expect(byId["ajax"]?.queries.contains("SELECT 1") == true)
        #expect(byId["static"]?.queries.isEmpty == true)
        let total = attached.reduce(0) { $0 + $1.queries.count }
        #expect(total == 4)
    }

    @Test func singleRequestGetsAllItsQueriesInOrder() {
        let events = RequestInspector.parseGeneralLog(Self.generalLog, timeZone: Self.utc)
        let request = InspectedRequest(id: "page", start: 1733759723.2, end: 1733759724.4)
        let attached = RequestInspector.attachQueries(to: [request], events: events)
        #expect(attached[0].queries == [
            "SET NAMES utf8mb4",
            "SELECT *\n  FROM wp_options\n WHERE autoload = 'yes'",
            "SELECT * FROM wp_posts WHERE ID = 7",
            "SELECT 1",
        ])
    }

    @Test func configLinesFollowTheSwitch() {
        #expect(RequestInspector.phpIniLine(enabled: false).isEmpty)
        #expect(RequestInspector.myCnfLines(enabled: false).isEmpty)
        #expect(RequestInspector.phpIniLine(enabled: true).hasPrefix("auto_prepend_file = \""))
        #expect(RequestInspector.phpIniLine(enabled: true).hasSuffix("camp-inspector.php\""))
        let cnf = RequestInspector.myCnfLines(enabled: true)
        #expect(cnf.contains("general_log = 1"))
        #expect(cnf.contains("mariadb-general.log"))
    }

    @Test func templatesHaveInspectorPlaceholders() throws {
        #expect(try TemplateStore.text("php.ini.tmpl").contains("{{AUTO_PREPEND}}"))
        #expect(try TemplateStore.text("my.cnf.tmpl").contains("{{GENERAL_LOG}}"))
        let script = try RequestInspector.renderScript()
        #expect(script.hasPrefix("<?php"))
        #expect(!script.contains("{{"))
        #expect(script.contains("camp-requests.log"))
        #expect(script.contains("register_shutdown_function"))
    }
}
