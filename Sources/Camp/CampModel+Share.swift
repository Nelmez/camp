import AppKit
import CampCore
import Foundation
import SystemConfiguration

/// Camp Share: turning the LAN server on and off, and managing share links.
/// The server only exists while `share.enabled` is true.
extension CampModel {
    func makeShareServer() -> ShareServer {
        let server = ShareServer(store: shareStore)
        server.onStatusChange = { [weak self] status in
            Task { @MainActor in self?.shareStatusChanged(status) }
        }
        return server
    }

    func startShareIfEnabled() {
        refreshShareLinks()
        guard share.enabled else { return }
        startShareServer()
    }

    /// The Settings toggle. Off stops the server at once.
    func setShareEnabled(_ enabled: Bool) {
        var draft = share
        draft.enabled = enabled
        if enabled {
            do {
                draft = try draft.validated(against: settings)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        share = draft
        share.save()
        if enabled {
            startShareServer()
            notice = "Camp Share is on for this network."
        } else {
            shareServer.stop()
            notice = "Camp Share is off. Nothing is listening."
        }
        validateCurrentSection()
    }

    func applyShareSettings() {
        do {
            share = try share.validated(against: settings)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        share.save()
        if share.enabled {
            startShareServer()
        }
        notice = "Camp Share settings saved."
    }

    func chooseShareDropFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = share.dropFolder
        panel.prompt = "Use Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        share.dropFolderPath = url.path
        applyShareSettings()
    }

    func revealShareDropFolder() {
        try? FileManager.default.createDirectory(at: share.dropFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([share.dropFolder])
    }

    private func startShareServer() {
        guard share.enabled else { return }
        guard let host = LANAddress.preferred() else {
            shareServer.stop(reason: "This Mac is not on a Wi-Fi or Ethernet network. Camp Share will start when it joins one.")
            return
        }
        let config = ShareServer.Configuration(
            host: host,
            port: share.port,
            dropFolder: share.dropFolder,
            displayName: (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "this Mac"
        )
        do {
            try shareServer.start(config)
        } catch {
            shareStatus = .failed(error.localizedDescription)
        }
    }

    private func shareStatusChanged(_ status: ShareServer.Status) {
        shareStatus = status
        shareBaseURL = shareServer.baseURL
        shareDropURL = shareServer.dropURL
    }

    /// Called from the 2-second refresh loop. Restarts the server when the
    /// Mac's LAN address changes (new Wi-Fi network) and tidies old links.
    func refreshShare() {
        guard share.enabled else { return }
        refreshShareLinks()
        let current = LANAddress.preferred()
        let bound = shareServer.configuration?.host
        switch shareServer.status {
        case .running:
            if current != bound { startShareServer() }
        case .failed:
            // A failure on the same address (say, the port is taken) waits
            // for the person to change settings instead of retrying forever.
            if current != nil, bound == nil || current != bound { startShareServer() }
        case .stopped:
            if current != nil { startShareServer() }
        case .starting:
            break
        }
    }

    func refreshShareLinks() {
        let store = shareStore
        Task.detached {
            store.pruneInactive()
            let links = store.all
            await MainActor.run { self.shareLinks = links }
        }
    }

    func shareURL(for link: CampCore.ShareLink) -> URL? {
        shareServer.url(for: link)
    }

    func chooseFileToShare() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Share"
        panel.message = "Folders are zipped when the link is made."
        return panel.runModal() == .OK ? panel.url : nil
    }

    func createShareLink(for source: URL, expiry: ShareExpiry, maxDownloads: Int?, password: String?) {
        let store = shareStore
        run {
            let link = try await Task.detached {
                try store.create(for: source, expiry: expiry, maxDownloads: maxDownloads, password: password)
            }.value
            self.refreshShareLinks()
            let url = self.shareURL(for: link)
            self.lastShareLinkURL = url
            self.copy(url?.absoluteString)
            self.notice = "Link for \(link.name) copied."
        }
    }

    func removeShareLink(_ link: CampCore.ShareLink) {
        let store = shareStore
        run {
            try await Task.detached { try store.remove(id: link.id) }.value
            if self.lastShareLinkURL == self.shareURL(for: link) { self.lastShareLinkURL = nil }
            self.refreshShareLinks()
            self.notice = "Link removed."
        }
    }

    func copyShareLink(_ link: CampCore.ShareLink) {
        copy(shareURL(for: link)?.absoluteString)
    }

    func copyShareDropAddress() {
        copy(shareDropURL?.absoluteString)
    }
}
