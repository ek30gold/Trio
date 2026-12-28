import CoreData
import Foundation
import UserNotifications

enum ScheduledAdjustmentKind {
    case override
    case tempTarget
}

/// A scheduled Override or Temp Target, copied out of Core Data so it can cross contexts.
struct ScheduledAdjustment: Equatable {
    let kind: ScheduledAdjustmentKind
    let objectID: NSManagedObjectID
    let name: String
    let start: Date
    let duration: Decimal
    let indefinite: Bool
}

protocol ScheduledAdjustmentNotifier {
    func notifyStarted(_ adjustment: ScheduledAdjustment) async
    func notifyMissed(_ adjustment: ScheduledAdjustment) async
    /// Makes the pending backup alerts match the adjustments that are still waiting to start.
    func syncBackupAlerts(for pending: [ScheduledAdjustment]) async
}

/// Tells the user what happened to a scheduled Override or Temp Target.
///
/// "Started" is only sent after the start has been saved. The backup alert covers the case where Trio is not running
/// at all: iOS delivers it once the grace period has passed, unless the start removed it first.
struct UserNotificationsScheduledAdjustmentNotifier: ScheduledAdjustmentNotifier {
    static let backupPrefix = "scheduledAdjustmentBackup-"
    /// Alerts from earlier versions, which announced a start whether or not it happened.
    static let retiredPrefixes = ["scheduledOverrideActivation-", "scheduledTempTargetActivation-"]

    /// Stable for as long as the row exists, also when its start is moved.
    static func backupIdentifier(for objectID: NSManagedObjectID) -> String {
        backupPrefix + objectID.uriRepresentation().absoluteString
    }

    /// The pending alerts to remove: retired ones, and backups for adjustments that no longer wait.
    static func staleIdentifiers(among existing: [String], keeping pending: [ScheduledAdjustment]) -> [String] {
        let current = Set(pending.map { backupIdentifier(for: $0.objectID) })
        return existing.filter { identifier in
            retiredPrefixes.contains { identifier.hasPrefix($0) } ||
                (identifier.hasPrefix(backupPrefix) && !current.contains(identifier))
        }
    }

    func notifyStarted(_ adjustment: ScheduledAdjustment) async {
        let center = UNUserNotificationCenter.current()
        let backup = Self.backupIdentifier(for: adjustment.objectID)
        center.removePendingNotificationRequests(withIdentifiers: [backup])
        center.removeDeliveredNotifications(withIdentifiers: [backup])

        await send(
            identifier: "scheduledAdjustmentStarted-\(UUID().uuidString)",
            title: adjustment.kind == .override
                ? String(localized: "Override Started")
                : String(localized: "Temp Target Started"),
            body: String(
                localized: "\(adjustment.name) is now running. It was scheduled for \(adjustment.start.formatted(.timeOfDay)).",
                comment: "Scheduled override or temp target started; first value is its name, second a time of day"
            )
        )
    }

    /// Uses the backup's identifier, so it replaces a backup alert that was already delivered.
    func notifyMissed(_ adjustment: ScheduledAdjustment) async {
        await send(
            identifier: Self.backupIdentifier(for: adjustment.objectID),
            title: notStartedTitle(adjustment.kind),
            body: String(
                localized: "\(adjustment.name) was scheduled for \(adjustment.start.formatted(.timeOfDay)) but could not start in time. It will not start on its own.",
                comment: "Scheduled override or temp target was skipped; first value is its name, second a time of day"
            )
        )
    }

    func syncBackupAlerts(for pending: [ScheduledAdjustment]) async {
        let center = UNUserNotificationCenter.current()
        let existing = await center.pendingNotificationRequests().map(\.identifier)
        center.removePendingNotificationRequests(
            withIdentifiers: Self.staleIdentifiers(among: existing, keeping: pending)
        )

        for adjustment in pending {
            let delay = adjustment.start
                .addingTimeInterval(BaseScheduledOverrideManager.activationGracePeriod)
                .timeIntervalSinceNow
            guard delay > 0 else { continue }
            await send(
                identifier: Self.backupIdentifier(for: adjustment.objectID),
                title: notStartedTitle(adjustment.kind),
                body: String(
                    localized: "\(adjustment.name) was scheduled for \(adjustment.start.formatted(.timeOfDay)) and has not started. Open Trio to check, and start it yourself if you still want it.",
                    comment: "Scheduled override or temp target did not start; first value is its name, second a time of day"
                ),
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            )
        }
    }

    private func notStartedTitle(_ kind: ScheduledAdjustmentKind) -> String {
        kind == .override
            ? String(localized: "Scheduled Override Not Started")
            : String(localized: "Scheduled Temp Target Not Started")
    }

    /// Without a trigger the notification is delivered immediately.
    private func send(identifier: String, title: String, body: String, trigger: UNNotificationTrigger? = nil) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        do {
            try await UNUserNotificationCenter.current()
                .add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
        } catch {
            warning(.treatments, "Adding scheduled adjustment notification failed", error: error)
        }
    }
}
