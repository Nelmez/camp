import CampCore
import Charts
import SwiftUI

/// Live CPU and memory graphs per service, MariaDB's slow queries, and the
/// limits that raise an alert.
struct HealthView: View {
    @EnvironmentObject private var model: CampModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !model.healthAlerts.isEmpty {
                    alerts
                }
                ForEach(visibleServices) { service in
                    ServiceHealthCard(service: service)
                }
                SlowQueriesCard()
                ThresholdsCard()
            }
            .padding(20)
        }
    }

    private var visibleServices: [CampService] {
        guard let project = model.activeProject else { return CampService.allCases }
        return CampService.allCases.filter { service in
            switch service {
            case .apache: return project.features.apache
            case .mariadb: return project.features.mariadb
            case .proftpd: return project.features.ftp
            }
        }
    }

    private var alerts: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.healthAlerts) { alert in
                Label(alert.message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct ServiceHealthCard: View {
    @EnvironmentObject private var model: CampModel
    let service: CampService

    var body: some View {
        let samples = model.health.samples(for: service)
        GroupBox {
            if model.status(for: service) != .running {
                Text("Stopped")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else if samples.count < 2 {
                Text("Collecting samples…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                HStack(alignment: .top, spacing: 16) {
                    chart(
                        title: "CPU",
                        samples: samples,
                        value: \.cpuPercent,
                        limit: model.thresholds.cpuPercent,
                        unit: "%"
                    )
                    chart(
                        title: "Memory",
                        samples: samples,
                        value: \.memoryMB,
                        limit: model.thresholds.memoryMB,
                        unit: "MB"
                    )
                }
            }
        } label: {
            HStack {
                Text(service.title).font(.headline)
                Spacer()
                if let metrics = model.metrics(for: service) {
                    Text(metrics.summary)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func chart(
        title: String,
        samples: [HealthSample],
        value: KeyPath<HealthSample, Double>,
        limit: Double,
        unit: String
    ) -> some View {
        let peak = samples.map { $0[keyPath: value] }.max() ?? 0
        // Show the alert line only once the graph gets close to it, so a
        // quiet service still has a readable scale.
        let showLimit = peak >= limit * 0.5
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Chart {
                ForEach(samples) { sample in
                    AreaMark(
                        x: .value("Time", sample.date),
                        y: .value(title, sample[keyPath: value])
                    )
                    .foregroundStyle(Color.accentColor.opacity(0.15))
                    LineMark(
                        x: .value("Time", sample.date),
                        y: .value(title, sample[keyPath: value])
                    )
                    .foregroundStyle(Color.accentColor)
                }
                if showLimit {
                    RuleMark(y: .value("Limit", limit))
                        .foregroundStyle(.orange)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { mark in
                    AxisGridLine()
                    AxisValueLabel {
                        if let number = mark.as(Double.self) {
                            Text("\(Int(number)) \(unit)")
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute().second())
                }
            }
            .frame(height: 120)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct SlowQueriesCard: View {
    @EnvironmentObject private var model: CampModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if model.slowQueries.isEmpty {
                    Text("No queries slower than \(Int(SlowQueryLog.thresholdSeconds)) s logged.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Table(newestFirst) {
                        TableColumn("Time") { query in
                            Text(query.date.map { $0.formatted(date: .omitted, time: .standard) } ?? "—")
                                .monospacedDigit()
                        }
                        .width(min: 70, ideal: 80)
                        TableColumn("Duration") { query in
                            Text(query.formattedDuration).monospacedDigit()
                        }
                        .width(min: 60, ideal: 70)
                        TableColumn("Rows read") { query in
                            Text(query.rowsExamined.formatted()).monospacedDigit()
                        }
                        .width(min: 60, ideal: 80)
                        TableColumn("Database") { query in
                            Text(query.schema ?? "—")
                        }
                        .width(min: 60, ideal: 90)
                        TableColumn("Query") { query in
                            Text(query.sql)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(2)
                                .help(query.sql)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(height: 220)
                }
                HStack {
                    Button("Open slow log") { model.openSlowQueryLog() }
                    Button("Clear") { model.clearSlowQueries() }
                        .disabled(model.slowQueries.isEmpty)
                }
            }
        } label: {
            Text("Slow queries").font(.headline)
        }
    }

    private var newestFirst: [SlowQuery] {
        Array(model.slowQueries.suffix(200).reversed())
    }
}

private struct ThresholdsCard: View {
    @EnvironmentObject private var model: CampModel

    var body: some View {
        GroupBox {
            Form {
                LabeledContent("CPU above") {
                    HStack {
                        TextField("", value: $model.thresholds.cpuPercent, format: .number)
                            .frame(width: 60)
                        Text("% for")
                        Stepper(
                            "\(model.thresholds.sustainedSamples * 2) s",
                            value: $model.thresholds.sustainedSamples,
                            in: 1...60
                        )
                    }
                }
                LabeledContent("Memory above") {
                    HStack {
                        TextField("", value: $model.thresholds.memoryMB, format: .number)
                            .frame(width: 80)
                        Text("MB")
                    }
                }
                LabeledContent("Slow queries") {
                    HStack {
                        Stepper("\(model.thresholds.slowQueries) or more", value: $model.thresholds.slowQueries, in: 1...100)
                        Text("in \(Int(model.thresholds.slowQueryWindow / 60)) min")
                    }
                }
                Toggle("Show a notification when an alert starts", isOn: $model.thresholds.notify)
                Text("CPU is summed over a service's processes, so 100% is one full core.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .formStyle(.columns)
        } label: {
            Text("Alerts").font(.headline)
        }
    }
}
