import Foundation

/// One CPU and memory reading for a service.
package struct HealthSample: Equatable, Identifiable, Sendable {
    package var date: Date
    package var cpuPercent: Double
    package var memoryBytes: UInt64

    package var id: Date { date }

    package init(date: Date, cpuPercent: Double, memoryBytes: UInt64) {
        self.date = date
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }

    package var memoryMB: Double { Double(memoryBytes) / 1_048_576 }
}

/// Recent samples per service, oldest first. Camp samples every two seconds,
/// so the default keeps about five minutes.
package struct HealthHistory: Equatable {
    package let capacity: Int
    package private(set) var samples: [CampService: [HealthSample]] = [:]

    package init(capacity: Int = 150) {
        self.capacity = max(1, capacity)
    }

    /// Adds a reading for every running service. A stopped service's history
    /// is dropped, so its graph starts fresh after the next start.
    package mutating func record(_ metrics: [CampService: ServiceMetrics], at date: Date = Date()) {
        for service in CampService.allCases {
            guard let reading = metrics[service] else {
                samples[service] = nil
                continue
            }
            var list = samples[service] ?? []
            list.append(HealthSample(date: date, cpuPercent: reading.cpuPercent, memoryBytes: reading.memoryBytes))
            if list.count > capacity {
                list.removeFirst(list.count - capacity)
            }
            samples[service] = list
        }
    }

    package func samples(for service: CampService) -> [HealthSample] {
        samples[service] ?? []
    }

    /// The newest `count` samples, or nil when there are not that many yet.
    package func latest(_ count: Int, for service: CampService) -> ArraySlice<HealthSample>? {
        let list = samples(for: service)
        guard count > 0, list.count >= count else { return nil }
        return list.suffix(count)
    }

    package func peakMemory(for service: CampService) -> UInt64 {
        samples(for: service).map(\.memoryBytes).max() ?? 0
    }
}

/// When Camp warns about a service. Stored in UserDefaults on its own key so
/// older settings keep decoding.
package struct HealthThresholds: Codable, Equatable {
    /// Sustained CPU, summed over the service's processes (100 = one core).
    package var cpuPercent: Double
    /// How many samples in a row have to be over the CPU limit.
    package var sustainedSamples: Int
    package var memoryMB: Double
    /// Slow queries within `slowQueryWindow` that raise an alert.
    package var slowQueries: Int
    package var slowQueryWindow: TimeInterval
    package var notify: Bool

    package static let standard = HealthThresholds(
        cpuPercent: 80,
        sustainedSamples: 5,
        memoryMB: 1024,
        slowQueries: 5,
        slowQueryWindow: 300,
        // Off by default: optional features that act on their own stay off
        // until someone turns them on in Settings.
        notify: false
    )

    package static let storageKey = "healthThresholds"

    package static func load(from defaults: UserDefaults = .standard) -> HealthThresholds {
        guard let data = defaults.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(HealthThresholds.self, from: data) else {
            return .standard
        }
        return value
    }

    package func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

package struct HealthAlert: Equatable, Identifiable, Sendable {
    package enum Kind: String, Sendable {
        case cpu
        case memory
        case slowQueries
    }

    package var service: CampService
    package var kind: Kind
    package var message: String

    package var id: String { "\(service.rawValue)-\(kind.rawValue)" }
}

package enum HealthMonitor {
    package static func alerts(
        history: HealthHistory,
        slowQueries: [SlowQuery],
        thresholds: HealthThresholds,
        now: Date = Date()
    ) -> [HealthAlert] {
        var alerts: [HealthAlert] = []
        for service in CampService.allCases {
            if let recent = history.latest(thresholds.sustainedSamples, for: service),
               recent.allSatisfy({ $0.cpuPercent >= thresholds.cpuPercent }) {
                let average = recent.map(\.cpuPercent).reduce(0, +) / Double(recent.count)
                let seconds = Int((recent.last!.date.timeIntervalSince(recent.first!.date)).rounded())
                alerts.append(HealthAlert(
                    service: service,
                    kind: .cpu,
                    message: "\(service.title) has used \(Int(average.rounded()))% CPU for \(max(seconds, 1)) seconds."
                ))
            }
            if let last = history.samples(for: service).last, last.memoryMB >= thresholds.memoryMB {
                let used = ByteCountFormatter.string(fromByteCount: Int64(last.memoryBytes), countStyle: .memory)
                alerts.append(HealthAlert(
                    service: service,
                    kind: .memory,
                    message: "\(service.title) is using \(used) of memory."
                ))
            }
        }
        let since = now.addingTimeInterval(-thresholds.slowQueryWindow)
        let recentSlow = slowQueries.filter { ($0.date ?? .distantPast) >= since }
        if thresholds.slowQueries > 0 && recentSlow.count >= thresholds.slowQueries {
            let minutes = max(1, Int((thresholds.slowQueryWindow / 60).rounded()))
            let slowest = recentSlow.map(\.queryTime).max() ?? 0
            alerts.append(HealthAlert(
                service: .mariadb,
                kind: .slowQueries,
                message: "MariaDB logged \(recentSlow.count) slow queries in the last \(minutes) min (slowest \(String(format: "%.1f", slowest)) s)."
            ))
        }
        return alerts
    }

    /// Alerts in `current` that were not raised last time, to notify once per episode.
    package static func newAlerts(_ current: [HealthAlert], since previous: [HealthAlert]) -> [HealthAlert] {
        let old = Set(previous.map(\.id))
        return current.filter { !old.contains($0.id) }
    }
}
