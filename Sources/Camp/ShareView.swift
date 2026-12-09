import AppKit
import CampCore
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The Share section: drop folder QR code and share links. Only in the
/// sidebar while Camp Share is turned on in Settings.
struct ShareView: View {
    @EnvironmentObject private var model: CampModel
    @State private var pendingSource: ShareSource?

    var body: some View {
        Form {
            Section("Drop folder") {
                LabeledContent("Status") {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(model.shareStatus == .running ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 8, height: 8)
                        Text(statusText)
                            .foregroundStyle(.secondary)
                    }
                }
                if let dropURL = model.shareDropURL, let base = model.shareBaseURL {
                    HStack(alignment: .top, spacing: 20) {
                        QRCodeView(text: dropURL.absoluteString)
                            .frame(width: 168, height: 168)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Scan with a phone on the same Wi-Fi, or open the address on another computer. Files sent from there land in the drop folder, and files you put in the folder can be downloaded.")
                                .fixedSize(horizontal: false, vertical: true)
                            Text(base.absoluteString)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                            Text("The QR code carries an access key that changes each time Camp Share starts.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            HStack {
                                Button("Copy address with key") { model.copyShareDropAddress() }
                                Button("Reveal folder") { model.revealShareDropFolder() }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                LabeledContent("Folder", value: model.share.dropFolderPath)
            }

            Section("Share links") {
                HStack {
                    Button("Share a file or folder…") {
                        pendingSource = model.chooseFileToShare().map(ShareSource.init)
                    }
                    if let project = model.activeProject {
                        Button("Share \(project.name) site files") {
                            pendingSource = ShareSource(url: project.htdocsUrl)
                        }
                    }
                }
                .disabled(model.busy || model.shareStatus != .running)
                if let url = model.lastShareLinkURL {
                    HStack(alignment: .top, spacing: 16) {
                        QRCodeView(text: url.absoluteString)
                            .frame(width: 120, height: 120)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("New link, copied to the clipboard")
                                .font(.headline)
                            Text(url.absoluteString)
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
                if model.shareLinks.isEmpty {
                    Text("No links yet. Links work for people on this network until they expire or run out of downloads.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.shareLinks) { link in
                        ShareLinkRow(link: link)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .sheet(item: $pendingSource) { source in
            NewShareLinkSheet(source: source.url)
        }
    }

    private var statusText: String {
        switch model.shareStatus {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running: return "On for this network"
        case .failed(let reason): return reason
        }
    }
}

/// A file or folder picked for a new link (drives the sheet).
struct ShareSource: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct ShareLinkRow: View {
    @EnvironmentObject private var model: CampModel
    let link: CampCore.ShareLink

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: link.requiresPassword ? "lock.fill" : "link")
                .foregroundStyle(.secondary)
                .help(link.requiresPassword ? "Password protected" : "No password")
            VStack(alignment: .leading, spacing: 2) {
                Text(link.name)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Copy link") { model.copyShareLink(link) }
                .disabled(model.shareStatus != .running)
            Button("Remove", role: .destructive) { model.removeShareLink(link) }
                .disabled(model.busy)
        }
    }

    private var detail: String {
        let expires = Date.RelativeFormatStyle(presentation: .named).format(link.expires)
        let downloads: String
        if let max = link.maxDownloads {
            downloads = "\(link.downloads) of \(max) downloads"
        } else {
            downloads = "\(link.downloads) download\(link.downloads == 1 ? "" : "s")"
        }
        return "Expires \(expires) · \(downloads)"
    }
}

struct NewShareLinkSheet: View {
    @EnvironmentObject private var model: CampModel
    @Environment(\.dismiss) private var dismiss
    let source: URL

    @State private var expiry: ShareExpiry = .oneDay
    @State private var limit = 0
    @State private var usePassword = false
    @State private var password = ""

    private let limits = [0, 1, 3, 5, 10, 25]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share \(source.lastPathComponent)")
                .font(.title2)
            if source.hasDirectoryPath {
                Text("Camp zips the folder now. Later changes to it are not in the link.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Form {
                Picker("Expires after", selection: $expiry) {
                    ForEach(ShareExpiry.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                Picker("Downloads", selection: $limit) {
                    ForEach(limits, id: \.self) { value in
                        Text(value == 0 ? "No limit" : "\(value)").tag(value)
                    }
                }
                Toggle("Require a password", isOn: $usePassword)
                if usePassword {
                    SecureField("Password", text: $password)
                }
            }
            Text("Anyone on this network with the link can download until it expires. Links stop working when Camp Share is off.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create link") {
                    model.createShareLink(
                        for: source,
                        expiry: expiry,
                        maxDownloads: limit == 0 ? nil : limit,
                        password: usePassword ? password : nil
                    )
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(usePassword && password.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}

/// Settings block for Camp Share. The toggle is the only way to start it.
struct ShareSettingsSection: View {
    @EnvironmentObject private var model: CampModel

    var body: some View {
        Section("Camp Share") {
            Toggle("Share files with devices on this network", isOn: Binding(
                get: { model.share.enabled },
                set: { model.setShareEnabled($0) }
            ))
            Text("Off by default. When on, Camp listens only on this Mac's Wi-Fi or Ethernet address, so phones and computers on the same network can use the drop folder and share links. When off, nothing listens.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            TextField("Share port", value: $model.share.port, format: .number.grouping(.never))
            LabeledContent("Drop folder") {
                HStack {
                    Text(model.share.dropFolderPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") { model.chooseShareDropFolder() }
                }
            }
            Button("Save Camp Share settings") { model.applyShareSettings() }
        }
    }
}

/// Renders a QR code with sharp pixels.
struct QRCodeView: View {
    let text: String

    var body: some View {
        if let image = Self.image(for: text) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(8)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("QR code for \(text)")
        } else {
            Text("QR code unavailable")
                .foregroundStyle(.secondary)
        }
    }

    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
