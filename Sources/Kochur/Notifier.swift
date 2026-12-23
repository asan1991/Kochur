import CopyCore
import UserNotifications

@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var onScreenshot: (JobReport) -> Void = { _ in }
    var onOpen: (JobReport) -> Void = { _ in }

    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Кнопка одна, поэтому macOS показывает её сразу, а не прячет в меню «Параметры».
        let button = UNNotificationAction(identifier: "screenshot", title: "Сделать скриншот")
        center.setNotificationCategories([UNNotificationCategory(identifier: "done", actions: [button], intentIdentifiers: [])])
    }

    /// Разрешение спрашивается, только если уведомления включены в настройках.
    func askPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, error in
            if let error { NSLog("Уведомления недоступны: \(error.localizedDescription)") }
        }
    }

    func show(_ report: JobReport, sound: Bool) {
        let content = UNMutableNotificationContent()
        content.title = report.headline
        content.body = report.details
        content.sound = sound ? .default : nil
        if report.canSnapshot { content.categoryIdentifier = "done" }
        // Отчёт едет внутри уведомления: кнопка сработает, даже если программу успели перезапустить.
        if let data = try? JSONEncoder().encode(report) { content.userInfo = ["report": data] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { error in
            if let error { NSLog("Не удалось показать уведомление: \(error.localizedDescription)") }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void
    ) { done(notification.request.content.sound == nil ? [.banner, .list] : [.banner, .list, .sound]) }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler done: @escaping () -> Void
    ) {
        let action = response.actionIdentifier
        let data = response.notification.request.content.userInfo["report"] as? Data
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let data, let report = try? JSONDecoder().decode(JobReport.self, from: data) {
                    if action == "screenshot" { self.onScreenshot(report) }
                    if action == UNNotificationDefaultActionIdentifier { self.onOpen(report) }
                }
                done()
            }
        }
    }
}
