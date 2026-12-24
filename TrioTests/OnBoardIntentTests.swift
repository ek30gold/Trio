import CoreData
import Foundation
import Testing

@testable import Trio

@Suite("IOB/COB Siri Answer") struct OnBoardAnswerTests {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)
    private let english = Locale(identifier: "en_US")

    private func answer(_ metric: OnBoardMetric, _ value: Decimal, age: TimeInterval) -> String {
        let reading = OnBoardReading(value: value, date: now.addingTimeInterval(-age))
        return OnBoardAnswer.text(for: metric, reading: reading, now: now, locale: english)
    }

    @Test("Current IOB", arguments: [
        (Decimal(string: "2.35")!, "You have 2.35 units of insulin on board."),
        (Decimal(string: "2.349")!, "You have 2.35 units of insulin on board."),
        (Decimal(1), "You have 1 unit of insulin on board."),
        (Decimal(0), "You have 0 units of insulin on board."),
        (Decimal(string: "-0.004")!, "You have 0 units of insulin on board."),
        (Decimal(string: "-0.35")!, "You have negative 0.35 units of insulin on board.")
    ]) func iob(value: Decimal, expected: String) {
        #expect(answer(.iob, value, age: 180) == expected)
    }

    @Test("Current COB", arguments: [
        (Decimal(18), "You have 18 grams of carbs on board."),
        (Decimal(1), "You have 1 gram of carbs on board."),
        (Decimal(0), "You have 0 grams of carbs on board.")
    ]) func cob(value: Decimal, expected: String) {
        #expect(answer(.cob, value, age: 180) == expected)
    }

    @Test("Warns after 15 minutes") func warns() {
        #expect(answer(.cob, 18, age: 15 * 60) == "You have 18 grams of carbs on board.")
        #expect(
            answer(.cob, 18, age: 22 * 60) ==
                "Warning: this value is 22 minutes old. You have 18 grams of carbs on board."
        )
        #expect(answer(.iob, 2, age: 30 * 60).hasPrefix("Warning: this value is 30 minutes old."))
    }

    @Test("Gives no value after 30 minutes") func tooOld() {
        #expect(
            answer(.iob, 2, age: 45 * 60) ==
                "Your current insulin on board is unknown. The last value is 45 minutes old."
        )
        #expect(
            answer(.cob, 18, age: 30 * 60 + 1) ==
                "Your current carbs on board are unknown. The last value is 30 minutes old."
        )
    }

    @Test("Only values up to 30 minutes old are current", arguments: [
        (TimeInterval(0), true), (1800, true), (1801, false), (-3600, false)
    ]) func isCurrent(age: TimeInterval, expected: Bool) {
        let reading = OnBoardReading(value: 0, date: now.addingTimeInterval(-age))
        #expect(OnBoardAnswer.isCurrent(reading, now: now) == expected)
    }

    @Test("Missing or future-dated values are unknown, not zero") func unknown() {
        #expect(
            OnBoardAnswer.text(for: .iob, reading: nil, now: now, locale: english) ==
                "Your insulin on board is unknown. Open Trio to check."
        )
        #expect(answer(.cob, 18, age: -3600) == "Your carbs on board are unknown. Open Trio to check.")
    }
}

@Suite("COB Siri Lookup", .serialized) struct OnBoardCOBLookupTests {
    private let coreDataStack: CoreDataStack
    private let context: NSManagedObjectContext

    init() async throws {
        coreDataStack = try await CoreDataStack.createForTests()
        context = coreDataStack.newTaskContext()
    }

    private func store(cob: Int16, iob: NSDecimalNumber?, at date: Date) async throws {
        try await context.perform {
            let determination = OrefDetermination(context: context)
            determination.id = UUID()
            determination.deliverAt = date
            determination.cob = cob
            determination.iob = iob
            try context.save()
        }
    }

    @Test("No determination gives no COB") func empty() async {
        #expect(await OnBoardIntentRequest.latestCOB(in: context) == nil)
    }

    @Test("A cycle that stopped early doesn't turn COB into 0") func skipsUncalculatedCOB() async throws {
        let calculated = Date(timeIntervalSince1970: 1_750_000_000)
        try await store(cob: 30, iob: 1, at: calculated.addingTimeInterval(-300))
        try await store(cob: 25, iob: 1, at: calculated)
        try await store(cob: 0, iob: nil, at: calculated.addingTimeInterval(300))

        #expect(await OnBoardIntentRequest.latestCOB(in: context) == OnBoardReading(value: 25, date: calculated))
    }

    @Test("A calculated 0 g is reported") func realZero() async throws {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try await store(cob: 0, iob: 1, at: date)

        #expect(await OnBoardIntentRequest.latestCOB(in: context) == OnBoardReading(value: 0, date: date))
    }
}
