import CoreData
import Foundation
import Swinject

/// Activates scheduled Overrides and Temp Targets whose start time has arrived.
///
/// This deliberately lives outside the view layer. Scheduling used to arm an in-process
/// `Task.sleep` timer inside `Adjustments.StateModel` (Temp Targets still had this before this
/// service existed — see `AdjustmentsStateModel+TempTargets.swift`'s former `waitUntilDate`). If the
/// app was terminated and relaunched in the background — a CGM reading waking it — nothing re-armed
/// the timer, so the scheduled row silently never activated and became unreachable once its start
/// time passed.
///
/// This manager is an app-lifetime service driven by the glucose pulse (`FetchGlucoseManager`), so
/// catch-up runs whenever Trio is running at all, regardless of which screen the user is on. It does
/// not perform the activation transaction itself — it hands the decision to `AdjustmentManager`,
/// which is the single writer for override/temp-target activation and cancellation everywhere else
/// in the app (remote control, shortcuts, the watch). Hand-rolling a second Core Data transaction
/// here would race with a command arriving from one of those sources at the same moment.
protocol ScheduledOverrideManager {
    /// Activates any scheduled Override that has come due, or drops it if it is too stale.
    func catchUpOnDueScheduledOverrides() async
    /// The same catch-up for scheduled Temp Targets, which had the identical defect.
    func catchUpOnDueScheduledTempTargets() async
    /// Rearms the "has not started" alerts. Call after scheduling, editing or removing an entry.
    func refreshBackupAlerts() async
}

/// The catch-up policy, kept free of Core Data and of `AdjustmentManager` so it can be tested
/// directly.
enum ScheduledOverrideCatchUp {
    enum DropReason: Equatable {
        /// Trio was not running for long enough that starting now would be a dosing change at a
        /// time the user never chose.
        case tooStale
        /// The Override's own window has already elapsed, so there is nothing left to run.
        case alreadyElapsed
    }

    enum Decision: Equatable {
        /// Start it. `trimmedDurationMinutes` is nil for an indefinite Override; otherwise it is
        /// the duration shortened by the whole minutes it is late, so the Override still ends when
        /// originally intended.
        case activate(trimmedDurationMinutes: Decimal?)
        case drop(DropReason)

        var isActivate: Bool {
            if case .activate = self { return true }
            return false
        }
    }

    static func decide(
        scheduledStart: Date,
        now: Date,
        durationMinutes: Decimal,
        indefinite: Bool,
        grace: TimeInterval
    ) -> Decision {
        let lateness = max(0, now.timeIntervalSince(scheduledStart))

        guard lateness <= grace else { return .drop(.tooStale) }
        guard !indefinite else { return .activate(trimmedDurationMinutes: nil) }

        // A normal start lands some seconds after the scheduled time, at the next pulse. Counting
        // those would store 59.4 minutes for a one-hour Override.
        let remaining = durationMinutes - Decimal(Int(lateness / 60))
        guard remaining > 0 else { return .drop(.alreadyElapsed) }
        return .activate(trimmedDurationMinutes: remaining)
    }
}

final class BaseScheduledOverrideManager: ScheduledOverrideManager, Injectable, @unchecked Sendable {
    @Injected() private var overrideStorage: OverrideStorage!
    @Injected() private var tempTargetStorage: TempTargetsStorage!
    @Injected() private var adjustmentManager: AdjustmentManager!

    private let makeContext: () -> NSManagedObjectContext
    private let notifier: ScheduledAdjustmentNotifier
    /// Alert refreshes run one at a time, each on what is stored when it starts, so an older one cannot bring back the
    /// alert of an entry that was just removed.
    private let alertSerializer = AdjustmentSerializer()
    @MainActor private var hasRefreshedAlerts = false

    /// How late a scheduled Override or Temp Target may start and still be activated.
    ///
    /// The glucose pulse runs roughly every minute, so a normal overnight activation lands well
    /// inside this. The window only binds when Trio genuinely was not running — an extended CGM
    /// gap, or the phone being off — which is exactly when starting a dosing change the user has
    /// mentally moved past is the wrong thing to do.
    static let activationGracePeriod: TimeInterval = 15 * 60

    init(
        resolver: Resolver,
        contextProvider: (() -> NSManagedObjectContext)? = nil,
        notifier: ScheduledAdjustmentNotifier = UserNotificationsScheduledAdjustmentNotifier()
    ) {
        makeContext = contextProvider ?? { CoreDataStack.shared.newTaskContext() }
        self.notifier = notifier
        injectServices(resolver)
    }

    func catchUpOnDueScheduledOverrides() async {
        await catchUp(on: .override)
    }

    func catchUpOnDueScheduledTempTargets() async {
        await catchUp(on: .tempTarget)
    }

    // MARK: - Catch-up

    private func catchUp(on kind: ScheduledAdjustmentKind) async {
        // Once per launch, so alerts armed by an earlier version do not outlive the update.
        if await claimFirstAlertRefresh() {
            await refreshBackupAlerts()
        }

        do {
            let now = Date()
            let due = try await dueAdjustments(kind, asOf: now)
            guard !due.isEmpty else { return }

            // Oldest first. Decide the single winner before changing anything: if several came due
            // while the app was down, only the most recent one that is still inside the grace
            // window should start — the earlier ones have been superseded.
            let winner = due.last { decision(for: $0, now: now).isActivate }

            for adjustment in due where adjustment != winner {
                await drop(adjustment, now: now)
            }
            if let winner {
                await activate(winner)
            }

            Foundation.NotificationCenter.default.post(name: .didUpdateScheduledAdjustments, object: nil)
            await refreshBackupAlerts()
        } catch {
            warning(.treatments, "Failed to catch up on scheduled adjustments", error: error)
        }
    }

    private func decision(for adjustment: ScheduledAdjustment, now: Date) -> ScheduledOverrideCatchUp.Decision {
        ScheduledOverrideCatchUp.decide(
            scheduledStart: adjustment.start,
            now: now,
            durationMinutes: adjustment.duration,
            indefinite: adjustment.indefinite,
            grace: Self.activationGracePeriod
        )
    }

    /// `AdjustmentManager` does the whole start in one transaction: it checks that the row is still due, ends whatever
    /// else is running (with a run entry), shortens a late start, clears `isScheduled` and enables the row. If that
    /// fails nothing has changed, so the next pulse tries again until the grace period is over.
    private func activate(_ adjustment: ScheduledAdjustment) async {
        do {
            switch adjustment.kind {
            case .override:
                try await adjustmentManager.activateOverride(.objectID(adjustment.objectID), source: .scheduled)
            case .tempTarget:
                try await adjustmentManager.activateTempTarget(.objectID(adjustment.objectID), source: .scheduled)
            }
            await notifier.notifyStarted(adjustment)
        } catch AdjustmentError.notDue {
            debug(.treatments, "Scheduled adjustment was started, moved or removed before it could start")
        } catch {
            warning(.treatments, "Failed to activate due scheduled adjustment", error: error)
        }
    }

    /// Removes the entry without starting it, and tells the user when it was genuinely missed.
    /// Silence is what made the original bug invisible, so a missed entry always notifies; one
    /// merely superseded by a newer entry that did start does not.
    private func drop(_ adjustment: ScheduledAdjustment, now: Date) async {
        do {
            let removal: ScheduledAdjustmentRemoval
            switch adjustment.kind {
            case .override:
                removal = try await overrideStorage.removeScheduledOverride(adjustment.objectID, dueBy: now)
            case .tempTarget:
                removal = try await tempTargetStorage.removeScheduledTempTarget(adjustment.objectID, dueBy: now)
            }
            guard removal == .removed else { return }

            let wasSuperseded = decision(for: adjustment, now: now).isActivate
            debug(
                .treatments,
                "Skipped scheduled adjustment \(Int(now.timeIntervalSince(adjustment.start) / 60)) min late, " +
                    "superseded: \(wasSuperseded)"
            )
            if !wasSuperseded {
                await notifier.notifyMissed(adjustment)
            }
        } catch {
            warning(.treatments, "Failed to drop stale scheduled adjustment", error: error)
        }
    }

    // MARK: - Backup alerts

    func refreshBackupAlerts() async {
        do {
            try await alertSerializer.run {
                let pending = try await self.waitingAdjustments(.override)
                    + self.waitingAdjustments(.tempTarget)
                await self.notifier.syncBackupAlerts(for: pending)
            }
        } catch {
            warning(.treatments, "Failed to refresh scheduled adjustment alerts", error: error)
        }
    }

    @MainActor private func claimFirstAlertRefresh() -> Bool {
        defer { hasRefreshedAlerts = true }
        return !hasRefreshedAlerts
    }

    // MARK: - Reading

    private func dueAdjustments(_ kind: ScheduledAdjustmentKind, asOf now: Date) async throws -> [ScheduledAdjustment] {
        switch kind {
        case .override:
            return try await adjustments(kind, from: overrideStorage.fetchDueScheduledOverrides(asOf: now))
        case .tempTarget:
            return try await adjustments(kind, from: tempTargetStorage.fetchDueScheduledTempTargets(asOf: now))
        }
    }

    /// Everything that has not started: due entries keep their alert until they start or are dropped.
    private func waitingAdjustments(_ kind: ScheduledAdjustmentKind) async throws -> [ScheduledAdjustment] {
        let upcoming: [ScheduledAdjustment]
        switch kind {
        case .override:
            upcoming = try await adjustments(kind, from: overrideStorage.fetchScheduledOverrides())
        case .tempTarget:
            upcoming = try await adjustments(kind, from: tempTargetStorage.fetchScheduledTempTargets())
        }
        // Read last, so an entry that comes due between the two reads is in at least one of them.
        return try await dueAdjustments(kind, asOf: Date()) + upcoming
    }

    private func adjustments(
        _ kind: ScheduledAdjustmentKind,
        from ids: [NSManagedObjectID]
    ) async throws -> [ScheduledAdjustment] {
        guard !ids.isEmpty else { return [] }
        let context = makeContext()
        context.name = "scheduledAdjustments"

        return await context.perform {
            // A row removed since the fetch is skipped.
            ids.compactMap { id in
                let object = try? context.existingObject(with: id)
                switch kind {
                case .override:
                    guard let row = object as? OverrideStored, let start = row.date else { return nil }
                    return ScheduledAdjustment(
                        kind: kind,
                        objectID: id,
                        name: row.name ?? String(localized: "Custom Override"),
                        start: start,
                        duration: row.duration?.decimalValue ?? 0,
                        indefinite: row.indefinite
                    )
                case .tempTarget:
                    guard let row = object as? TempTargetStored, let start = row.date else { return nil }
                    return ScheduledAdjustment(
                        kind: kind,
                        objectID: id,
                        name: row.name ?? String(localized: "Custom Temp Target"),
                        start: start,
                        duration: row.duration?.decimalValue ?? 0,
                        indefinite: false // Temp Targets always carry a duration
                    )
                }
            }
        }
    }
}
