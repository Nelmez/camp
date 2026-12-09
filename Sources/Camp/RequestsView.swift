import AppKit
import CampCore
import SwiftUI

/// Live list of PHP requests with their headers, timing and SQL.
struct RequestsView: View {
    @EnvironmentObject private var model: CampModel
    @State private var selection: InspectedRequest.ID?
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !model.inspectorEnabled && model.inspectedRequests.isEmpty {
                explainer
            } else {
                VSplitView {
                    table
                        .frame(minHeight: 160)
                    detail
                        .frame(minHeight: 160)
                }
            }
        }
        .padding(20)
        .onAppear { model.refreshRequests(force: true) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Toggle("Record PHP requests", isOn: Binding(
                get: { model.inspectorEnabled },
                set: { model.setRequestInspector($0) }
            ))
            .toggleStyle(.switch)
            .disabled(model.busy)
            Spacer()
            TextField("Filter by path, method or status", text: $filter)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
            Button("Clear") {
                selection = nil
                model.clearRequests()
            }
            .disabled(model.inspectedRequests.isEmpty)
        }
    }

    private var explainer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("See every PHP request to your sites, with its headers, timing and the SQL it ran.")
            Text("Turning this on adds a small script before each PHP page and turns on MariaDB's general query log, then restarts Apache and MariaDB. It slows pages down a little and the logs grow while it is on, so turn it off when you're done. Authorization headers are hidden. phpMyAdmin requests are not recorded.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: 560, alignment: .leading)
    }

    private var filtered: [InspectedRequest] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return model.inspectedRequests }
        return model.inspectedRequests.filter { request in
            request.uri.lowercased().contains(query)
                || request.method.lowercased() == query
                || String(request.status) == query
        }
    }

    private var table: some View {
        Table(filtered, selection: $selection) {
            TableColumn("Time") { request in
                Text(request.startDate.formatted(date: .omitted, time: .standard))
                    .monospacedDigit()
            }
            .width(min: 70, ideal: 80)
            TableColumn("Method") { request in
                Text(request.method)
            }
            .width(min: 50, ideal: 60)
            TableColumn("Path") { request in
                Text(request.path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(request.uri)
            }
            TableColumn("Status") { request in
                Text(String(request.status))
                    .monospacedDigit()
                    .foregroundStyle(statusColor(request))
            }
            .width(min: 45, ideal: 50)
            TableColumn("Time taken") { request in
                Text(request.formattedDuration).monospacedDigit()
            }
            .width(min: 60, ideal: 75)
            TableColumn("SQL") { request in
                Text(request.queries.isEmpty ? "—" : String(request.queries.count))
                    .monospacedDigit()
            }
            .width(min: 35, ideal: 45)
            TableColumn("Memory") { request in
                Text(request.memoryPeak.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory) } ?? "—")
                    .monospacedDigit()
            }
            .width(min: 55, ideal: 70)
        }
    }

    private func statusColor(_ request: InspectedRequest) -> Color {
        if request.status >= 500 || request.error != nil { return .red }
        if request.status >= 400 { return .orange }
        return .primary
    }

    @ViewBuilder
    private var detail: some View {
        if let id = selection, let request = model.inspectedRequests.first(where: { $0.id == id }) {
            RequestDetail(request: request)
        } else {
            Text(model.inspectedRequests.isEmpty ? "Waiting for requests…" : "Select a request to see its details.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct RequestDetail: View {
    let request: InspectedRequest

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("\(request.method) \(request.uri)")
                    .font(.system(.headline, design: .monospaced))
                    .textSelection(.enabled)
                if let error = request.error {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    row("Status", String(request.status))
                    row("Time taken", request.formattedDuration)
                    row("Started", request.startDate.formatted(date: .abbreviated, time: .standard))
                    if let host = request.host { row("Host", host) }
                    if let script = request.script { row("Script", script) }
                    if let remote = request.remote { row("Client", remote) }
                    if let pid = request.pid { row("Apache process", String(pid)) }
                }
                section("SQL (\(request.queries.count))") {
                    if request.queries.isEmpty {
                        Text("No queries were matched to this request. Camp matches the database connections a request opens, so persistent connections don't show up here.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(request.queries.enumerated()), id: \.offset) { index, sql in
                            HStack(alignment: .top, spacing: 8) {
                                Text("\(index + 1)")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, alignment: .trailing)
                                Text(sql)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.system(.caption, design: .monospaced))
                        }
                        Button("Copy all SQL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(request.queries.joined(separator: ";\n") + ";", forType: .string)
                        }
                    }
                }
                section("Request headers") {
                    headerList(request.requestHeaders.sorted { $0.key.lowercased() < $1.key.lowercased() }.map { "\($0.key): \($0.value)" })
                }
                section("Response headers") {
                    headerList(request.responseHeaders)
                }
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }

    @ViewBuilder
    private func headerList(_ lines: [String]) -> some View {
        if lines.isEmpty {
            Text("None").foregroundStyle(.secondary)
        } else {
            Text(lines.joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
        }
    }
}
