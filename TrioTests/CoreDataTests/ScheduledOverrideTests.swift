import CoreData
import Foundation
import Swinject
import Testing

@testable import Trio

/// Tests for scheduled Override activation.
///
/// A scheduled Override is stored as an `OverrideStored` row with `enabled == false`,
/// `isPreset == false`, `isScheduled == true` and `date` set to the intended start time.
///
/// The bug these cover: activation used to be driven by an in-process `Task.sleep` timer armed
/// from the view layer, which only ran while the relevant screen had been opened since app
/// launch. If the app was terminated and relaunched in the background, nothing re-armed it, the
/// scheduled row never activated, and once its start time passed it was unreachable — the
/// "scheduled overnight, did not fire in the morning" failure.
///
/// Two things fix it, and both are covered here: `isScheduled` makes a pending Override
/// distinguishable from a cancelled one (so catch-up cannot resurrect a cancelled Override), and
/// `fetchDueScheduledOverrides(asOf:)` finds past-due Overrides so an app-lifetime service
/// (`ScheduledOverrideManager`) can act on them.
@Suite("Scheduled Override Tests", .serialized) struct ScheduledOverrideTests: Injectable {
    @Injected() var storage: OverrideStorage!
    let resolver: Resolver
    var coreDataStack: CoreDataStack!
    var testContext: NSManagedObjectContext!

    init() async throws {
        // As we are only using this single test context to initialize our in-memory OverrideStorage
        // we need to perform the Unit Tests serialized
        coreDataStack = try await CoreDataStack.createForTests()
        testContext = coreDataStack.newTaskContext()

        let assembler = Assembler([
            StorageAssembly(),
            ServiceAssembly(),
            APSAssembly(),
            NetworkAssembly(),
            UIAssembly(),
            SecurityAssembly(),
            TestAssembly(testContext: testContext) // Add our test assembly last to override Storage
        ])

        resolver = assembler.resolver
        injectServices(resolver)
    }

    /// Builds an Override in the shape `EditOverrideForm`'s "Schedule Override" button stores.
    private func makeScheduledOverride(
        name: String,
        activationDate: Date,
        durationMinutes: Decimal = 60,
        indefinite: Bool = false
    ) -> Override {
        Override(
            name: name,
            enabled: false,
            date: activationDate,
            duration: durationMinutes,
            indefinite: indefinite,
            percentage: 130,
            smbIsOff: false,
            isPreset: false,
            id: UUID().uuidString,
            overrideTarget: true,
            target: 110,
            advancedSettings: false,
            isfAndCr: true,
            isf: true,
            cr: true,
            smbIsScheduledOff: false,
            start: 0,
            end: 0,
            smbMinutes: 30,
            uamMinutes: 30,
            isScheduled: true
        )
    }

    private func names(of ids: [NSManagedObjectID]) async throws -> [String] {
        try await testContext.perform {
            try ids.compactMap { id in
                (try testContext.existingObject(with: id) as? OverrideStored)?.name
            }
        }
    }

    // MARK: - Pending vs. due

    @Test("Pending scheduled override is discoverable before its activation time")
    func testPendingScheduledOverrideIsDiscoverable() async throws {
        let activationDate = Date().addingTimeInterval(60 * 60)
        try await storage.storeOverride(override: makeScheduledOverride(
            name: "Pending Override",
            activationDate: activationDate
        ))

        let scheduledIDs = try await storage.fetchScheduledOverrides()
        let foundNames = try await names(of: scheduledIDs)

        #expect(scheduledIDs.count == 1, "A future-dated scheduled override should be listed as pending")
        #expect(foundNames == ["Pending Override"], "Should find the pending override")
    }

    @Test("A pending scheduled override is not yet due")
    func testPendingOverrideIsNotDue() async throws {
        try await storage.storeOverride(override: makeScheduledOverride(
            name: "Pending Override",
            activationDate: Date().addingTimeInterval(60 * 60)
        ))

        let dueIDs = try await storage.fetchDueScheduledOverrides(asOf: Date())

        #expect(dueIDs.isEmpty, "An override scheduled for the future must not be activated early")
    }

    // MARK: - The fix: missed overrides are recoverable

    @Test("Scheduled override missed while the app was not running is found by catch-up")
    func testMissedScheduledOverrideIsFoundByCatchUp() async throws {
        // The app was terminated overnight; this override's start time passed with nothing running.
        let missedActivationDate = Date().addingTimeInterval(-30 * 60)
        try await storage.storeOverride(override: makeScheduledOverride(
            name: "Missed Override",
            activationDate: missedActivationDate
        ))

        // It is correctly no longer "pending"...
        let pendingIDs = try await storage.fetchScheduledOverrides()
        #expect(pendingIDs.isEmpty, "A past-due override is no longer pending")

        // ...but the catch-up query, which has no `date > now` bound, still finds it. Previously
        // nothing could reach it and it was stranded forever.
        let dueIDs = try await storage.fetchDueScheduledOverrides(asOf: Date())
        let dueNames = try await names(of: dueIDs)

        #expect(dueIDs.count == 1, "A missed scheduled override must be recoverable by catch-up")
        #expect(dueNames == ["Missed Override"], "Should find the missed override")
    }

    @Test("Catch-up never resurrects a cancelled override")
    func testCatchUpIgnoresCancelledOverrides() async throws {
        // A cancelled custom override: `enabled == false`, `isPreset == false`, past `date`.
        // Identical to a missed scheduled override in every field except `isScheduled`.
        try await storage.storeOverride(override: Override(
            name: "Cancelled Override",
            enabled: false,
            date: Date().addingTimeInterval(-45 * 60),
            duration: 60,
            indefinite: false,
            percentage: 80,
            smbIsOff: false,
            isPreset: false,
            id: UUID().uuidString,
            overrideTarget: true,
            target: 120,
            advancedSettings: false,
            isfAndCr: true,
            isf: true,
            cr: true,
            smbIsScheduledOff: false,
            start: 0,
            end: 0,
            smbMinutes: 30,
            uamMinutes: 30
            // isScheduled defaults to false
        ))

        try await storage.storeOverride(override: makeScheduledOverride(
            name: "Missed Override",
            activationDate: Date().addingTimeInterval(-30 * 60)
        ))

        let dueIDs = try await storage.fetchDueScheduledOverrides(asOf: Date())
        let dueNames = try await names(of: dueIDs)

        // Without `isScheduled` both rows matched, and catch-up would have re-enabled an override
        // the user had explicitly cancelled — unacceptable for dosing.
        #expect(dueNames == ["Missed Override"], "Only the scheduled override is eligible for catch-up")
    }

    // MARK: - Editing and removing

    @Test("Moving the start changes the entry instead of adding a second one")
    func testUpdateMovesStart() async throws {
        let id = try await storeScheduled(name: "Run", at: Date().addingTimeInterval(60 * 60))
        let newStart = Date().addingTimeInterval(3 * 60 * 60)

        let isUpdated = try await storage.updateScheduledOverride(
            id,
            with: makeScheduledOverride(name: "Run", activationDate: newStart, durationMinutes: 90)
        )

        #expect(isUpdated)
        #expect(try await storage.fetchScheduledOverrides() == [id], "There is still exactly one entry")
        try await testContext.perform {
            let row = try #require(try testContext.existingObject(with: id) as? OverrideStored)
            #expect(row.date == newStart)
            #expect(row.duration?.decimalValue == 90)
            #expect(row.name == "Run", "Editing keeps the name")
            #expect(row.isScheduled)
        }
    }

    @Test("An override that has started cannot be edited or removed as a scheduled one")
    func testStartedOverrideIsLeftAlone() async throws {
        let id = try await storeScheduled(name: "Run", at: Date())
        try await testContext.perform {
            let row = try #require(try testContext.existingObject(with: id) as? OverrideStored)
            row.enabled = true
            row.isScheduled = false
            try testContext.save()
        }

        let isUpdated = try await storage.updateScheduledOverride(
            id,
            with: makeScheduledOverride(name: "Changed", activationDate: Date().addingTimeInterval(60 * 60))
        )
        let removal = try await storage.removeScheduledOverride(id, dueBy: nil)

        #expect(!isUpdated)
        #expect(removal == .running, "The caller has to stop it, so it gets a run entry")
        #expect(try await names(of: [id]) == ["Run"], "The running row is neither changed nor deleted")
    }

    @Test("Removing deletes a waiting entry, but not one that was moved to later")
    func testRemove() async throws {
        let id = try await storeScheduled(name: "Run", at: Date().addingTimeInterval(60 * 60))

        #expect(try await storage.removeScheduledOverride(id, dueBy: Date()) == .notWaiting)
        #expect(try await storage.fetchScheduledOverrides() == [id])

        #expect(try await storage.removeScheduledOverride(id, dueBy: nil) == .removed)
        #expect(try await storage.fetchScheduledOverrides().isEmpty)
        #expect(try await storage.removeScheduledOverride(id, dueBy: nil) == .notWaiting)
    }

    // MARK: - Catch-up

    @Test("A due override starts once, announces it, and does not come back after it is stopped")
    func testCatchUpStartsDueOverride() async throws {
        let adjustmentManager = try #require(resolver.resolve(AdjustmentManager.self))
        let (catchUp, notifier) = makeCatchUp()
        let id = try await storeScheduled(name: "Run", at: Date().addingTimeInterval(-5 * 60 - 30))

        await catchUp.catchUpOnDueScheduledOverrides()

        try await testContext.perform {
            let row = try #require(try testContext.existingObject(with: id) as? OverrideStored)
            #expect(row.enabled)
            #expect(!row.isScheduled, "Cleared in the save that enables the row")
            #expect(row.duration?.decimalValue == 55, "Five whole minutes late, so it still ends on time")
        }
        #expect(await notifier.started == ["Run"])
        #expect(await notifier.missed.isEmpty)
        #expect(await notifier.pending.isEmpty, "The backup alert is gone once it runs")

        try await adjustmentManager.cancelOverride(source: .app)
        await catchUp.catchUpOnDueScheduledOverrides()

        #expect(await notifier.started == ["Run"], "Stopping it must not let catch-up start it again")
        try await testContext.perform {
            let row = try #require(try testContext.existingObject(with: id) as? OverrideStored)
            #expect(!row.enabled)
        }
    }

    @Test("A start that is too late is removed and reported, not run")
    func testCatchUpReportsMissedOverride() async throws {
        let (catchUp, notifier) = makeCatchUp()
        let id = try await storeScheduled(name: "Run", at: Date().addingTimeInterval(-30 * 60))

        await catchUp.catchUpOnDueScheduledOverrides()

        #expect(await notifier.started.isEmpty)
        #expect(await notifier.missed == ["Run"])
        #expect(try await storage.removeScheduledOverride(id, dueBy: nil) == .notWaiting)
    }

    @Test("Of several due overrides only the newest starts, and the others are not reported as missed")
    func testCatchUpStartsNewest() async throws {
        let (catchUp, notifier) = makeCatchUp()
        _ = try await storeScheduled(name: "Older", at: Date().addingTimeInterval(-10 * 60))
        _ = try await storeScheduled(name: "Newer", at: Date().addingTimeInterval(-2 * 60))

        await catchUp.catchUpOnDueScheduledOverrides()

        #expect(await notifier.started == ["Newer"])
        #expect(await notifier.missed.isEmpty)
        #expect(try await storage.fetchDueScheduledOverrides(asOf: Date()).isEmpty)
    }

    @Test("Waiting overrides have a backup alert")
    func testBackupAlertsFollowSchedule() async throws {
        let (catchUp, notifier) = makeCatchUp()
        let id = try await storeScheduled(name: "Run", at: Date().addingTimeInterval(60 * 60))
        await catchUp.refreshBackupAlerts()
        #expect(await notifier.pending == ["Run"])

        _ = try await storage.removeScheduledOverride(id, dueBy: nil)
        await catchUp.refreshBackupAlerts()
        #expect(await notifier.pending.isEmpty)
    }

    @Test("Retired and orphaned alerts are removed, other notifications are kept")
    func testStaleAlertIdentifiers() async throws {
        let id = try await storeScheduled(name: "Run", at: Date().addingTimeInterval(60 * 60))
        let current = UserNotificationsScheduledAdjustmentNotifier.backupIdentifier(for: id)

        let stale = UserNotificationsScheduledAdjustmentNotifier.staleIdentifiers(
            among: [
                current,
                "scheduledAdjustmentBackup-gone",
                "scheduledOverrideActivation-820000000.0",
                "scheduledTempTargetActivation-820000000.0",
                "trio.unrelated"
            ],
            keeping: [ScheduledAdjustment(
                kind: .override,
                objectID: id,
                name: "Run",
                start: Date(),
                duration: 60,
                indefinite: false
            )]
        )

        #expect(stale == [
            "scheduledAdjustmentBackup-gone",
            "scheduledOverrideActivation-820000000.0",
            "scheduledTempTargetActivation-820000000.0"
        ])
    }

    private func storeScheduled(name: String, at date: Date) async throws -> NSManagedObjectID {
        try await storage.storeOverride(override: makeScheduledOverride(name: name, activationDate: date))
        return try await testContext.perform {
            let request: NSFetchRequest<OverrideStored> = OverrideStored.fetchRequest()
            request.predicate = NSPredicate(format: "name == %@", name)
            return try #require(try testContext.fetch(request).first).objectID
        }
    }

    private func makeCatchUp() -> (BaseScheduledOverrideManager, NotifierSpy) {
        let notifier = NotifierSpy()
        let context: NSManagedObjectContext = testContext
        return (
            BaseScheduledOverrideManager(resolver: resolver, contextProvider: { context }, notifier: notifier),
            notifier
        )
    }
}

private actor NotifierSpy: ScheduledAdjustmentNotifier {
    private(set) var started: [String] = []
    private(set) var missed: [String] = []
    private(set) var pending: [String] = []

    func notifyStarted(_ adjustment: ScheduledAdjustment) { started.append(adjustment.name) }
    func notifyMissed(_ adjustment: ScheduledAdjustment) { missed.append(adjustment.name) }
    func syncBackupAlerts(for pending: [ScheduledAdjustment]) { self.pending = pending.map(\.name) }
}

/// Scheduled Temp Targets had the identical defect, so they get the identical coverage.
@Suite("Scheduled Temp Target Tests", .serialized) struct ScheduledTempTargetTests: Injectable {
    @Injected() var storage: TempTargetsStorage!
    let resolver: Resolver
    var coreDataStack: CoreDataStack!
    var testContext: NSManagedObjectContext!

    init() async throws {
        coreDataStack = try await CoreDataStack.createForTests()
        testContext = coreDataStack.newTaskContext()

        let assembler = Assembler([
            StorageAssembly(),
            ServiceAssembly(),
            APSAssembly(),
            NetworkAssembly(),
            UIAssembly(),
            SecurityAssembly(),
            TestAssembly(testContext: testContext)
        ])

        resolver = assembler.resolver
        injectServices(resolver)
    }

    private func makeTempTarget(name: String, at date: Date, isScheduled: Bool) -> TempTarget {
        TempTarget(
            name: name,
            createdAt: date,
            targetTop: 120,
            targetBottom: 120,
            duration: 60,
            enteredBy: TempTarget.local,
            reason: TempTarget.custom,
            isPreset: false,
            enabled: false,
            halfBasalTarget: 160,
            isScheduled: isScheduled
        )
    }

    private func names(of ids: [NSManagedObjectID]) async throws -> [String] {
        try await testContext.perform {
            try ids.compactMap { id in
                (try testContext.existingObject(with: id) as? TempTargetStored)?.name
            }
        }
    }

    @Test("Missed scheduled temp target is found by catch-up")
    func testMissedScheduledTempTargetIsFoundByCatchUp() async throws {
        try await storage.storeTempTarget(tempTarget: makeTempTarget(
            name: "Missed TT",
            at: Date().addingTimeInterval(-30 * 60),
            isScheduled: true
        ))

        let pendingIDs = try await storage.fetchScheduledTempTargets()
        #expect(pendingIDs.isEmpty, "A past-due temp target is no longer pending")

        let dueIDs = try await storage.fetchDueScheduledTempTargets(asOf: Date())
        let dueNames = try await names(of: dueIDs)

        #expect(dueNames == ["Missed TT"], "A missed scheduled temp target must be recoverable by catch-up")
    }

    @Test("Catch-up never resurrects a cancelled temp target")
    func testCatchUpIgnoresCancelledTempTargets() async throws {
        try await storage.storeTempTarget(tempTarget: makeTempTarget(
            name: "Cancelled TT",
            at: Date().addingTimeInterval(-45 * 60),
            isScheduled: false
        ))
        try await storage.storeTempTarget(tempTarget: makeTempTarget(
            name: "Missed TT",
            at: Date().addingTimeInterval(-30 * 60),
            isScheduled: true
        ))

        let dueIDs = try await storage.fetchDueScheduledTempTargets(asOf: Date())
        let dueNames = try await names(of: dueIDs)

        #expect(dueNames == ["Missed TT"], "Only the scheduled temp target is eligible for catch-up")
    }

    @Test("A due temp target starts once and does not come back after it is stopped")
    func testCatchUpStartsDueTempTarget() async throws {
        let adjustmentManager = try #require(resolver.resolve(AdjustmentManager.self))
        let notifier = NotifierSpy()
        let context: NSManagedObjectContext = testContext
        let catchUp = BaseScheduledOverrideManager(
            resolver: resolver,
            contextProvider: { context },
            notifier: notifier
        )
        let id = try await storage.storeTempTarget(tempTarget: makeTempTarget(
            name: "Run",
            at: Date().addingTimeInterval(-5 * 60 - 30),
            isScheduled: true
        ))

        await catchUp.catchUpOnDueScheduledTempTargets()

        try await testContext.perform {
            let row = try #require(try testContext.existingObject(with: id) as? TempTargetStored)
            #expect(row.enabled)
            #expect(!row.isScheduled)
            #expect(row.duration?.decimalValue == 55)
        }
        #expect(await notifier.started == ["Run"])

        try await adjustmentManager.cancelTempTarget(source: .app)
        await catchUp.catchUpOnDueScheduledTempTargets()
        #expect(await notifier.started == ["Run"], "Stopping it must not let catch-up start it again")
    }

    @Test("A waiting temp target can be moved and removed")
    func testUpdateAndRemove() async throws {
        let id = try await storage.storeTempTarget(tempTarget: makeTempTarget(
            name: "Run",
            at: Date().addingTimeInterval(60 * 60),
            isScheduled: true
        ))
        let newStart = Date().addingTimeInterval(2 * 60 * 60)

        #expect(try await storage.updateScheduledTempTarget(
            id,
            with: makeTempTarget(name: "Run", at: newStart, isScheduled: true)
        ))
        #expect(try await storage.fetchScheduledTempTargets() == [id])
        try await testContext.perform {
            let row = try #require(try testContext.existingObject(with: id) as? TempTargetStored)
            #expect(row.date == newStart)
        }

        #expect(try await storage.removeScheduledTempTarget(id, dueBy: nil) == .removed)
        #expect(try await storage.fetchScheduledTempTargets().isEmpty)
    }
}

/// The catch-up policy itself, exercised without Core Data.
@Suite("Scheduled Override Catch-Up Policy") struct ScheduledOverrideCatchUpTests {
    private let grace: TimeInterval = 15 * 60
    private let now = Date()

    private func decide(lateBy minutes: Double, duration: Decimal = 60, indefinite: Bool = false)
        -> ScheduledOverrideCatchUp.Decision
    {
        ScheduledOverrideCatchUp.decide(
            scheduledStart: now.addingTimeInterval(-minutes * 60),
            now: now,
            durationMinutes: duration,
            indefinite: indefinite,
            grace: grace
        )
    }

    @Test("Activates on time with the full duration intact")
    func testOnTimeActivation() {
        #expect(decide(lateBy: 0) == .activate(trimmedDurationMinutes: 60))
    }

    @Test("Trims the duration so a late start still ends when originally intended")
    func testLateActivationTrimsDuration() {
        // Scheduled 6:00-7:00, started 6:05 → 55 minutes left, still ending at 7:00.
        #expect(decide(lateBy: 5) == .activate(trimmedDurationMinutes: 55))
    }

    @Test("A start some seconds after the scheduled time keeps the full duration")
    func testSecondsLateKeepsDuration() {
        #expect(decide(lateBy: 0.9) == .activate(trimmedDurationMinutes: 60))
        #expect(decide(lateBy: 5.5) == .activate(trimmedDurationMinutes: 55))
    }

    @Test("Activates just inside the grace window")
    func testBoundaryInsideGrace() {
        #expect(decide(lateBy: 15) == .activate(trimmedDurationMinutes: 45))
    }

    @Test("Drops an override that is past the grace window")
    func testTooStaleIsDropped() {
        // The overnight-gap case: too long unattended to start a dosing change now.
        #expect(decide(lateBy: 16) == .drop(.tooStale))
        #expect(decide(lateBy: 8 * 60) == .drop(.tooStale))
    }

    @Test("Drops an override whose own window already elapsed")
    func testAlreadyElapsedIsDropped() {
        // A 10-minute override started 12 minutes late has nothing left to run, even though 12
        // minutes is inside the grace window.
        #expect(decide(lateBy: 12, duration: 10) == .drop(.alreadyElapsed))
    }

    @Test("Indefinite overrides activate without trimming")
    func testIndefiniteIsNotTrimmed() {
        #expect(decide(lateBy: 10, duration: 0, indefinite: true) == .activate(trimmedDurationMinutes: nil))
    }

    @Test("An indefinite override past the grace window is still dropped")
    func testIndefiniteStillRespectsGrace() {
        #expect(decide(lateBy: 60, duration: 0, indefinite: true) == .drop(.tooStale))
    }
}

@Suite("Scheduled Adjustment Window") struct ScheduledAdjustmentWindowTests {
    private let now = Date(timeIntervalSinceReferenceDate: 820_000_020)

    private func window(from start: Double, minutes: Decimal, indefinite: Bool = false) -> ScheduledAdjustmentWindow {
        ScheduledAdjustmentWindow(
            start: now.addingTimeInterval(start * 60),
            durationMinutes: minutes,
            indefinite: indefinite
        )
    }

    @Test("Overlapping windows conflict in both directions")
    func testOverlap() {
        let first = window(from: 60, minutes: 60)
        let second = window(from: 90, minutes: 60)
        #expect(first.overlaps(second))
        #expect(second.overlaps(first))
        #expect(first.overlaps(window(from: 70, minutes: 10)), "One inside the other")
    }

    @Test("Back-to-back windows do not conflict")
    func testBackToBack() {
        let first = window(from: 60, minutes: 60)
        let second = window(from: 120, minutes: 60)
        #expect(!first.overlaps(second))
        #expect(!second.overlaps(first))
    }

    @Test("An indefinite window conflicts with every later one, but not with one that ends before it")
    func testIndefinite() {
        let indefinite = window(from: 60, minutes: 0, indefinite: true)
        #expect(indefinite.overlaps(window(from: 600, minutes: 30)))
        #expect(window(from: 600, minutes: 30).overlaps(indefinite))
        #expect(!indefinite.overlaps(window(from: 0, minutes: 30)))
    }

    @Test("Only starts within the next 72 hours are accepted")
    func testStartProblem() {
        #expect(window(from: 0, minutes: 60).startProblem(now: now) != nil)
        #expect(window(from: 1, minutes: 60).startProblem(now: now) == nil)
        #expect(window(from: 72 * 60, minutes: 60).startProblem(now: now) == nil)
        #expect(window(from: 72 * 60 + 1, minutes: 60).startProblem(now: now) != nil)
    }

    @Test("Starts have no hidden seconds")
    func testWholeMinute() {
        let minute = ScheduledAdjustmentWindow.wholeMinute(now)
        #expect(ScheduledAdjustmentWindow.wholeMinute(minute.addingTimeInterval(47)) == minute)
        #expect(ScheduledAdjustmentWindow.wholeMinute(minute) == minute)
        #expect(Calendar.current.component(.second, from: minute) == 0)
    }

    @Test("A conflict names the entry it overlaps with")
    func testOverlapProblem() {
        let others: [(name: String?, window: ScheduledAdjustmentWindow?)] = [
            ("Early", window(from: 0, minutes: 30)),
            ("Sick Day", window(from: 90, minutes: 60))
        ]
        let problem = Adjustments.StateModel.overlapProblem(window(from: 60, minutes: 60), with: others)
        #expect(problem?.contains("Sick Day") == true)
        #expect(Adjustments.StateModel.overlapProblem(window(from: 30, minutes: 60), with: others) == nil)
    }
}
