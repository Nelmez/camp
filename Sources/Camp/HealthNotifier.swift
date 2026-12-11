import CampCore
import Foundation
import UserNotifications

/// Posts a macOS notification when a health alert starts.
enum HealthNotifier {
    static func post(_ alerts: [HealthAlert]) {
        // UNUserNotificationCenter traps outside an app bundle, for example
        // when Camp runs straight from `swift run`.
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return }
        let items = alerts.map { (id: $0.id, title: "Camp: \($0.service.title)", body: $0.message) }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            for item in items {
                let content = UNMutableNotificationContent()
                content.title = item.title
                content.body = item.body
                content.sound = .default
                center.add(UNNotificationRequest(identifier: "camp-health-\(item.id)", content: content, trigger: nil))
            }
        }
    }
}
