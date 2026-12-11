import Foundation

/// One PHP request, as Camp's auto_prepend script records it.
package struct InspectedRequest: Codable, Equatable, Identifiable {
    package var id: String
    package var start: Double
    package var end: Double
    package var method: String
    package var uri: String
    package var host: String?
    package var status: Int
    package var script: String?
    package var remote: String?
    package var pid: Int?
    package var memoryPeak: Int?
    package var requestHeaders: [String: String]
    package var responseHeaders: [String]
    package var error: String?
    /// Filled in from MariaDB's general log, not from the request log.
    package var queries: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, start, end, method, uri, host, status, script, remote, pid, error
        case memoryPeak = "memory_peak"
        case requestHeaders = "request_headers"
        case responseHeaders = "response_headers"
    }

    package init(
        id: String,
        start: Double,
        end: Double,
        method: String = "GET",
        uri: String = "/",
        host: String? = nil,
        status: Int = 200,
        script: String? = nil,
        remote: String? = nil,
        pid: Int? = nil,
        memoryPeak: Int? = nil,
        requestHeaders: [String: String] = [:],
        responseHeaders: [String] = [],
        error: String? = nil,
        queries: [String] = []
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.method = method
        self.uri = uri
        self.host = host
        self.status = status
        self.script = script
        self.remote = remote
        self.pid = pid
        self.memoryPeak = memoryPeak
        self.requestHeaders = requestHeaders
        self.responseHeaders = responseHeaders
        self.error = error
        self.queries = queries
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? "GET"
        uri = try c.decodeIfPresent(String.self, forKey: .uri) ?? "/"
        host = try c.decodeIfPresent(String.self, forKey: .host)
        status = try c.decodeIfPresent(Int.self, forKey: .status) ?? 200
        script = try c.decodeIfPresent(String.self, forKey: .script)
        remote = try c.decodeIfPresent(String.self, forKey: .remote)
        pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        memoryPeak = try c.decodeIfPresent(Int.self, forKey: .memoryPeak)
        // PHP encodes an empty array as [] rather than {}.
        requestHeaders = (try? c.decodeIfPresent([String: String].self, forKey: .requestHeaders)) ?? [:]
        responseHeaders = (try? c.decodeIfPresent([String].self, forKey: .responseHeaders)) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    package var startDate: Date { Date(timeIntervalSince1970: start) }
    package var durationMs: Double { max(0, end - start) * 1000 }

    package var formattedDuration: String {
        durationMs >= 1000 ? String(format: "%.2f s", durationMs / 1000) : String(format: "%.0f ms", durationMs)
    }

    package var path: String {
        uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? uri
    }
}

/// One line of MariaDB's general query log.
package struct GeneralLogEvent: Equatable {
    package var date: Date?
    package var thread: Int
    package var command: String
    package var argument: String
}

/// Records PHP requests and the SQL they ran, when the person turns it on.
///
/// Apache's PHP module loads `camp-inspector.php` before every script
/// (auto_prepend_file). Its shutdown function appends a JSON line with the
/// request's timing and headers. MariaDB's general log records every
/// statement with its connection id; a connection that opened while a
/// request was running is attributed to that request.
package enum RequestInspector {
    package static var marker: URL { StackLayout.conf.appendingPathComponent(".request-inspector") }
    package static var script: URL { StackLayout.conf.appendingPathComponent("camp-inspector.php") }
    package static var requestLog: URL { StackLayout.logs.appendingPathComponent("camp-requests.log") }
    package static var generalLog: URL { StackLayout.logs.appendingPathComponent("mariadb-general.log") }

    /// MariaDB never rotates the general log, so Camp empties it past this size.
    package static let generalLogLimit: UInt64 = 64 * 1024 * 1024

    package static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: marker.path)
    }

    /// Turns recording on or off. Takes effect once Camp rewrites config and
    /// Apache and MariaDB restart.
    package static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try FileManager.default.createDirectory(at: StackLayout.conf, withIntermediateDirectories: true)
            try Data().write(to: marker)
        } else if FileManager.default.fileExists(atPath: marker.path) {
            try FileManager.default.removeItem(at: marker)
        }
    }

    // MARK: Config

    /// The php.ini line that loads the recorder, or nothing when it is off.
    package static func phpIniLine(enabled: Bool) -> String {
        enabled ? "auto_prepend_file = \"\(script.path)\"" : ""
    }

    /// The my.cnf lines that turn on the general log, or nothing when it is off.
    package static func myCnfLines(enabled: Bool) -> String {
        enabled ? "general_log = 1\ngeneral_log_file = \"\(generalLog.path)\"" : ""
    }

    package static func renderScript() throws -> String {
        try TemplateStore.render("camp-inspector.php.tmpl", [
            "LOG": ProjectManager.phpSingleQuoted(requestLog.path),
            "SKIP": ProjectManager.phpSingleQuoted(StackLayout.sharedPhpMyAdmin.path),
        ])
    }

    // MARK: Reading

    /// Recent requests, newest first, with their queries attached.
    package static func load(maxRequests: Int = 500) -> [InspectedRequest] {
        trimGeneralLogIfNeeded()
        let requests = parseRequests(LogFile.tail(of: requestLog, maxBytes: 4 * 1024 * 1024))
        let events = parseGeneralLog(LogFile.tail(of: generalLog, maxBytes: 8 * 1024 * 1024))
        let attached = attachQueries(to: Array(requests.suffix(maxRequests)), events: events)
        return attached.sorted { $0.start > $1.start }
    }

    package static func clear() throws {
        try LogFile.truncate(requestLog)
        try LogFile.truncate(generalLog)
    }

    static func trimGeneralLogIfNeeded() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: generalLog.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              size > generalLogLimit else { return }
        try? LogFile.truncate(generalLog)
    }

    package static func parseRequests(_ text: String) -> [InspectedRequest] {
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { line in
            try? decoder.decode(InspectedRequest.self, from: Data(line.utf8))
        }
    }

    static let commands: Set<String> = [
        "Connect", "Query", "Quit", "Init DB", "Prepare", "Execute", "Close stmt", "Reset stmt",
        "Field List", "Statistics", "Ping", "Change user", "Long Data", "Fetch", "Refresh",
        "Shutdown", "Kill", "Debug", "Sleep", "Set option", "Processlist", "Connect Out",
        "Binlog Dump", "Daemon", "Time", "Delayed insert", "Table Dump", "Register Slave",
    ]

    /// Parses MariaDB's general log file. The time is only written when it
    /// changes, and a statement can run over several lines.
    package static func parseGeneralLog(_ text: String, timeZone: TimeZone = .current) -> [GeneralLogEvent] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyMMdd H:mm:ss"

        var events: [GeneralLogEvent] = []
        var currentDate: Date?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("Time\t") || line.hasPrefix("Time ") || line.hasPrefix("Tcp port:")
                || (line.contains(", Version: ") && line.hasSuffix("started with:")) {
                continue
            }
            if let parsed = parseEventLine(line, formatter: formatter) {
                if let date = parsed.date { currentDate = date }
                events.append(GeneralLogEvent(
                    date: parsed.date ?? currentDate,
                    thread: parsed.thread,
                    command: parsed.command,
                    argument: parsed.argument
                ))
            } else if !events.isEmpty, !line.isEmpty {
                events[events.count - 1].argument += "\n" + line
            }
        }
        return events
    }

    private static func parseEventLine(_ line: String, formatter: DateFormatter) -> (date: Date?, thread: Int, command: String, argument: String)? {
        // "241209 15:55:23\t     8 Connect\troot@localhost on wp using Socket"
        // "\t\t     8 Query\tSELECT 1"
        let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return nil }
        let stamp = parts[0].trimmingCharacters(in: .whitespaces)
        var date: Date?
        var rest: String
        if stamp.isEmpty {
            // Lines without a time start with two tabs.
            rest = String(line.drop(while: { $0 == "\t" }))
        } else {
            let normalized = stamp.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            guard let parsed = formatter.date(from: normalized) else { return nil }
            date = parsed
            rest = parts.dropFirst().joined(separator: "\t")
        }
        // rest: "     8 Query\tSELECT 1"
        let trimmed = rest.drop(while: { $0 == " " })
        let digits = trimmed.prefix(while: { $0.isNumber })
        guard !digits.isEmpty, let thread = Int(digits) else { return nil }
        let afterThread = trimmed.dropFirst(digits.count)
        guard afterThread.first == " " else { return nil }
        let body = afterThread.drop(while: { $0 == " " })
        let commandPart: Substring
        let argument: String
        if let tab = body.firstIndex(of: "\t") {
            commandPart = body[..<tab]
            argument = String(body[body.index(after: tab)...])
        } else {
            commandPart = body
            argument = ""
        }
        let command = commandPart.trimmingCharacters(in: .whitespaces)
        guard commands.contains(command) else { return nil }
        return (date, thread, command, argument)
    }

    /// Attributes each connection that opened while a request was running to
    /// that request, then gives the request that connection's statements. The
    /// log only has whole seconds, so when requests overlap the one that
    /// started last wins.
    package static func attachQueries(to requests: [InspectedRequest], events: [GeneralLogEvent]) -> [InspectedRequest] {
        var connectTimes: [Int: Date] = [:]
        var statements: [Int: [String]] = [:]
        for event in events {
            switch event.command {
            case "Connect":
                // Thread ids are reused after a restart; a new Connect starts over.
                if let date = event.date { connectTimes[event.thread] = date }
                statements[event.thread] = []
            case "Query", "Execute":
                let sql = event.argument.trimmingCharacters(in: .whitespacesAndNewlines)
                if !sql.isEmpty { statements[event.thread, default: []].append(sql) }
            default:
                break
            }
        }

        var result = requests.map { request -> InspectedRequest in
            var copy = request
            copy.queries = []
            return copy
        }
        let order = result.indices.sorted { result[$0].start > result[$1].start }
        for (thread, connected) in connectTimes.sorted(by: { $0.key < $1.key }) {
            let second = connected.timeIntervalSince1970.rounded(.down)
            guard let index = order.first(where: {
                result[$0].start.rounded(.down) <= second && second <= result[$0].end.rounded(.down)
            }) else { continue }
            result[index].queries.append(contentsOf: statements[thread] ?? [])
        }
        return result
    }
}
