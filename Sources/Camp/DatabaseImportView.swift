import CampCore
import SwiftUI

/// The "Import and export" part of the Database pane.
struct DatabaseTransferSection: View {
    @EnvironmentObject private var model: CampModel
    @State private var exportName: String?

    var body: some View {
        Section("Import and export") {
            DatabaseDropZone()
            LabeledContent("Export") {
                if model.mariadb != .running {
                    Text("Start MariaDB to export a database.")
                        .foregroundStyle(.secondary)
                } else if model.databases.isEmpty {
                    Text("No databases yet.")
                        .foregroundStyle(.secondary)
                } else {
                    HStack {
                        Picker("Database", selection: $exportName) {
                            ForEach(model.databases, id: \.self) { name in
                                Text(name).tag(Optional(name))
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 240)
                        Button("Export…") {
                            if let exportName { model.exportDatabase(exportName) }
                        }
                        .disabled(exportName == nil || model.transferRunning)
                    }
                }
            }
            if let transfer = model.transfer, transfer.kind == .exporting {
                TransferStatusView(transfer: transfer)
            }
        }
        .onAppear {
            model.refreshDatabases()
            selectDefault()
        }
        .onChange(of: model.mariadb) { _, _ in model.refreshDatabases() }
        .onChange(of: model.databases) { _, _ in selectDefault() }
    }

    private func selectDefault() {
        if let exportName, model.databases.contains(exportName) { return }
        exportName = model.databases.first
    }
}

struct DatabaseDropZone: View {
    @EnvironmentObject private var model: CampModel
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 24))
                .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
            Text("Drop a .sql, .sql.gz or .zip file here")
                .font(.headline)
            Text("Camp streams it straight into MariaDB, so large files work too. phpMyAdmin is still there for everything else.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Choose File…") { model.chooseImportFile() }
                .disabled(model.transferRunning)
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(targeted ? Color.accentColor.opacity(0.08) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    targeted ? Color.accentColor : Color.secondary.opacity(0.4),
                    style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                )
        )
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return false }
            model.beginImport(url)
            return true
        } isTargeted: { targeted = $0 }
    }
}

/// Progress, result or error of an import or export.
struct TransferStatusView: View {
    @EnvironmentObject private var model: CampModel
    let transfer: DatabaseTransferState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if transfer.running {
                Text(transfer.title)
                    .font(.callout)
                if let fraction = transfer.progress?.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
                HStack {
                    if let progress = transfer.progress {
                        Text(progressText(progress))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Cancel") { model.cancelTransfer() }
                }
            } else if let error = transfer.error {
                Label {
                    Text(error)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                }
            } else if let result = transfer.result {
                Label {
                    Text(result)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
        }
    }

    private func progressText(_ progress: DatabaseTransferProgress) -> String {
        if let fraction = progress.fraction {
            return "\(Int(fraction * 100))% · \(progress.summary)"
        }
        return progress.summary + " written"
    }
}

struct ImportDatabaseSheet: View {
    private enum Mode: Hashable {
        case database
        case asInFile
    }

    @EnvironmentObject private var model: CampModel
    @Environment(\.dismiss) private var dismiss

    let request: DatabaseImportRequest
    @State private var entry: String?
    @State private var preview: DumpPreview
    @State private var mode: Mode
    @State private var name: String
    @State private var replace = false

    init(request: DatabaseImportRequest) {
        self.request = request
        _entry = State(initialValue: request.entry)
        _preview = State(initialValue: request.preview)
        _name = State(initialValue: request.preview.suggestedName)
        _mode = State(initialValue: request.preview.databases.count > 1 ? .asInFile : .database)
    }

    private var transfer: DatabaseTransferState? {
        model.transfer?.kind == .importing ? model.transfer : nil
    }

    private var running: Bool { transfer?.running == true }
    private var succeeded: Bool { transfer?.succeeded == true }

    private var exists: Bool {
        model.databases.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    private var nameError: String? {
        do {
            try DatabaseName.validate(name)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var canImport: Bool {
        !running && (mode == .asInFile || nameError == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import Database")
                .font(.title2)
                .bold()

            HStack(spacing: 10) {
                Image(systemName: request.file.format == .plain ? "doc.text" : "doc.zipper")
                    .font(.system(size: 26))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.file.fileName)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(fileDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if request.file.zipEntries.count > 1 {
                Picker("File in the archive", selection: $entry) {
                    ForEach(request.file.zipEntries, id: \.name) { item in
                        Text(item.name).tag(Optional(item.name))
                    }
                }
                .disabled(running || succeeded)
                .onChange(of: entry) { _, newValue in
                    Task {
                        let updated = await model.preview(of: request.file, entry: newValue)
                        preview = updated
                        name = updated.suggestedName
                    }
                }
            }

            if !preview.looksLikeUTF8 {
                Label(
                    "This file does not look like UTF-8 text. If letters like ą, ę or ł come out wrong, save the file as UTF-8 in a text editor and import it again.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            if !preview.databases.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("The file names \(preview.databases.count == 1 ? "the database" : "the databases") \(preview.databases.joined(separator: ", ")).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("Import", selection: $mode) {
                        Text("Into one database I choose").tag(Mode.database)
                        Text("Use the databases named in the file").tag(Mode.asInFile)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .disabled(running || succeeded)
                }
            }

            if mode == .database {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("Database name", text: $name)
                            .textFieldStyle(.roundedBorder)
                        if !model.databases.isEmpty {
                            Menu("Existing") {
                                ForEach(model.databases, id: \.self) { database in
                                    Button(database) { name = database }
                                }
                            }
                            .fixedSize()
                        }
                    }
                    .disabled(running || succeeded)
                    if let nameError {
                        Text(nameError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if exists {
                        Text("“\(name)” already exists. The file's tables are added to it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Toggle("Replace the database's contents", isOn: $replace)
                            .disabled(running || succeeded)
                        if replace {
                            Text("Everything in “\(name)” is deleted before the import starts.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    } else {
                        Text("Camp creates “\(name)” (utf8mb4) for this import.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("The file's own CREATE DATABASE and USE lines decide where its tables go.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let transfer {
                TransferStatusView(transfer: transfer)
            }

            HStack {
                Spacer()
                if running {
                    Button("Cancel Import") { model.cancelTransfer() }
                } else if succeeded {
                    if model.activeProject?.features.phpMyAdmin == true, let database = transfer?.database {
                        Button("Open in phpMyAdmin") { model.openAdmin(database: database) }
                    }
                    Button("Done") { close() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { close() }
                        .keyboardShortcut(.cancelAction)
                    Button(transfer?.error == nil ? "Import" : "Try Again") { startImport() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canImport)
                }
            }
        }
        .padding(24)
        .frame(width: 500)
        .interactiveDismissDisabled(running)
        .onAppear { model.refreshDatabases() }
    }

    private var fileDetail: String {
        switch request.file.format {
        case .gzip: return "\(request.file.formattedSize), gzip-compressed SQL"
        case .zip: return "\(request.file.formattedSize), ZIP archive"
        default: return "\(request.file.formattedSize), SQL"
        }
    }

    private func startImport() {
        let target: DatabaseImportTarget = mode == .asInFile ? .asInFile : .database(name)
        let options = DatabaseImportOptions(
            target: target,
            replaceExisting: mode == .database && exists && replace,
            zipEntry: entry
        )
        model.startImport(request, options: options)
    }

    private func close() {
        if model.transfer?.kind == .importing && model.transfer?.running == false {
            model.transfer = nil
        }
        model.importRequest = nil
        dismiss()
    }
}
