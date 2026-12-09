import Foundation

/// How a dump file is packed.
package enum DumpFormat: String, Equatable {
    case plain
    case gzip
    case zip
    /// Not something Camp can read (a .bz2, .7z, .rar, a binary file...).
    case unsupported

    /// Tells the format from the first bytes of the file, so a renamed file
    /// still imports and a mislabelled one fails with a clear message.
    package static func detect(head: Data) -> DumpFormat {
        let bytes = [UInt8](head.prefix(512))
        if bytes.count >= 2, bytes[0] == 0x1F, bytes[1] == 0x8B { return .gzip }
        if bytes.count >= 4, bytes[0] == 0x50, bytes[1] == 0x4B, bytes[2] == 0x03, bytes[3] == 0x04 { return .zip }
        // Text has no NUL bytes; bzip2, xz, 7z and rar all have them early on.
        if bytes.contains(0) { return .unsupported }
        if bytes.starts(with: [0x42, 0x5A, 0x68]) { return .unsupported } // "BZh" (bzip2)
        return .plain
    }
}

/// A .sql file inside a .zip.
package struct ZipEntry: Equatable {
    package var name: String
    package var size: Int64

    package init(name: String, size: Int64) {
        self.name = name
        self.size = size
    }

    /// The .sql entries listed in `unzip -l` output, skipping folders and
    /// the macOS metadata Finder adds (`__MACOSX/`, `._name`).
    package static func sqlEntries(inListing listing: String) -> [ZipEntry] {
        var entries: [ZipEntry] = []
        for rawLine in listing.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let tokens = line.split(whereSeparator: \.isWhitespace)
            guard tokens.count >= 4,
                  let size = Int64(tokens[0]),
                  tokens[1].contains("-"),
                  tokens[2].contains(":"),
                  let timeRange = line.range(of: String(tokens[2])) else { continue }
            let name = line[timeRange.upperBound...].drop(while: \.isWhitespace)
            let fileName = name.split(separator: "/").last.map(String.init) ?? ""
            guard !name.isEmpty, !name.hasSuffix("/"),
                  !name.hasPrefix("__MACOSX/"), !fileName.hasPrefix("._"),
                  fileName.lowercased().hasSuffix(".sql") else { continue }
            entries.append(ZipEntry(name: String(name), size: size))
        }
        return entries
    }

    /// `unzip` treats `*?[]` in names as wildcards; escape them so the entry
    /// is matched literally.
    package static func unzipPattern(_ name: String) -> String {
        var escaped = ""
        for character in name {
            if "*?[]\\".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }
}

/// A dump chosen for import, checked and described before anything runs.
package struct DumpFile: Equatable {
    package static let unzip = "/usr/bin/unzip"
    package static let gzip = "/usr/bin/gzip"

    package let url: URL
    package let format: DumpFormat
    /// Size on disk.
    package let size: Int64
    /// The .sql files inside a .zip (empty for other formats).
    package let zipEntries: [ZipEntry]

    package init(url: URL, format: DumpFormat, size: Int64, zipEntries: [ZipEntry] = []) {
        self.url = url
        self.format = format
        self.size = size
        self.zipEntries = zipEntries
    }

    package var fileName: String { url.lastPathComponent }

    package var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    package static func open(_ url: URL) throws -> DumpFile {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw StackError.message("\(url.path) does not exist.")
        }
        guard !isDirectory.boolValue else {
            throw StackError.message("\(url.lastPathComponent) is a folder. Choose a .sql, .sql.gz or .zip file.")
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw StackError.message("Camp cannot read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        let head = (try? handle.read(upToCount: 512)) ?? Data()
        try? handle.close()
        let size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw StackError.message("\(url.lastPathComponent) is empty.")
        }
        let format = DumpFormat.detect(head: head)
        switch format {
        case .unsupported:
            throw StackError.message(
                "\(url.lastPathComponent) is not a SQL dump Camp can read. Camp imports .sql files, "
                    + "and .sql files packed as .sql.gz or .zip."
            )
        case .zip:
            let listing = Shell.run(executable: unzip, arguments: ["-l", url.path])
            guard listing.status == 0 else {
                throw StackError.command("unzip (reading \(url.lastPathComponent))", listing.combined)
            }
            let entries = ZipEntry.sqlEntries(inListing: listing.stdout)
            guard !entries.isEmpty else {
                throw StackError.message("\(url.lastPathComponent) has no .sql file inside.")
            }
            return DumpFile(url: url, format: format, size: size, zipEntries: entries)
        case .plain, .gzip:
            return DumpFile(url: url, format: format, size: size)
        }
    }

    /// The zip entry to import: the one named, or the only one there is.
    package func entry(named name: String?) throws -> ZipEntry? {
        guard format == .zip else { return nil }
        if let name {
            guard let match = zipEntries.first(where: { $0.name == name }) else {
                throw StackError.message("\(fileName) has no file named \(name).")
            }
            return match
        }
        guard zipEntries.count == 1 else {
            throw StackError.message(
                "\(fileName) holds more than one .sql file. Choose one: "
                    + zipEntries.map(\.name).joined(separator: ", ")
            )
        }
        return zipEntries[0]
    }

    /// Up to `limit` bytes from the start of the SQL text, unpacked.
    package func head(entry: ZipEntry?, limit: Int = 1 << 20) throws -> Data {
        switch format {
        case .plain:
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try handle.read(upToCount: limit) ?? Data()
        case .gzip, .zip:
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("camp-head-\(UUID().uuidString).sql")
            defer { try? FileManager.default.removeItem(at: scratch) }
            let unpack: String
            var arguments = [url.path, scratch.path, String(limit)]
            if format == .gzip {
                unpack = #""$4" -dc "$1""#
                arguments.append(Self.gzip)
            } else {
                guard let entry else { return Data() }
                unpack = #""$4" -p "$1" "$5""#
                arguments.append(Self.unzip)
                arguments.append(ZipEntry.unzipPattern(entry.name))
            }
            // head(1) stops reading early; the unpacker then exits on SIGPIPE,
            // which is fine here.
            _ = Shell.run(
                executable: "/bin/sh",
                arguments: ["-c", unpack + #" 2>/dev/null | /usr/bin/head -c "$3" > "$2""#, "camp-head"] + arguments
            )
            return (try? Data(contentsOf: scratch)) ?? Data()
        case .unsupported:
            return Data()
        }
    }

    /// What the start of the file says about itself, for the import sheet.
    package func preview(entry: ZipEntry?) -> DumpPreview {
        let head = (try? head(entry: entry)) ?? Data()
        return DumpPreview(head: head, fileName: entry.map { ($0.name as NSString).lastPathComponent } ?? fileName)
    }
}

/// The databases a dump names near its start, and a good target name.
package struct DumpPreview: Equatable {
    /// Databases named by CREATE DATABASE or USE, in order of appearance.
    package var databases: [String]
    /// The name to offer for the target database.
    package var suggestedName: String
    /// False when the start of the file is not valid UTF-8, which usually
    /// means it was saved in a Windows code page.
    package var looksLikeUTF8: Bool

    package init(databases: [String], suggestedName: String, looksLikeUTF8: Bool) {
        self.databases = databases
        self.suggestedName = suggestedName
        self.looksLikeUTF8 = looksLikeUTF8
    }

    package init(head: Data, fileName: String) {
        // Only whole lines: a cut multi-byte character is not an encoding problem.
        var text = head
        if let lastNewline = head.lastIndex(of: 0x0A) {
            text = head[head.startIndex...lastNewline]
        }
        var names: [String] = []
        var seen = Set<String>()
        for line in String(decoding: text, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard let statement = DumpStatement.classify(String(line)),
                  let name = statement.databaseName,
                  seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
        }
        databases = names
        looksLikeUTF8 = String(data: text, encoding: .utf8) != nil
        if let first = names.first, (try? DatabaseName.validate(first)) != nil {
            suggestedName = first
        } else {
            suggestedName = DatabaseName.suggestion(fromFileName: fileName)
        }
    }
}

package enum DatabaseName {
    package static let maxLength = 64

    /// Checks a name for a database Camp creates or imports into.
    package static func validate(_ name: String) throws {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw StackError.message("Enter a database name.")
        }
        if name != name.trimmingCharacters(in: .whitespacesAndNewlines) {
            throw StackError.message("A database name cannot start or end with a space.")
        }
        if name.count > maxLength {
            throw StackError.message("A database name can be at most \(maxLength) characters long.")
        }
        if name.contains(where: { "/\\.".contains($0) || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }) {
            throw StackError.message("A database name cannot contain /, \\ or a dot.")
        }
        if MariaDBClient.systemDatabases.contains(name.lowercased()) {
            throw StackError.message("“\(name)” is a MariaDB system database. Choose another name.")
        }
    }

    /// A safe database name made from a file name: `Sklep Internetowy (2).sql.gz`
    /// becomes `sklep_internetowy_2`.
    package static func suggestion(fromFileName fileName: String) -> String {
        var base = (fileName as NSString).lastPathComponent
        for suffix in [".gz", ".zip", ".sql", ".txt"] where base.lowercased().hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
        }
        if base.lowercased().hasSuffix(".sql") {
            base = String(base.dropLast(4))
        }
        let folded = base.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        var result = ""
        for scalar in folded.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) || scalar == "_" {
                result.unicodeScalars.append(scalar)
            } else if scalar == "ł" {
                result.append("l")
            } else if !result.hasSuffix("_") {
                result.append("_")
            }
        }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if result.isEmpty { return "imported" }
        if result.allSatisfy(\.isNumber) { result = "db_" + result }
        return String(result.prefix(maxLength))
    }
}
