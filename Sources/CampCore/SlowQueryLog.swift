import Foundation

/// One statement from MariaDB's slow query log.
package struct SlowQuery: Equatable, Identifiable, Sendable {
    package var date: Date?
    package var user: String
    package var threadId: Int?
    package var schema: String?
    package var queryTime: Double
    package var lockTime: Double
    package var rowsSent: Int
    package var rowsExamined: Int
    package var sql: String

    /// Position in the parsed text. Entries have no id of their own.
    package var id: Int = 0

    package init(
        date: Date? = nil,
        user: String = "",
        threadId: Int? = nil,
        schema: String? = nil,
        queryTime: Double = 0,
        lockTime: Double = 0,
        rowsSent: Int = 0,
        rowsExamined: Int = 0,
        sql: String = ""
    ) {
        self.date = date
        self.user = user
        self.threadId = threadId
        self.schema = schema
        self.queryTime = queryTime
        self.lockTime = lockTime
        self.rowsSent = rowsSent
        self.rowsExamined = rowsExamined
        self.sql = sql
    }

    package var formattedDuration: String {
        queryTime >= 10 ? String(format: "%.1f s", queryTime) : String(format: "%.2f s", queryTime)
    }
}

/// Reads the slow query log that my.cnf points MariaDB at.
package enum SlowQueryLog {
    /// Statements slower than this many seconds are logged. Kept in sync with
    /// `long_query_time` in my.cnf.tmpl.
    package static let thresholdSeconds = 1.0

    package static var file: URL { StackLayout.logs.appendingPathComponent("mariadb-slow.log") }

    /// Reads at most `maxBytes` from the end of the log, newest entry last.
    package static func read(maxBytes: Int = 512 * 1024) -> [SlowQuery] {
        parse(LogFile.tail(of: file, maxBytes: maxBytes))
    }

    /// Parses MariaDB's (and MySQL's) slow log format. Text may start in the
    /// middle of an entry, which is skipped.
    package static func parse(_ text: String) -> [SlowQuery] {
        var entries: [SlowQuery] = []
        var current: SlowQuery?
        var sqlLines: [String] = []
        var pendingDate: Date?
        var skipLines = 0

        func finish() {
            guard var entry = current else { return }
            let sql = sqlLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !sql.isEmpty {
                entry.sql = sql
                entry.id = entries.count
                entries.append(entry)
            }
            current = nil
            sqlLines = []
        }

        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if skipLines > 0 {
                skipLines -= 1
                continue
            }
            // A server (re)start writes a three-line banner into the log.
            if line.contains(", Version: ") && line.hasSuffix("started with:") {
                finish()
                skipLines = 2
                continue
            }
            if line.hasPrefix("# Time:") {
                finish()
                pendingDate = parseTimeHeader(String(line.dropFirst("# Time:".count)))
                continue
            }
            if line.hasPrefix("# User@Host:") {
                finish()
                var entry = SlowQuery(date: pendingDate)
                entry.user = parseUser(String(line.dropFirst("# User@Host:".count)))
                if let id = value(after: "Id:", in: line).flatMap({ Int($0) }) {
                    entry.threadId = id
                }
                current = entry
                continue
            }
            guard current != nil else { continue }
            if line.hasPrefix("#") {
                if let id = value(after: "Thread_id:", in: line).flatMap({ Int($0) }) { current?.threadId = id }
                if let schema = value(after: "Schema:", in: line), !schema.isEmpty, !schema.hasSuffix(":") { current?.schema = schema }
                if let v = value(after: "Query_time:", in: line).flatMap({ Double($0) }) { current?.queryTime = v }
                if let v = value(after: "Lock_time:", in: line).flatMap({ Double($0) }) { current?.lockTime = v }
                if let v = value(after: "Rows_sent:", in: line).flatMap({ Int($0) }) { current?.rowsSent = v }
                if let v = value(after: "Rows_examined:", in: line).flatMap({ Int($0) }) { current?.rowsExamined = v }
                continue
            }
            let lower = line.lowercased()
            if sqlLines.isEmpty && lower.hasPrefix("set timestamp=") {
                let digits = line.drop(while: { $0 != "=" }).dropFirst().prefix(while: { $0.isNumber })
                if let seconds = TimeInterval(String(digits)) {
                    current?.date = Date(timeIntervalSince1970: seconds)
                }
                continue
            }
            if sqlLines.isEmpty && lower.hasPrefix("use ") && line.hasSuffix(";") {
                let name = line.dropFirst(4).dropLast().trimmingCharacters(in: CharacterSet(charactersIn: " `"))
                if current?.schema == nil && !name.isEmpty { current?.schema = name }
                continue
            }
            if sqlLines.isEmpty && line.isEmpty { continue }
            sqlLines.append(line)
        }
        finish()
        return entries
    }

    /// The value that follows `key` up to the next whitespace.
    static func value(after key: String, in line: String) -> String? {
        guard let range = line.range(of: key) else { return nil }
        let rest = line[range.upperBound...].drop(while: { $0 == " " })
        return String(rest.prefix(while: { !$0.isWhitespace }))
    }

    /// "root[root] @ localhost []  Id:     8" -> "root@localhost"
    static func parseUser(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let user = trimmed.prefix(while: { $0 != "[" && $0 != " " })
        var host = ""
        if let at = trimmed.range(of: " @ ") {
            host = String(trimmed[at.upperBound...].prefix(while: { $0 != " " && $0 != "[" }))
        }
        return host.isEmpty ? String(user) : "\(user)@\(host)"
    }

    /// MariaDB writes "241209 15:55:23" (local time); MySQL writes ISO 8601.
    static func parseTimeHeader(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMdd H:mm:ss"
        return formatter.date(from: trimmed.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " "))
    }
}

package enum LogFile {
    /// The last `maxBytes` of a file as text. Starts at a line boundary when
    /// the file is longer than that.
    package static func tail(of url: URL, maxBytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return "" }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.readToEnd() else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        if start > 0, let newline = text.firstIndex(of: "\n") {
            return String(text[text.index(after: newline)...])
        }
        return text
    }

    /// Size and modification date, to skip rereading a file that has not changed.
    package static func stamp(of url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(modified)"
    }

    /// Empties a log in place. MariaDB and Apache append to their logs, so
    /// they keep writing at the new end.
    package static func truncate(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
    }
}
