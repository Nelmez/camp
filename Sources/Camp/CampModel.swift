import AppKit
import CampCore
import Foundation

@MainActor
final class CampModel: ObservableObject {
    @Published var section: CampSection = .web
    @Published var settings: CampSettings
    @Published var apache: ServiceStatus = .stopped
    @Published var mariadb: ServiceStatus = .stopped
    @Published var proftpd: ServiceStatus = .stopped
    @Published var metrics: [CampService: ServiceMetrics] = [:]
    @Published var stackInstalled = false
    @Published var busy = false
    @Published var installing = false
    @Published var installLog = ""
    @Published var errorMessage: String?
    @Published var notice: String?
    @Published var phpVersion = "—"
    @Published var perlVersion = "—"
    @Published var logKind: LogKind = .apache
    @Published var logText = ""
    @Published var revealedDatabase = false
    @Published var revealedFTP = false
    @Published var newDatabasePassword: String?
    @Published var newFTPPassword: String?

    // Project state
    @Published var projects: [CampProject] = []
    @Published var activeProject: CampProject?
    @Published var hasProjects = false
    @Published var projectSwitchStatus: String?
    @Published var snapshots: [ProjectSnapshot] = []
    /// Shown while a snapshot is being saved or restored.
    @Published var snapshotStatus: String?

    // Health
    @Published var health = HealthHistory()
    @Published var slowQueries: [SlowQuery] = []
    @Published var healthAlerts: [HealthAlert] = []
    @Published var thresholds = HealthThresholds.load() {
        didSet {
            guard thresholds != oldValue else { return }
            thresholds.save()
            evaluateHealth()
        }
    }

    // Request inspector
    @Published var inspectorEnabled = RequestInspector.isEnabled
    @Published var inspectedRequests: [InspectedRequest] = []
    // Camp Share state (methods in CampModel+Share.swift)
    @Published var share: ShareSettings
    @Published var shareStatus: ShareServer.Status = .stopped
    @Published var shareBaseURL: URL?
    @Published var shareDropURL: URL?
    @Published var shareLinks: [CampCore.ShareLink] = []
    @Published var lastShareLinkURL: URL?
    let shareStore = ShareLinkStore()
    lazy var shareServer: ShareServer = makeShareServer()

    // Database import and export (see DatabaseTransferModel.swift)
    @Published var databases: [String] = []
    @Published var importRequest: DatabaseImportRequest?
    @Published var transfer: DatabaseTransferState?
    var transferJob: DatabaseTransferJob?

    private let controller = ServiceController()
    private var requestsStamp: String?
    private var loadingRequests = false
    private var refreshing = false
    private var slowLogStamp: String?
    private var pollTask: Task<Void, Never>?

    init() {
        settings = CampSettings.load()
        share = ShareSettings.load()
        stackInstalled = StackLayout.installed
        refreshProjects()
        startShareIfEnabled()
        startPolling()
    }

    /// Polls service state every two seconds, also while the window is
    /// closed, so the menu bar and health alerts stay current.
    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    var availableSections: [CampSection] {
        guard let active = activeProject else {
            return CampSection.allCases.filter { $0 != .share || share.enabled }
        }
        var sections: [CampSection] = []
        if active.features.apache { sections.append(.web) }
        if active.features.mariadb { sections.append(.database) }
        if active.features.ftp { sections.append(.ftp) }
        sections.append(.snapshots)
        if active.features.apache { sections.append(.requests) }
        sections.append(.logs)
        sections.append(.health)
        if share.enabled { sections.append(.share) }
        sections.append(.settings)
        return sections
    }

    func refreshProjects() {
        let config = ProjectManager.shared.load()
        projects = config.projects
        activeProject = ProjectManager.shared.getActiveProject(in: config)
        hasProjects = !projects.isEmpty
        validateCurrentSection()
        refreshSnapshots()
    }

    func refreshSnapshots() {
        guard let active = activeProject else {
            snapshots = []
            return
        }
        snapshots = SnapshotStore().list(projectId: active.id)
    }

    func takeSnapshot(label: String = "") {
        guard let project = activeProject else { return }
        run {
            let current = self.settings
            self.snapshotStatus = "Saving a snapshot of \(project.name)…"
            do {
                let saved = try await Task.detached {
                    try SnapshotManager(settings: current).create(for: project, label: label)
                }.value
                self.snapshotStatus = nil
                self.refreshSnapshots()
                self.notice = "Saved snapshot “\(saved.title)” (\(saved.contentSummary.lowercased()), \(saved.formattedSize))."
            } catch {
                self.snapshotStatus = nil
                self.refreshSnapshots()
                throw error
            }
        }
    }

    func restoreSnapshot(_ target: ProjectSnapshot) {
        guard let project = activeProject, project.id == target.projectId else { return }
        run {
            let current = self.settings
            self.snapshotStatus = "Restoring \(project.name) to “\(target.title)”…"
            do {
                let safety = try await Task.detached {
                    try SnapshotManager(settings: current).restore(target, to: project)
                }.value
                self.snapshotStatus = nil
                self.refreshSnapshots()
                self.notice = "Restored “\(target.title)”. The state before it is saved as “\(safety.title)”."
            } catch {
                self.snapshotStatus = nil
                self.refreshSnapshots()
                throw error
            }
        }
    }

    func deleteSnapshot(_ target: ProjectSnapshot) {
        run {
            try await Task.detached {
                try SnapshotStore().delete(target)
            }.value
            self.refreshSnapshots()
            self.notice = "Deleted snapshot “\(target.title)”."
        }
    }

    func revealSnapshots() {
        guard let active = activeProject else { return }
        let folder = SnapshotStore().folder(forProject: active.id)
        if FileManager.default.fileExists(atPath: folder.path) {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    func validateCurrentSection() {
        if !availableSections.contains(section) {
            section = availableSections.first ?? .settings
        }
    }

    var anyRunning: Bool {
        apache == .running || mariadb == .running || proftpd == .running
    }

    func status(for service: CampService) -> ServiceStatus {
        switch service {
        case .apache: return apache
        case .mariadb: return mariadb
        case .proftpd: return proftpd
        }
    }

    func metrics(for service: CampService) -> ServiceMetrics? {
        status(for: service) == .running ? metrics[service] : nil
    }

    func menuBarSummary(for service: CampService) -> String {
        if let active = activeProject {
            switch service {
            case .apache where !active.features.apache:
                return "\(service.title): Disabled for project"
            case .mariadb where !active.features.mariadb:
                return "\(service.title): Disabled for project"
            case .proftpd where !active.features.ftp:
                return "\(service.title): Disabled for project"
            default: break
            }
        }
        let isRunning = status(for: service) == .running
        if isRunning, let m = metrics[service] {
            return "\(service.title): Running (\(m.formattedCPU) CPU, \(m.formattedMemory))"
        } else if isRunning {
            return "\(service.title): Running"
        } else {
            return "\(service.title): Stopped"
        }
    }

    func refresh() {
        refreshShare()
        stackInstalled = StackLayout.installed
        guard stackInstalled, !refreshing else { return }
        refreshing = true
        let previousStamp = slowLogStamp
        Task.detached {
            let controller = ServiceController()
            let result = controller.allStatesAndMetrics()
            // Only reparse the slow log when it changed since the last poll.
            let stamp = LogFile.stamp(of: SlowQueryLog.file)
            let slow: [SlowQuery]? = stamp != previousStamp ? SlowQueryLog.read() : nil
            await MainActor.run {
                self.apache = result.states[.apache] ?? .stopped
                self.mariadb = result.states[.mariadb] ?? .stopped
                self.proftpd = result.states[.proftpd] ?? .stopped
                self.metrics = result.metrics
                self.health.record(result.metrics)
                if let slow {
                    self.slowQueries = slow
                    self.slowLogStamp = stamp
                }
                self.evaluateHealth()
                self.refreshing = false
            }
        }
    }

    func evaluateHealth() {
        let current = HealthMonitor.alerts(history: health, slowQueries: slowQueries, thresholds: thresholds)
        let fresh = HealthMonitor.newAlerts(current, since: healthAlerts)
        if current != healthAlerts {
            healthAlerts = current
        }
        if thresholds.notify && !fresh.isEmpty {
            HealthNotifier.post(fresh)
        }
    }

    func clearSlowQueries() {
        do {
            try LogFile.truncate(SlowQueryLog.file)
            slowQueries = []
            slowLogStamp = LogFile.stamp(of: SlowQueryLog.file)
            evaluateHealth()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshRequests(force: Bool = false) {
        guard !loadingRequests else { return }
        let previous = force ? nil : requestsStamp
        loadingRequests = true
        Task.detached {
            let stamp = [RequestInspector.requestLog, RequestInspector.generalLog]
                .map { LogFile.stamp(of: $0) ?? "-" }
                .joined(separator: "|")
            let loaded: [InspectedRequest]? = stamp != previous ? RequestInspector.load() : nil
            await MainActor.run {
                if let loaded {
                    self.inspectedRequests = loaded
                    self.requestsStamp = stamp
                }
                self.loadingRequests = false
            }
        }
    }

    /// Turns the request inspector on or off, rewrites php.ini and my.cnf,
    /// and restarts Apache and MariaDB if they are running.
    func setRequestInspector(_ enabled: Bool) {
        guard enabled != inspectorEnabled else { return }
        run {
            try RequestInspector.setEnabled(enabled)
            self.inspectorEnabled = enabled
            try await self.prepareIfNeeded()
            let snapshot = self.settings
            let running = [CampService.mariadb, .apache].filter { self.status(for: $0) == .running }
            for service in running {
                await Task.detached { ServiceController().stop(service, settings: snapshot) }.value
                try await Task.detached {
                    try ServiceController().start(service, settings: snapshot)
                    if service == .mariadb {
                        try StackBootstrap().waitForDatabase(port: snapshot.mariadbPort)
                        _ = try StackBootstrap().ensureDatabasePassword(port: snapshot.mariadbPort, settings: snapshot)
                    }
                }.value
            }
            self.notice = enabled
                ? "Request inspector is on. Load a PHP page to see it here."
                : "Request inspector is off."
            self.refreshRequests(force: true)
        }
    }

    func clearRequests() {
        do {
            try RequestInspector.clear()
            inspectedRequests = []
            refreshRequests(force: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openSlowQueryLog() {
        let url = SlowQueryLog.file
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            notice = "MariaDB has not logged a slow query yet."
        }
    }

    func refreshVersions() {
        Task.detached {
            var php = "—"
            var perl = "—"
            if let binary = StackLayout.binary(["bin/php"]) {
                let result = Shell.run(executable: binary.path, arguments: [
                    "-c", StackLayout.conf.appendingPathComponent("php.ini").path,
                    "-r", "echo PHP_VERSION;",
                ])
                if result.status == 0 { php = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            if let binary = StackLayout.binary(["bin/perl"]) {
                let result = Shell.run(executable: binary.path, arguments: ["-e", "print $^V"])
                if result.status == 0 { perl = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            let phpVersion = php
            let perlVersion = perl
            await MainActor.run {
                self.phpVersion = phpVersion
                self.perlVersion = perlVersion
            }
        }
    }

    func refreshLogs() {
        let kind = logKind
        let controller = self.controller
        Task.detached {
            let text = controller.tail(kind.file, lines: 200)
            await MainActor.run {
                self.logText = text.isEmpty ? "No log yet." : text
            }
        }
    }

    func prepareIfNeeded() async throws {
        let snapshot = settings
        let currentProject = activeProject
        if !FileManager.default.fileExists(atPath: StackLayout.marker.path) {
            let report = try await Task.detached { try StackBootstrap().run(settings: snapshot, project: currentProject) }.value
            newDatabasePassword = report.databasePassword
            newFTPPassword = report.ftpPassword
        } else if let currentProject, currentProject.features.mariadb, !currentProject.isMariaDBInitialized {
            try await Task.detached {
                try StackBootstrap().installDatabase(datadir: currentProject.mysqlDataUrl)
            }.value
        }
        try await Task.detached {
            try ConfigWriter().write(settings: try snapshot.validated(), project: currentProject)
        }.value
        settings = try snapshot.validated()
        settings.save()
    }

    func createProject(name: String, features: ProjectFeatures, template: ProjectTemplate) {
        run {
            let snapshot = self.settings
            let created = try await Task.detached {
                try ProjectManager.shared.createProject(
                    name: name,
                    features: features,
                    template: template,
                    settings: snapshot
                )
            }.value
            self.refreshProjects()
            try await self.performSwitch(to: created, snapshot: snapshot)
        }
    }

    func switchToProject(_ project: CampProject) {
        run {
            let snapshot = self.settings
            try await self.performSwitch(to: project, snapshot: snapshot)
        }
    }

    private func performSwitch(to project: CampProject, snapshot: CampSettings) async throws {
        self.projectSwitchStatus = "Switching to \(project.name)…"
        let updated = try await Task.detached {
            let controller = ServiceController()
            return try ProjectManager.shared.switchProject(to: project.id, settings: snapshot, controller: controller)
        }.value
        self.activeProject = updated
        self.refreshProjects()
        self.projectSwitchStatus = nil
        self.notice = "Switched to \(updated.name)."
    }

    func updateProject(_ project: CampProject) {
        run {
            let snapshot = self.settings
            try await Task.detached {
                let controller = ServiceController()
                try ProjectManager.shared.updateProject(project, settings: snapshot, controller: controller)
            }.value
            self.refreshProjects()
            self.notice = "Project updated."
        }
    }

    func deleteProject(_ project: CampProject, moveToTrash: Bool) {
        run {
            let snapshot = self.settings
            try await Task.detached {
                let controller = ServiceController()
                try ProjectManager.shared.deleteProject(
                    id: project.id,
                    moveToTrash: moveToTrash,
                    settings: snapshot,
                    controller: controller
                )
            }.value
            self.refreshProjects()
            self.notice = "Project “\(project.name)” deleted."
        }
    }

    func migrateLegacy(name: String = "Default Project") {
        run {
            let snapshot = self.settings
            let migrated = try await Task.detached {
                let controller = ServiceController()
                return try ProjectManager.shared.migrateLegacy(name: name, settings: snapshot, controller: controller)
            }.value
            self.refreshProjects()
            self.activeProject = migrated
            self.notice = "Imported into \(migrated.name)."
        }
    }

    func start(_ service: CampService) {
        run {
            try await self.prepareIfNeeded()
            let snapshot = self.settings
            try await Task.detached {
                try ServiceController().start(service, settings: snapshot)
                if service == .mariadb {
                    try StackBootstrap().waitForDatabase(port: snapshot.mariadbPort)
                    _ = try StackBootstrap().ensureDatabasePassword(port: snapshot.mariadbPort, settings: snapshot)
                }
            }.value
        }
    }

    func stop(_ service: CampService) {
        run {
            let snapshot = self.settings
            await Task.detached { ServiceController().stop(service, settings: snapshot) }.value
        }
    }

    func restart(_ service: CampService) {
        run {
            try await self.prepareIfNeeded()
            let snapshot = self.settings
            await Task.detached { ServiceController().stop(service, settings: snapshot) }.value
            try await Task.detached {
                try ServiceController().start(service, settings: snapshot)
                if service == .mariadb {
                    try StackBootstrap().waitForDatabase(port: snapshot.mariadbPort)
                    _ = try StackBootstrap().ensureDatabasePassword(port: snapshot.mariadbPort, settings: snapshot)
                }
            }.value
        }
    }

    func startAll() {
        run {
            try await self.prepareIfNeeded()
            let snapshot = self.settings
            let currentFeatures = self.activeProject?.features ?? .all
            try await Task.detached {
                let controller = ServiceController()
                if currentFeatures.apache {
                    try controller.start(.apache, settings: snapshot)
                }
                if currentFeatures.mariadb {
                    try controller.start(.mariadb, settings: snapshot)
                    try StackBootstrap().waitForDatabase(port: snapshot.mariadbPort)
                    _ = try StackBootstrap().ensureDatabasePassword(port: snapshot.mariadbPort, settings: snapshot)
                }
                if currentFeatures.ftp {
                    try controller.start(.proftpd, settings: snapshot)
                }
            }.value
        }
    }

    func stopAll() {
        run {
            let snapshot = self.settings
            await Task.detached {
                let controller = ServiceController()
                for service in CampService.allCases {
                    controller.stop(service, settings: snapshot)
                }
            }.value
        }
    }

    func applySettings() {
        run {
            let draft = try self.settings.validated()
            let running = CampService.allCases.filter { self.status(for: $0) == .running }
            let previous = CampSettings.load()
            for service in running {
                await Task.detached { ServiceController().stop(service, settings: previous) }.value
            }
            self.settings = draft
            draft.save()
            let currentProject = self.activeProject
            try await Task.detached { try ConfigWriter().write(settings: draft, project: currentProject) }.value
            if FileManager.default.fileExists(atPath: StackLayout.marker.path) {
                let password = CredentialStore.get(account: CredentialStore.databaseAccount) ?? ""
                let blowfish = try CredentialStore.blowfishSecret()
                try await Task.detached {
                    try ConfigWriter().writeWebFiles(
                        databasePassword: password,
                        port: draft.mariadbPort,
                        blowfish: blowfish,
                        bindAllInterfaces: draft.bindAllInterfaces,
                        project: currentProject
                    )
                }.value
            }
            for service in running {
                try await Task.detached { try ServiceController().start(service, settings: draft) }.value
            }
            self.notice = "Settings saved."
        }
    }

    func install() {
        guard let root = TemplateStore.sourceRoot() else {
            errorMessage = "Camp could not find scripts/build-stack.sh."
            return
        }
        let script = root.appendingPathComponent("scripts/build-stack.sh")
        installing = true
        installLog = ""
        errorMessage = nil
        Task.detached {
            let status = Shell.stream(executable: "/bin/bash", arguments: [script.path]) { chunk in
                Task { @MainActor in
                    self.installLog.append(chunk)
                }
            }
            await MainActor.run {
                self.installing = false
                self.stackInstalled = StackLayout.installed
                if status != 0 {
                    self.errorMessage = "The stack build stopped before it finished."
                } else {
                    self.notice = "Stack installed."
                    self.refreshVersions()
                }
            }
        }
    }

    func openSite() {
        open(URL(string: "http://127.0.0.1:\(settings.apachePort)/"))
    }

    func openAdmin() {
        open(URL(string: "http://127.0.0.1:\(settings.apachePort)/phpmyadmin/"))
    }

    func openAdmin(database: String) {
        var components = URLComponents(string: "http://127.0.0.1:\(settings.apachePort)/phpmyadmin/index.php")
        components?.queryItems = [
            URLQueryItem(name: "route", value: "/database/structure"),
            URLQueryItem(name: "db", value: database),
        ]
        open(components?.url)
    }

    func revealWebRoot() {
        let url = activeProject?.htdocsUrl ?? StackLayout.htdocs
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func revealProjectFolder() {
        let url = activeProject?.rootUrl ?? StackLayout.dataRoot
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openConfig(_ name: String) {
        NSWorkspace.shared.open(StackLayout.conf.appendingPathComponent(name))
    }

    func copyDatabasePassword() {
        copy(CredentialStore.get(account: CredentialStore.databaseAccount))
    }

    func copyFTPPassword() {
        copy(CredentialStore.get(account: CredentialStore.ftpAccount))
    }

    var databasePassword: String {
        CredentialStore.get(account: CredentialStore.databaseAccount) ?? ""
    }

    var ftpPassword: String {
        CredentialStore.get(account: CredentialStore.ftpAccount) ?? ""
    }

    func copy(_ value: String?) {
        guard let value, !value.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        notice = "Copied."
    }

    private func open(_ url: URL?) {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }

    func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        notice = nil
        Task {
            do {
                try await work()
            } catch {
                errorMessage = error.localizedDescription
            }
            busy = false
            refresh()
            refreshLogs()
        }
    }
}
