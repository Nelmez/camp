import Foundation
import CampCore

@main
enum CampMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let commands: Set<String> = ["status", "bootstrap", "rewrite", "start", "stop", "passwords", "project", "projects", "snapshot", "snapshots", "db", "database", "help", "--help", "-h"]
        if let command = arguments.first, commands.contains(command) {
            runCampCTL(arguments)
        }
        CampApp.main()
    }
}

private func runCampCTL(_ arguments: [String]) -> Never {
    let settings = CampSettings.load()
    let controller = ServiceController()
    let command = arguments.first ?? "help"

    func service(named name: String) -> CampService? {
        CampService(rawValue: name)
    }

    func ensureCLIConfig() -> ProjectsConfig {
        var config = ProjectManager.shared.load()
        if config.projects.isEmpty && ProjectManager.shared.hasLegacyData {
            do {
                try ProjectManager.shared.migrateLegacy(name: "default", settings: settings, controller: controller)
            } catch {
                FileHandle.standardError.write(Data("Camp could not move your existing files into a project: \(error.localizedDescription)\n".utf8))
            }
            config = ProjectManager.shared.load()
        }
        return config
    }

    func printStatus() {
        if let active = ProjectManager.shared.activeProject {
            print("project \(active.name) (id: \(active.id))")
        }
        let all = controller.allStatesAndMetrics()
        for item in CampService.allCases {
            let state = all.states[item] ?? .stopped
            if state == .running, let metrics = all.metrics[item] {
                print("\(item.rawValue) \(state.rawValue) (\(metrics.formattedCPU) CPU, \(metrics.formattedMemory))")
            } else {
                print("\(item.rawValue) \(state.rawValue)")
            }
        }
        if let php = StackLayout.binary(["bin/php"]) {
            let version = Shell.run(executable: php.path, arguments: [
                "-c", StackLayout.conf.appendingPathComponent("php.ini").path,
                "-r", "echo PHP_VERSION;",
            ])
            print("php \(version.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        if let perl = StackLayout.binary(["bin/perl"]) {
            let version = Shell.run(executable: perl.path, arguments: ["-e", "print $^V"])
            print("perl \(version.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    do {
        switch command {
        case "status":
            printStatus()
        case "bootstrap":
            let active = ProjectManager.shared.activeProject
            let report = try StackBootstrap().run(settings: settings, project: active)
            if let database = report.databasePassword { print("database \(database)") }
            if let ftp = report.ftpPassword { print("ftp \(ftp)") }
            print("bootstrapped")
        case "rewrite":
            let active = ProjectManager.shared.activeProject
            try ConfigWriter().write(settings: try settings.validated(), project: active)
            print("rewritten")
        case "project", "projects":
            let sub = arguments.count > 1 ? arguments[1] : "list"
            switch sub {
            case "list":
                let config = ensureCLIConfig()
                if config.projects.isEmpty {
                    print("No projects found. Create one with: Camp project create <name>")
                } else {
                    let activeId = config.activeProjectId
                    for p in config.projects {
                        let marker = (p.id == activeId) ? "* " : "  "
                        var feat: [String] = []
                        if p.features.apache { feat.append("apache") }
                        if p.features.mariadb { feat.append("mariadb") }
                        if p.features.phpMyAdmin { feat.append("phpmyadmin") }
                        if p.features.ftp { feat.append("ftp") }
                        print("\(marker)\(p.name) (id: \(p.id)) [\(feat.joined(separator: ", "))]")
                    }
                }
            case "current":
                let config = ensureCLIConfig()
                if let active = ProjectManager.shared.getActiveProject(in: config) {
                    var feat: [String] = []
                    if active.features.apache { feat.append("apache") }
                    if active.features.mariadb { feat.append("mariadb") }
                    if active.features.phpMyAdmin { feat.append("phpmyadmin") }
                    if active.features.ftp { feat.append("ftp") }
                    print("\(active.name) (id: \(active.id)) [\(feat.joined(separator: ", "))]")
                } else {
                    print("No active project")
                }
            case "switch":
                let rest = Array(arguments.dropFirst(2))
                let positional = rest.filter { !$0.hasPrefix("-") }
                guard let target = positional.first else {
                    fputs("Missing project name or id.\nUsage: Camp project switch <name-or-id>\n", stderr)
                    exit(1)
                }
                _ = ensureCLIConfig()
                let switched = try ProjectManager.shared.switchProject(to: target, settings: settings, controller: controller)
                print("Switched to project '\(switched.name)' (id: \(switched.id)).")
                printStatus()
            case "create":
                let rest = Array(arguments.dropFirst(2))
                let flags = Set(rest.filter { $0.hasPrefix("-") }.map { $0.lowercased() })
                let positional = rest.filter { !$0.hasPrefix("-") }
                guard let name = positional.first, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                    fputs("Missing project name.\nUsage: Camp project create <name> [--apache] [--mariadb] [--phpmyadmin] [--ftp] [--template <blank|php|wordpress|phpmyadmin>]\n", stderr)
                    exit(1)
                }

                var selectedTemplate: ProjectTemplate = .blank
                if let tmplFlag = rest.first(where: { $0.hasPrefix("--template=") }) {
                    let val = String(tmplFlag.dropFirst("--template=".count)).lowercased()
                    if let t = ProjectTemplate(rawValue: val) { selectedTemplate = t }
                } else if let idx = rest.firstIndex(of: "--template"), idx + 1 < rest.count {
                    let val = rest[idx + 1].lowercased()
                    if let t = ProjectTemplate(rawValue: val) { selectedTemplate = t }
                } else if flags.contains("--wordpress") {
                    selectedTemplate = .wordpress
                } else if flags.contains("--php") && !flags.contains("--phpmyadmin") {
                    selectedTemplate = .php
                }

                let hasFeatureFlags = flags.contains("--apache") || flags.contains("--mariadb") || flags.contains("--phpmyadmin") || flags.contains("--ftp")
                let features: ProjectFeatures
                if hasFeatureFlags {
                    let apache = flags.contains("--apache") || flags.contains("--phpmyadmin")
                    let mariadb = flags.contains("--mariadb") || flags.contains("--phpmyadmin")
                    let phpMyAdmin = flags.contains("--phpmyadmin")
                    let ftp = flags.contains("--ftp")
                    features = ProjectFeatures(apache: apache, mariadb: mariadb, phpMyAdmin: phpMyAdmin, ftp: ftp)
                } else {
                    switch selectedTemplate {
                    case .blank:
                        features = ProjectFeatures(apache: true, mariadb: false, phpMyAdmin: false, ftp: false)
                    case .php:
                        features = ProjectFeatures(apache: true, mariadb: false, phpMyAdmin: false, ftp: false)
                    case .wordpress:
                        features = ProjectFeatures(apache: true, mariadb: true, phpMyAdmin: false, ftp: false)
                    case .phpmyadmin:
                        features = ProjectFeatures(apache: true, mariadb: true, phpMyAdmin: true, ftp: false)
                    }
                }
                let created = try ProjectManager.shared.createProject(
                    name: name,
                    features: features,
                    template: selectedTemplate,
                    settings: settings
                )
                print("Created project '\(created.name)' (id: \(created.id)).")
                let config = ProjectManager.shared.load()
                if config.projects.count == 1 || config.activeProjectId == created.id {
                    _ = try ProjectManager.shared.switchProject(to: created.id, settings: settings, controller: controller)
                    print("Switched to project '\(created.name)'.")
                }
            case "delete":
                let rest = Array(arguments.dropFirst(2))
                let flags = Set(rest.filter { $0.hasPrefix("-") }.map { $0.lowercased() })
                let positional = rest.filter { !$0.hasPrefix("-") }
                guard let target = positional.first else {
                    fputs("Missing project name or id.\nUsage: Camp project delete <name-or-id> [--trash]\n", stderr)
                    exit(1)
                }
                let moveToTrash = flags.contains("--trash")
                let config = ProjectManager.shared.load()
                guard let proj = config.projects.first(where: {
                    $0.id.lowercased() == target.lowercased() || $0.name.localizedCaseInsensitiveCompare(target) == .orderedSame
                }) else {
                    fputs("Project '\(target)' not found.\n", stderr)
                    exit(1)
                }
                try ProjectManager.shared.deleteProject(id: proj.id, moveToTrash: moveToTrash, settings: settings, controller: controller)
                print("Deleted project '\(proj.name)'.")
            default:
                print("usage: Camp project list|current|switch <name-or-id>|create <name> [--apache] [--mariadb] [--phpmyadmin] [--ftp]|delete <name-or-id> [--trash]")
            }
        case "snapshot", "snapshots":
            try runSnapshotCommand(Array(arguments.dropFirst()), settings: settings, controller: controller)
        case "start", "stop":
            let name = arguments.count > 1 ? arguments[1] : "all"
            let targets: [CampService] = name == "all" ? Array(CampService.allCases) : [service(named: name)].compactMap { $0 }
            if targets.isEmpty {
                fputs("Unknown service \(name)\n", stderr)
                exit(2)
            }
            if command == "start" {
                if !FileManager.default.fileExists(atPath: StackLayout.marker.path) {
                    _ = try StackBootstrap().run(settings: settings)
                }
                _ = ensureCLIConfig()
                let activeProject = ProjectManager.shared.activeProject
                try ConfigWriter().write(settings: try settings.validated(), project: activeProject)
                let activeFeatures = activeProject?.features ?? .all
                for item in targets {
                    switch item {
                    case .apache where !activeFeatures.apache: continue
                    case .mariadb where !activeFeatures.mariadb: continue
                    case .proftpd where !activeFeatures.ftp: continue
                    default: break
                    }
                    try controller.start(item, settings: settings)
                    if item == .mariadb {
                        try StackBootstrap().waitForDatabase(port: settings.mariadbPort)
                        _ = try StackBootstrap().ensureDatabasePassword(port: settings.mariadbPort, settings: settings)
                    }
                }
            } else {
                for item in targets {
                    controller.stop(item, settings: settings)
                }
            }
            printStatus()
        case "db", "database":
            try runDatabaseCommand(Array(arguments.dropFirst()), settings: settings, controller: controller, ensureConfig: { _ = ensureCLIConfig() })
        case "passwords":
            print("database \(CredentialStore.get(account: CredentialStore.databaseAccount) ?? "")")
            print("ftp \(CredentialStore.get(account: CredentialStore.ftpAccount) ?? "")")
        case "help", "--help", "-h":
            print("usage: Camp status|bootstrap|rewrite|start|stop|passwords|project [list|current|switch|create|delete]|snapshot [list|create|restore|delete]|db [list|import|export]")
        default:
            print("usage: Camp status|bootstrap|rewrite|start|stop|passwords|project [list|current|switch|create|delete]|snapshot [list|create|restore|delete]|db [list|import|export]")
        }
    } catch {
        fputs(error.localizedDescription + "\n", stderr)
        exit(1)
    }
    exit(0)
}

private let snapshotUsage = """
usage: Camp snapshot list [--project <name-or-id>]
       Camp snapshot create [label] [--project <name-or-id>]
       Camp snapshot restore <snapshot-id|latest> [--project <name-or-id>]
       Camp snapshot delete <snapshot-id> [--project <name-or-id>]
Snapshots save a project's web files and database together. The active
project is used unless --project names another. Restore first saves the
current state as an automatic snapshot, so it can be undone.
"""

private func runSnapshotCommand(_ arguments: [String], settings: CampSettings, controller: ServiceController) throws {
    let sub = arguments.first ?? "list"
    var positional: [String] = []
    var projectTarget: String?
    var index = 1
    while index < arguments.count {
        let item = arguments[index]
        if item == "--project", index + 1 < arguments.count {
            projectTarget = arguments[index + 1]
            index += 2
            continue
        }
        if item.hasPrefix("--project=") {
            projectTarget = String(item.dropFirst("--project=".count))
        } else if item == "-h" || item == "--help" {
            print(snapshotUsage)
            return
        } else if item.hasPrefix("--") {
            fputs("Unknown option \(item)\n\(snapshotUsage)\n", stderr)
            exit(2)
        } else {
            positional.append(item)
        }
        index += 1
    }

    let config = ProjectManager.shared.load()
    let project: CampProject
    if let projectTarget {
        guard let match = config.projects.first(where: {
            $0.id.lowercased() == projectTarget.lowercased() || $0.name.localizedCaseInsensitiveCompare(projectTarget) == .orderedSame
        }) else {
            throw StackError.message("Project '\(projectTarget)' not found.")
        }
        project = match
    } else {
        guard let active = ProjectManager.shared.getActiveProject(in: config) else {
            throw StackError.message("No active project. Create one with: Camp project create <name>")
        }
        project = active
    }

    let manager = SnapshotManager(settings: settings, controller: controller)
    func describe(_ snapshot: ProjectSnapshot) -> String {
        var parts = [snapshot.id, snapshot.formattedDate, snapshot.formattedSize, snapshot.contentSummary]
        if snapshot.kind == .automatic { parts.append("auto") }
        if !snapshot.label.isEmpty { parts.append("“\(snapshot.label)”") }
        return parts.joined(separator: "  ")
    }

    switch sub {
    case "list", "ls":
        let snapshots = manager.list(for: project)
        if snapshots.isEmpty {
            print("No snapshots of '\(project.name)' yet. Take one with: Camp snapshot create [label]")
        } else {
            print("Snapshots of '\(project.name)' (newest first):")
            for snapshot in snapshots { print("  " + describe(snapshot)) }
        }
    case "create", "take", "save":
        let label = positional.joined(separator: " ")
        print("Saving a snapshot of '\(project.name)'…")
        let snapshot = try manager.create(for: project, label: label)
        print("Saved snapshot \(describe(snapshot))")
    case "restore", "rollback":
        guard let id = positional.first else {
            fputs("Missing snapshot id.\n\(snapshotUsage)\n", stderr)
            exit(1)
        }
        let snapshot = try manager.store.find(id, projectId: project.id)
        print("Restoring '\(project.name)' to snapshot \(snapshot.id) (\(snapshot.title))…")
        let safety = try manager.restore(snapshot, to: project)
        print("Restored. The state before the restore is saved as snapshot \(safety.id).")
    case "delete", "rm":
        guard let id = positional.first else {
            fputs("Missing snapshot id.\n\(snapshotUsage)\n", stderr)
            exit(1)
        }
        let snapshot = try manager.store.find(id, projectId: project.id)
        try manager.delete(snapshot)
        print("Deleted snapshot \(snapshot.id) of '\(project.name)'.")
    default:
        print(snapshotUsage)
    }
}

private let databaseUsage = """
usage: Camp db list
       Camp db import <file.sql|file.sql.gz|file.zip> [--into <database>] [--replace] [--as-in-file] [--entry <name in zip>]
       Camp db export <database> [<file.sql|file.sql.gz>]

import loads the file into the active project's MariaDB, streaming it, so
large dumps work. By default everything goes into one database: the one the
file creates, or one named after the file. --into picks another (created when
missing), --replace empties it first, and --as-in-file runs the file's own
CREATE DATABASE/USE lines instead.
"""

/// `Camp db ...`: list, import and export the active project's databases.
private func runDatabaseCommand(
    _ arguments: [String],
    settings: CampSettings,
    controller: ServiceController,
    ensureConfig: () -> Void
) throws {
    let sub = arguments.first ?? "list"
    let rest = Array(arguments.dropFirst())

    func value(of option: String) -> String? {
        if let inline = rest.first(where: { $0.hasPrefix(option + "=") }) {
            return String(inline.dropFirst(option.count + 1))
        }
        if let index = rest.firstIndex(of: option), index + 1 < rest.count {
            return rest[index + 1]
        }
        return nil
    }
    let optionsWithValues: Set<String> = ["--into", "--entry"]
    var positional: [String] = []
    var skipNext = false
    for item in rest {
        if skipNext { skipNext = false; continue }
        if optionsWithValues.contains(item) { skipNext = true; continue }
        if item.hasPrefix("--") { continue }
        positional.append(item)
    }

    let transfer = DatabaseTransfer(settings: settings, controller: controller)
    let showProgress = isatty(STDERR_FILENO) != 0
    func report(_ progress: DatabaseTransferProgress) {
        guard showProgress else { return }
        var line = "\r\u{1B}[K"
        if let fraction = progress.fraction {
            line += "\(Int(fraction * 100))%  "
        }
        line += progress.summary
        FileHandle.standardError.write(Data(line.utf8))
    }
    func endProgress() {
        if showProgress { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
    }

    switch sub {
    case "list":
        ensureConfig()
        let project = try transfer.prepare()
        let databases = try transfer.databases()
        if databases.isEmpty {
            print("No databases in \(project.name) yet. Import one with: Camp db import <file.sql>")
        } else {
            databases.forEach { print($0) }
        }
    case "import":
        guard let path = positional.first else {
            fputs(databaseUsage + "\n", stderr)
            exit(1)
        }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let file = try DumpFile.open(url)
        let entry = try file.entry(named: value(of: "--entry"))
        let target: DatabaseImportTarget
        if rest.contains("--as-in-file") {
            target = .asInFile
        } else if let name = value(of: "--into") {
            target = .database(name)
        } else {
            let preview = file.preview(entry: entry)
            if preview.databases.count > 1 {
                throw StackError.message(
                    "\(file.fileName) creates several databases (\(preview.databases.joined(separator: ", "))). "
                        + "Run it as is with --as-in-file, or pick one database with --into <name>."
                )
            }
            target = .database(preview.suggestedName)
        }
        ensureConfig()
        let project = try transfer.prepare()
        if case .database(let name) = target {
            print("Importing \(file.fileName) into database \(name) of \(project.name)…")
        } else {
            print("Importing \(file.fileName) into \(project.name)…")
        }
        let job = DatabaseTransferJob()
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { job.cancel() }
        interrupt.resume()
        defer { endProgress() }
        let result = try transfer.importDump(
            file,
            options: DatabaseImportOptions(target: target, replaceExisting: rest.contains("--replace"), zipEntry: entry?.name),
            job: job,
            progress: report
        )
        endProgress()
        let names = result.databases.isEmpty ? "" : " into \(result.databases.joined(separator: ", "))"
        print("Imported\(names) in \(Int(result.duration.rounded())) s.")
    case "export":
        guard let database = positional.first else {
            fputs(databaseUsage + "\n", stderr)
            exit(1)
        }
        let path = positional.count > 1
            ? (positional[1] as NSString).expandingTildeInPath
            : DatabaseTransfer.exportFileName(database: database)
        let destination = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        ensureConfig()
        _ = try transfer.prepare()
        guard try transfer.databases().contains(database) else {
            throw StackError.message("There is no database named \(database). See them with: Camp db list")
        }
        let job = DatabaseTransferJob()
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { job.cancel() }
        interrupt.resume()
        defer { endProgress() }
        try transfer.export(database, to: destination, job: job, progress: report)
        endProgress()
        print("Exported \(database) to \(destination.path).")
    default:
        print(databaseUsage)
    }
}
