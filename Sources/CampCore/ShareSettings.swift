import Foundation

/// Settings for Camp Share, the LAN drop folder and share links.
///
/// Kept apart from `CampSettings` (own defaults key) so turning Camp Share on
/// or off never touches the Apache, MariaDB, or FTP configuration, and so an
/// older Camp that does not know these keys still reads its own settings.
/// Camp Share is off unless someone turns it on.
package struct ShareSettings: Codable, Equatable {
    package var enabled: Bool
    package var port: Int
    package var dropFolderPath: String

    package static let storageKey = "campShare"
    package static let defaultPort = 8765

    package static var defaultDropFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent("Camp Share", isDirectory: true)
    }

    package static var standard: ShareSettings {
        ShareSettings(enabled: false, port: defaultPort, dropFolderPath: defaultDropFolder.path)
    }

    package init(enabled: Bool, port: Int, dropFolderPath: String) {
        self.enabled = enabled
        self.port = port
        self.dropFolderPath = dropFolderPath
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = ShareSettings.standard
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? fallback.port
        dropFolderPath = try container.decodeIfPresent(String.self, forKey: .dropFolderPath) ?? fallback.dropFolderPath
    }

    package var dropFolder: URL { URL(fileURLWithPath: dropFolderPath, isDirectory: true) }

    /// Checks the port against Camp's own services so Share never collides with them.
    package func validated(against camp: CampSettings) throws -> ShareSettings {
        guard (1024...65535).contains(port) else {
            throw StackError.message("Camp Share needs a port between 1024 and 65535.")
        }
        let taken = [camp.apachePort, camp.apacheSSLPort, camp.mariadbPort, camp.ftpPort]
        if taken.contains(port) {
            throw StackError.message("Camp Share needs a port that Apache, MariaDB, and FTP are not using.")
        }
        guard !dropFolderPath.isEmpty, dropFolderPath.hasPrefix("/") else {
            throw StackError.message("Choose a folder for Camp Share drops.")
        }
        return self
    }

    package static func load(from defaults: UserDefaults = .standard) -> ShareSettings {
        guard let data = defaults.data(forKey: storageKey),
              let settings = try? JSONDecoder().decode(ShareSettings.self, from: data) else {
            return .standard
        }
        return settings
    }

    package func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
