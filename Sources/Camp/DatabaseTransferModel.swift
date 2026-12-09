import AppKit
import CampCore
import Foundation
import UniformTypeIdentifiers

/// A dump the user picked or dropped, waiting for them to choose a target.
struct DatabaseImportRequest: Identifiable {
    let id = UUID()
    let file: DumpFile
    var entry: String?
    var preview: DumpPreview
}

/// The running or last finished import or export.
struct DatabaseTransferState: Equatable {
    enum Kind {
        case importing
        case exporting
    }

    var kind: Kind
    var title: String
    var progress: DatabaseTransferProgress?
    var finished = false
    var error: String?
    var result: String?
    /// The database to open in phpMyAdmin after an import.
    var database: String?

    var running: Bool { !finished }
    var succeeded: Bool { finished && error == nil }
}

extension CampModel {
    static let sqlType = UTType(filenameExtension: "sql") ?? .plainText

    var transferRunning: Bool { transfer?.running == true }

    func refreshDatabases() {
        guard activeProject?.features.mariadb == true, mariadb == .running else {
            databases = []
            return
        }
        Task.detached {
            let list = (try? MariaDBClient().userDatabases()) ?? []
            await MainActor.run { self.databases = list }
        }
    }

    func chooseImportFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.sqlType, .gzip, .zip, .plainText]
        panel.allowsOtherFileTypes = true
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a .sql, .sql.gz or .zip file to import into MariaDB."
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        beginImport(url)
    }

    /// Reads the file's first megabyte off the main thread, then shows the
    /// import sheet.
    func beginImport(_ url: URL) {
        guard !transferRunning else {
            notice = "Wait for the current import or export to finish."
            return
        }
        guard activeProject?.features.mariadb == true else {
            errorMessage = "MariaDB is turned off for this project. Turn it on in Project Settings first."
            return
        }
        errorMessage = nil
        refreshDatabases()
        Task.detached {
            do {
                let file = try DumpFile.open(url)
                let entry = file.zipEntries.first
                let preview = file.preview(entry: entry)
                await MainActor.run {
                    self.transfer = nil
                    self.importRequest = DatabaseImportRequest(file: file, entry: entry?.name, preview: preview)
                }
            } catch {
                await MainActor.run { self.errorMessage = error.localizedDescription }
            }
        }
    }

    func preview(of file: DumpFile, entry: String?) async -> DumpPreview {
        await Task.detached {
            file.preview(entry: file.zipEntries.first { $0.name == entry })
        }.value
    }

    func startImport(_ request: DatabaseImportRequest, options: DatabaseImportOptions) {
        guard !transferRunning else { return }
        let job = DatabaseTransferJob()
        transferJob = job
        var state = DatabaseTransferState(kind: .importing, title: "Importing \(request.file.fileName)…")
        if case .database(let name) = options.target { state.database = name }
        transfer = state
        let snapshot = settings
        Task.detached {
            let transfer = DatabaseTransfer(settings: snapshot)
            var message: String?
            var failure: String?
            var imported: [String] = []
            do {
                await MainActor.run { self.transfer?.title = "Starting MariaDB…" }
                try transfer.prepare()
                await MainActor.run { self.transfer?.title = "Importing \(request.file.fileName)…" }
                let result = try transfer.importDump(request.file, options: options, job: job) { progress in
                    Task { @MainActor in
                        if self.transfer?.running == true { self.transfer?.progress = progress }
                    }
                }
                imported = result.databases
                let seconds = max(1, Int(result.duration.rounded()))
                let target = imported.isEmpty ? "" : " into \(imported.joined(separator: ", "))"
                message = "Imported \(request.file.fileName)\(target) in \(seconds) s."
            } catch {
                failure = error.localizedDescription
            }
            let resultMessage = message
            let errorText = failure
            let databases = imported
            await MainActor.run {
                self.transfer?.finished = true
                self.transfer?.result = resultMessage
                self.transfer?.error = errorText
                if self.transfer?.database == nil { self.transfer?.database = databases.first }
                self.transferJob = nil
                self.refresh()
                self.refreshDatabases()
            }
        }
    }

    func exportDatabase(_ name: String) {
        guard !transferRunning else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = DatabaseTransfer.exportFileName(database: name)
        panel.canCreateDirectories = true
        panel.message = "Save a copy of “\(name)”. End the name with .sql.gz to compress it."
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let job = DatabaseTransferJob()
        transferJob = job
        transfer = DatabaseTransferState(kind: .exporting, title: "Exporting \(name)…", database: name)
        let snapshot = settings
        Task.detached {
            let transfer = DatabaseTransfer(settings: snapshot)
            var message: String?
            var failure: String?
            do {
                try transfer.prepare()
                try transfer.export(name, to: url, job: job) { progress in
                    Task { @MainActor in
                        if self.transfer?.running == true { self.transfer?.progress = progress }
                    }
                }
                message = "Exported “\(name)” to \(url.lastPathComponent)."
            } catch {
                failure = error.localizedDescription
            }
            let resultMessage = message
            let errorText = failure
            await MainActor.run {
                self.transfer?.finished = true
                self.transfer?.result = resultMessage
                self.transfer?.error = errorText
                self.transferJob = nil
                if errorText == nil {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                self.refresh()
            }
        }
    }

    func cancelTransfer() {
        transferJob?.cancel()
    }
}
