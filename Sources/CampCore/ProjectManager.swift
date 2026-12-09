import Foundation

package enum ProjectTemplate: String, Codable, CaseIterable, Identifiable {
    case blank
    case php
    case wordpress
    case phpmyadmin

    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .blank: return "Blank (HTML)"
        case .php: return "Basic PHP"
        case .wordpress: return "WordPress Ready"
        case .phpmyadmin: return "phpMyAdmin Test"
        }
    }

    package var subtitle: String {
        switch self {
        case .blank: return "Minimal HTML5 template"
        case .php: return "PHP test script with phpinfo()"
        case .wordpress: return "MariaDB check & WordPress starter"
        case .phpmyadmin: return "MariaDB check & phpMyAdmin link"
        }
    }

    package var icon: String {
        switch self {
        case .blank: return "doc.text"
        case .php: return "chevron.left.forwardslash.chevron.right"
        case .wordpress: return "w.circle"
        case .phpmyadmin: return "cylinder.split.1x2"
        }
    }
}

package struct ProjectFeatures: Codable, Equatable {
    package var apache: Bool
    package var mariadb: Bool
    package var phpMyAdmin: Bool
    package var ftp: Bool

    package init(apache: Bool = true, mariadb: Bool = true, phpMyAdmin: Bool = true, ftp: Bool = false) {
        self.apache = apache
        self.mariadb = mariadb
        // phpMyAdmin requires MariaDB and Apache
        self.phpMyAdmin = phpMyAdmin && mariadb && apache
        self.ftp = ftp
    }

    package static let all = ProjectFeatures(apache: true, mariadb: true, phpMyAdmin: true, ftp: true)
    package static let standard = ProjectFeatures(apache: true, mariadb: true, phpMyAdmin: true, ftp: false)

    package var summary: String {
        var items: [String] = []
        if apache { items.append("Apache") }
        if mariadb { items.append("MariaDB") }
        if phpMyAdmin { items.append("phpMyAdmin") }
        if ftp { items.append("FTP") }
        return items.isEmpty ? "None" : items.joined(separator: ", ")
    }
}

package struct CampProject: Codable, Identifiable, Equatable {
    package var id: String
    package var name: String
    package var createdAt: Date
    package var features: ProjectFeatures
    package var template: ProjectTemplate?

    package init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        createdAt: Date = Date(),
        features: ProjectFeatures = .standard,
        template: ProjectTemplate? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.features = features
        self.template = template
    }

    package var rootUrl: URL {
        StackLayout.projectsRoot.appendingPathComponent(id, isDirectory: true)
    }

    package var htdocsUrl: URL {
        rootUrl.appendingPathComponent("htdocs", isDirectory: true)
    }

    package var mysqlDataUrl: URL {
        rootUrl.appendingPathComponent("mysql", isDirectory: true)
    }

    package var manifestUrl: URL {
        rootUrl.appendingPathComponent("project.json")
    }

    package var isMariaDBInitialized: Bool {
        FileManager.default.fileExists(atPath: mysqlDataUrl.appendingPathComponent("mysql").path)
    }
}

package struct ProjectsConfig: Codable {
    package var activeProjectId: String?
    package var projects: [CampProject]

    package init(activeProjectId: String? = nil, projects: [CampProject] = []) {
        self.activeProjectId = activeProjectId
        self.projects = projects
    }
}

package final class ProjectManager {
    package static let shared = ProjectManager()

    private let fileManager = FileManager.default

    package init() {}

    package func load() -> ProjectsConfig {
        if let data = try? Data(contentsOf: StackLayout.projectsConfig) {
            if let config = try? JSONDecoder().decode(ProjectsConfig.self, from: data) {
                return config
            }
            // Keep an unreadable projects.json aside rather than overwrite it
            // with whatever discovery finds below.
            preserveUnreadableConfig()
        }

        // Check if individual project directories exist in projectsRoot
        var discovered: [CampProject] = []
        if let items = try? fileManager.contentsOfDirectory(at: StackLayout.projectsRoot, includingPropertiesForKeys: nil) {
            for item in items where item.hasDirectoryPath {
                let manifest = item.appendingPathComponent("project.json")
                if let data = try? Data(contentsOf: manifest),
                   let project = try? JSONDecoder().decode(CampProject.self, from: data) {
                    discovered.append(project)
                }
            }
        }

        if !discovered.isEmpty {
            let active = discovered.first?.id
            let config = ProjectsConfig(activeProjectId: active, projects: discovered)
            do {
                try save(config: config)
            } catch {
                NSLog("Camp: could not save discovered projects: %@", error.localizedDescription)
            }
            return config
        }

        return ProjectsConfig(activeProjectId: nil, projects: [])
    }

    private func preserveUnreadableConfig() {
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = StackLayout.projectsConfig.deletingLastPathComponent()
            .appendingPathComponent("projects.json.unreadable-\(stamp)")
        do {
            try fileManager.moveItem(at: StackLayout.projectsConfig, to: backup)
            NSLog("Camp: projects.json could not be read and was moved to %@", backup.path)
        } catch {
            NSLog("Camp: projects.json could not be read or moved aside: %@", error.localizedDescription)
        }
    }

    private func writeReadme(in project: CampProject) throws {
        let readme = project.rootUrl.appendingPathComponent("README.txt")
        guard !fileManager.fileExists(atPath: readme.path) else { return }
        let text = "Welcome to Camp. Upload web assets to your document root or use this folder for FTP transfers.\n"
        try text.write(to: readme, atomically: true, encoding: .utf8)
    }

    package func save(config: ProjectsConfig) throws {
        try StackLayout.ensureDataDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: StackLayout.projectsConfig, options: .atomic)

        // Also write individual project manifests
        for project in config.projects {
            try fileManager.createDirectory(at: project.rootUrl, withIntermediateDirectories: true)
            let projectData = try encoder.encode(project)
            try projectData.write(to: project.manifestUrl, options: .atomic)
        }
    }

    package func getActiveProject(in config: ProjectsConfig) -> CampProject? {
        guard let id = config.activeProjectId else {
            return config.projects.first
        }
        return config.projects.first { $0.id == id } ?? config.projects.first
    }

    package var activeProject: CampProject? {
        getActiveProject(in: load())
    }

    package func sanitizeId(name: String, existingProjects: [CampProject]) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = CharacterSet.alphanumerics
        var slug = trimmed.unicodeScalars
            .map { allowed.contains($0) ? Character($0) : "-" }
            .reduce(into: "") { result, char in
                if char == "-" && result.last == "-" { return }
                result.append(char)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))

        if slug.isEmpty {
            slug = "project"
        }

        var candidate = slug
        var counter = 2
        let existingIds = Set(existingProjects.map { $0.id.lowercased() })
        while existingIds.contains(candidate.lowercased()) || fileManager.fileExists(atPath: StackLayout.projectsRoot.appendingPathComponent(candidate).path) {
            candidate = "\(slug)-\(counter)"
            counter += 1
        }
        return candidate
    }

    @discardableResult
    package func createProject(
        name: String,
        id: String? = nil,
        features: ProjectFeatures,
        template: ProjectTemplate = .blank,
        settings: CampSettings
    ) throws -> CampProject {
        var config = load()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanName.isEmpty {
            throw StackError.message("Project name cannot be empty.")
        }

        let projectId = (id?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? sanitizeId(name: cleanName, existingProjects: config.projects)

        let project = CampProject(
            id: projectId,
            name: cleanName,
            createdAt: Date(),
            features: features,
            template: template
        )

        // Create directories
        try fileManager.createDirectory(at: project.rootUrl, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: project.htdocsUrl, withIntermediateDirectories: true)
        try writeReadme(in: project)
        try fileManager.createDirectory(at: project.htdocsUrl.appendingPathComponent("cgi-bin"), withIntermediateDirectories: true)

        if features.mariadb {
            try fileManager.createDirectory(at: project.mysqlDataUrl, withIntermediateDirectories: true)
            if !project.isMariaDBInitialized {
                try StackBootstrap().installDatabase(datadir: project.mysqlDataUrl)
            }
        }

        // Provision template files
        try provisionTemplate(template, for: project, settings: settings)

        config.projects.append(project)
        if config.activeProjectId == nil {
            config.activeProjectId = project.id
        }
        try save(config: config)
        return project
    }

    package func updateProject(_ project: CampProject, settings: CampSettings, controller: ServiceController) throws {
        var config = load()
        guard let index = config.projects.firstIndex(where: { $0.id == project.id }) else {
            throw StackError.message("Project '\(project.name)' not found.")
        }
        if project.features.mariadb {
            try fileManager.createDirectory(at: project.mysqlDataUrl, withIntermediateDirectories: true)
            if !project.isMariaDBInitialized {
                try StackBootstrap().installDatabase(datadir: project.mysqlDataUrl)
            }
        }
        config.projects[index] = project
        try save(config: config)

        if config.activeProjectId == project.id {
            // Re-apply services based on updated features
            _ = try switchProject(to: project.id, settings: settings, controller: controller)
        }
    }

    package func deleteProject(
        id: String,
        moveToTrash: Bool,
        settings: CampSettings,
        controller: ServiceController
    ) throws {
        var config = load()
        guard let index = config.projects.firstIndex(where: { $0.id == id }) else {
            throw StackError.message("Project with id '\(id)' not found.")
        }
        let project = config.projects[index]
        let wasActive = (config.activeProjectId == id)

        if wasActive {
            // Stop services before moving/deleting files
            for service in CampService.allCases {
                controller.stop(service, settings: settings)
            }
        }

        if moveToTrash && fileManager.fileExists(atPath: project.rootUrl.path) {
            try fileManager.trashItem(at: project.rootUrl, resultingItemURL: nil)
        }
        if moveToTrash {
            // Snapshots go with the project's files; kept files keep theirs.
            try SnapshotStore().deleteAll(projectId: project.id, moveToTrash: true)
        }

        config.projects.remove(at: index)

        if wasActive {
            config.activeProjectId = config.projects.first?.id
            try save(config: config)
            if let nextProject = config.projects.first {
                _ = try switchProject(to: nextProject.id, settings: settings, controller: controller)
            } else {
                // No projects left, rewrite configs without project
                try ConfigWriter().write(settings: try settings.validated(), project: nil)
            }
        } else {
            try save(config: config)
        }
    }

    @discardableResult
    package func switchProject(
        to target: String,
        settings: CampSettings,
        controller: ServiceController
    ) throws -> CampProject {
        var config = load()
        guard let project = config.projects.first(where: {
            $0.id.lowercased() == target.lowercased() || $0.name.localizedCaseInsensitiveCompare(target) == .orderedSame
        }) else {
            throw StackError.message("Project '\(target)' not found.")
        }

        let validatedSettings = try settings.validated()

        // 1. Stop all currently running services
        for service in CampService.allCases {
            controller.stop(service, settings: validatedSettings)
        }

        // Wait briefly for launchd and socket cleanup
        if fileManager.fileExists(atPath: StackLayout.mysqlSocket.path) {
            try? fileManager.removeItem(at: StackLayout.mysqlSocket)
        }

        // 2. Ensure project directories exist
        try fileManager.createDirectory(at: project.rootUrl, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: project.htdocsUrl, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: project.htdocsUrl.appendingPathComponent("cgi-bin"), withIntermediateDirectories: true)
        try writeReadme(in: project)

        // 3. If MariaDB is enabled, ensure database is initialized
        if project.features.mariadb {
            try fileManager.createDirectory(at: project.mysqlDataUrl, withIntermediateDirectories: true)
            if !project.isMariaDBInitialized {
                try StackBootstrap().installDatabase(datadir: project.mysqlDataUrl)
            }
        }

        // 4. Update config files pointing to this project's directories and features
        try ConfigWriter().write(settings: validatedSettings, project: project)

        // Save active project so config files and activeProjectId stay in sync
        config.activeProjectId = project.id
        try save(config: config)

        // 5. Update credentials files for phpMyAdmin
        if project.features.mariadb {
            let password = CredentialStore.get(account: CredentialStore.databaseAccount) ?? ""
            let blowfish = try CredentialStore.blowfishSecret()
            try ConfigWriter().writeWebFiles(
                databasePassword: password,
                port: validatedSettings.mariadbPort,
                blowfish: blowfish,
                bindAllInterfaces: validatedSettings.bindAllInterfaces,
                project: project
            )
        }

        // 6. Update FTP user home directory if FTP enabled
        if project.features.ftp {
            try updateFTPUserHome(home: project.rootUrl)
        }

        // 7. Start enabled services
        if project.features.mariadb {
            try controller.start(.mariadb, settings: validatedSettings)
            try StackBootstrap().waitForDatabase(port: validatedSettings.mariadbPort)
            _ = try StackBootstrap().ensureDatabasePassword(port: validatedSettings.mariadbPort, settings: validatedSettings)
        }

        if project.features.apache {
            try controller.start(.apache, settings: validatedSettings)
        }

        if project.features.ftp {
            try controller.start(.proftpd, settings: validatedSettings)
        }

        return project
    }

    package func updateFTPUserHome(home: URL) throws {
        let passwd = StackLayout.conf.appendingPathComponent("ftpd.passwd")
        guard fileManager.fileExists(atPath: passwd.path),
              let text = try? String(contentsOf: passwd, encoding: .utf8) else {
            return
        }
        let lines = text.components(separatedBy: "\n")
        var newLines: [String] = []
        for line in lines {
            if line.hasPrefix("camp:") {
                var parts = line.components(separatedBy: ":")
                if parts.count >= 7 {
                    parts[5] = home.path
                    newLines.append(parts.joined(separator: ":"))
                    continue
                }
            }
            newLines.append(line)
        }
        try newLines.joined(separator: "\n").write(to: passwd, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passwd.path)
    }

    package var hasLegacyData: Bool {
        let htdocsItems = (try? fileManager.contentsOfDirectory(atPath: StackLayout.htdocs.path)) ?? []
        let userHtdocs = htdocsItems.filter { $0 != "phpmyadmin" && !$0.hasPrefix(".") }
        let mysqlItems = (try? fileManager.contentsOfDirectory(atPath: StackLayout.mysqlData.path)) ?? []
        return !userHtdocs.isEmpty || !mysqlItems.isEmpty
    }

    @discardableResult
    package func migrateLegacy(
        name: String = "Default Project",
        settings: CampSettings,
        controller: ServiceController
    ) throws -> CampProject {
        var config = load()
        let id = sanitizeId(name: name, existingProjects: config.projects)
        let hasDB = fileManager.fileExists(atPath: StackLayout.mysqlData.appendingPathComponent("mysql").path)
        let hasPMA = fileManager.fileExists(atPath: StackLayout.sharedPhpMyAdmin.appendingPathComponent("index.php").path)

        let project = CampProject(
            id: id,
            name: name,
            createdAt: Date(),
            features: ProjectFeatures(
                apache: true,
                mariadb: hasDB,
                phpMyAdmin: hasDB && hasPMA,
                ftp: true
            ),
            template: .php
        )

        // Stop services before copying files so MariaDB data is flushed cleanly
        for service in CampService.allCases {
            controller.stop(service, settings: settings)
        }

        // The project folder is new unless an earlier attempt left one behind.
        // Remove it again if copying fails, so a retry starts clean and the
        // legacy data stays the only copy, untouched.
        let createdRoot = !fileManager.fileExists(atPath: project.rootUrl.path)
        do {
            try fileManager.createDirectory(at: project.htdocsUrl, withIntermediateDirectories: true)
            try writeReadme(in: project)

            var failures: [String] = []
            // Copy files from legacy htdocs (excluding phpmyadmin)
            if fileManager.fileExists(atPath: StackLayout.htdocs.path) {
                failures += try copyContents(
                    of: StackLayout.htdocs,
                    to: project.htdocsUrl,
                    skipping: ["phpmyadmin"]
                )
            }
            // Copy legacy mysql data if present
            if hasDB {
                try fileManager.createDirectory(at: project.mysqlDataUrl, withIntermediateDirectories: true)
                failures += try copyContents(of: StackLayout.mysqlData, to: project.mysqlDataUrl, skipping: [])
            }
            if !failures.isEmpty {
                throw StackError.message(
                    "Camp could not copy these items into the new project, so nothing was migrated. "
                        + "Your original files are unchanged.\n" + failures.joined(separator: "\n")
                )
            }

            config.projects.append(project)
            config.activeProjectId = project.id
            try save(config: config)
        } catch {
            if createdRoot {
                try? fileManager.removeItem(at: project.rootUrl)
            }
            throw error
        }

        // Switch to the newly migrated project
        return try switchProject(to: project.id, settings: settings, controller: controller)
    }

    /// Copies every item of `source` into `destination`, keeping items that
    /// already exist there. Returns one line per item that failed to copy.
    private func copyContents(of source: URL, to destination: URL, skipping: Set<String>) throws -> [String] {
        var failures: [String] = []
        for item in try fileManager.contentsOfDirectory(atPath: source.path) where !skipping.contains(item) {
            let src = source.appendingPathComponent(item)
            let dst = destination.appendingPathComponent(item)
            guard !fileManager.fileExists(atPath: dst.path) else { continue }
            do {
                try fileManager.copyItem(at: src, to: dst)
            } catch {
                failures.append("\(src.path): \(error.localizedDescription)")
            }
        }
        return failures
    }

    package func provisionTemplate(_ template: ProjectTemplate, for project: CampProject, settings: CampSettings) throws {
        let (templateName, fileName): (String, String)
        switch template {
        case .blank: (templateName, fileName) = ("project-blank.html.tmpl", "index.html")
        case .php: (templateName, fileName) = ("project-php.php.tmpl", "index.php")
        case .wordpress: (templateName, fileName) = ("project-wordpress.php.tmpl", "index.php")
        case .phpmyadmin: (templateName, fileName) = ("project-phpmyadmin.php.tmpl", "index.php")
        }
        let text = try TemplateStore.render(templateName, [
            "PROJECT_NAME_HTML": Self.htmlEscaped(project.name),
            "PROJECT_NAME_PHP": Self.phpSingleQuoted(project.name),
            "MARIADB_PORT": String(settings.mariadbPort),
            "CONF": StackLayout.conf.path,
        ])
        try text.write(to: project.htdocsUrl.appendingPathComponent(fileName), atomically: true, encoding: .utf8)
    }

    package static func htmlEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// Contents for a single-quoted PHP string literal.
    package static func phpSingleQuoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
    }
}
