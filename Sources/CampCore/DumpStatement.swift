import Foundation

/// A statement in a dump that picks or changes a whole database.
package enum DumpStatement: Equatable {
    case createDatabase(String?)
    case dropDatabase(String?)
    case use(String?)

    package var databaseName: String? {
        switch self {
        case .createDatabase(let name), .dropDatabase(let name), .use(let name):
            return name
        }
    }

    /// Recognises the database statements that mysqldump, mariadb-dump and
    /// phpMyAdmin write, one per line:
    ///
    ///     CREATE DATABASE IF NOT EXISTS `shop` DEFAULT CHARACTER SET utf8mb4;
    ///     CREATE DATABASE /*!32312 IF NOT EXISTS*/ `shop` /*!40100 ... */;
    ///     /*!40000 DROP DATABASE IF EXISTS `shop`*/;
    ///     USE `shop`;
    ///
    /// Returns nil for every other line.
    package static func classify(_ line: String) -> DumpStatement? {
        var rest = Substring(line).drop { $0 == "\u{FEFF}" || $0.isWhitespace }
        // mysqldump wraps some statements in a version comment.
        if rest.hasPrefix("/*!") {
            rest = rest.dropFirst(3).drop(while: \.isNumber).drop(while: \.isWhitespace)
        }
        if consume("USE", from: &rest) {
            return .use(identifier(in: rest))
        }
        if consume("CREATE", from: &rest) {
            guard consume("DATABASE", from: &rest) || consume("SCHEMA", from: &rest) else { return nil }
            skipCondition(&rest)
            return .createDatabase(identifier(in: rest))
        }
        if consume("DROP", from: &rest) {
            guard consume("DATABASE", from: &rest) || consume("SCHEMA", from: &rest) else { return nil }
            skipCondition(&rest)
            return .dropDatabase(identifier(in: rest))
        }
        return nil
    }

    /// True when the line ends a statement (its last non-space character is `;`).
    package static func endsStatement(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(";")
    }

    /// Consumes `word` (any case) when it is a whole word at the start of
    /// `text`, plus the spaces after it.
    private static func consume(_ word: String, from text: inout Substring) -> Bool {
        guard text.count >= word.count,
              text.prefix(word.count).uppercased() == word else { return false }
        let after = text.dropFirst(word.count)
        if let next = after.first, next.isLetter || next.isNumber || next == "_" || next == "$" {
            return false
        }
        text = after.drop(while: \.isWhitespace)
        return true
    }

    /// Skips `IF [NOT] EXISTS`, bare or inside a `/*!32312 ... */` comment.
    private static func skipCondition(_ text: inout Substring) {
        if text.hasPrefix("/*"), let end = text.range(of: "*/") {
            let comment = text[text.startIndex..<end.lowerBound].uppercased()
            if comment.contains("EXISTS") {
                text = text[end.upperBound...].drop(while: \.isWhitespace)
            }
        }
        var copy = text
        if consume("IF", from: &copy) {
            _ = consume("NOT", from: &copy)
            if consume("EXISTS", from: &copy) {
                text = copy
            }
        }
    }

    /// The database name at the start of `text`: `quoted` or bare.
    private static func identifier(in text: Substring) -> String? {
        if text.first == "`" {
            var name = ""
            var index = text.index(after: text.startIndex)
            while index < text.endIndex {
                let character = text[index]
                if character == "`" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "`" {
                        name.append("`")
                        index = text.index(after: next)
                        continue
                    }
                    return name.isEmpty ? nil : name
                }
                name.append(character)
                index = text.index(after: index)
            }
            return nil
        }
        let name = text.prefix { !$0.isWhitespace && $0 != ";" && $0 != "/" && $0 != "*" }
        return name.isEmpty ? nil : String(name)
    }
}

package enum DumpFilterError: LocalizedError, Equatable {
    case multipleDatabases([String])

    package var errorDescription: String? {
        switch self {
        case .multipleDatabases(let names):
            return "This file holds more than one database (\(names.joined(separator: ", "))), so it cannot go into a single one. "
                + "Import it with “Use the databases named in the file” instead."
        }
    }
}

/// Passes a dump through line by line, optionally blanking out the lines that
/// create, drop or switch databases so everything lands in the database the
/// client was started with. Blanked lines keep their newline, so line numbers
/// in MariaDB's error messages still match the file.
///
/// Lines can be many megabytes long (extended INSERTs); only the first few
/// kilobytes of each line are held back to classify it, the rest streams
/// straight through.
package struct DumpStatementFilter {
    /// Bytes of a line looked at to classify it.
    package static let classifyLimit = 4096

    private enum LineState {
        case start
        case passing
        case dropping
    }

    package let stripDatabaseStatements: Bool
    /// Every database the dump named so far, in order.
    package private(set) var databases: [String] = []

    private var state = LineState.start
    private var lineStart = Data()
    private var atFileStart = true
    /// Inside a dropped statement that spans several lines.
    private var droppingStatement = false

    package init(stripDatabaseStatements: Bool) {
        self.stripDatabaseStatements = stripDatabaseStatements
    }

    package mutating func process(_ chunk: Data) throws -> Data {
        var output = Data()
        output.reserveCapacity(chunk.count + 64)
        var index = chunk.startIndex
        while index < chunk.endIndex {
            let newline = chunk[index...].firstIndex(of: 0x0A)
            let end = newline ?? chunk.endIndex
            let piece = chunk[index..<end]
            switch state {
            case .passing:
                output.append(piece)
            case .dropping:
                break
            case .start:
                lineStart.append(piece)
                if newline != nil || lineStart.count >= Self.classifyLimit {
                    try decide(lineComplete: newline != nil, into: &output)
                }
            }
            if let newline {
                output.append(0x0A)
                state = .start
                index = chunk.index(after: newline)
            } else {
                index = end
            }
        }
        return output
    }

    /// Flushes a last line that has no newline.
    package mutating func finish() throws -> Data {
        var output = Data()
        if state == .start && !lineStart.isEmpty {
            try decide(lineComplete: true, into: &output)
        }
        state = .start
        return output
    }

    private mutating func decide(lineComplete: Bool, into output: inout Data) throws {
        var bytes = lineStart
        lineStart = Data()
        if atFileStart {
            atFileStart = false
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
                bytes.removeFirst(3)
            }
        }
        let text = String(decoding: bytes, as: UTF8.self)

        if droppingStatement {
            if lineComplete {
                if DumpStatement.endsStatement(text) { droppingStatement = false }
                state = .dropping
            } else {
                // Not a database statement after all; never drop data.
                droppingStatement = false
                pass(bytes, into: &output)
            }
            return
        }

        guard let statement = DumpStatement.classify(text) else {
            pass(bytes, into: &output)
            return
        }
        try record(statement)
        if stripDatabaseStatements {
            state = .dropping
            if lineComplete && !DumpStatement.endsStatement(text) {
                droppingStatement = true
            }
        } else {
            pass(bytes, into: &output)
        }
    }

    private mutating func pass(_ bytes: Data, into output: inout Data) {
        output.append(bytes)
        state = .passing
    }

    private mutating func record(_ statement: DumpStatement) throws {
        guard let name = statement.databaseName else { return }
        guard !databases.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { return }
        databases.append(name)
        if stripDatabaseStatements && databases.count > 1 {
            throw DumpFilterError.multipleDatabases(databases)
        }
    }
}
