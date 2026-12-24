import AppIntents
import CoreData
import Foundation

enum StateIntentError: Error {
    case StateIntentUnknownError
    case NoBG
}

struct StateResults: AppEntity {
    static var defaultQuery = StateBGQuery()

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Trio State Result"

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(glucose)")
    }

    var id: UUID
    @Property(title: "Glucose") var glucose: String

    @Property(title: "Trend") var trend: String

    @Property(title: "Delta") var delta: String

    @Property(title: "Date") var date: Date

    @Property(title: "IOB") var iob: Double?

    @Property(title: "COB") var cob: Double?

    @Property(title: "unit") var unit: String?

    init(glucose: String, trend: String, delta: String, date: Date, iob: Double?, cob: Double?, unit: GlucoseUnits) {
        id = UUID()
        self.glucose = glucose
        self.trend = trend
        self.delta = delta
        self.date = date
        self.iob = iob
        self.cob = cob
        self.unit = unit.rawValue
    }
}

struct StateBGQuery: EntityQuery {
    func entities(for _: [StateResults.ID]) async throws -> [StateResults] {
        []
    }

    func suggestedEntities() async throws -> [StateResults] {
        []
    }
}

final class StateIntentRequest: BaseIntentsRequest {
    func getLastGlucose(onContext: NSManagedObjectContext) throws
        -> (dateGlucose: Date, glucose: String, trend: String, delta: String)
    {
        do {
            let results = try CoreDataStack.shared.fetchEntities(
                ofType: GlucoseStored.self,
                onContext: onContext,
                predicate: NSPredicate.predicateFor30MinAgo,
                key: "date",
                ascending: false,
                fetchLimit: 2
            ) as? [GlucoseStored] ?? []

            guard let lastValue = results.first else { throw StateIntentError.NoBG }

            /// calculate delta
            let lastGlucose = lastValue.glucose
            let secondLastGlucose = results.dropFirst().first?.glucose
            let delta = results.count > 1 ? (lastGlucose - (secondLastGlucose ?? 0)) : nil
            /// formatting
            let units = settingsManager.settings.units
            let glucoseAsString = Decimal(lastGlucose).formatted(for: units)

            let directionAsString = lastValue.direction ?? String(localized: "none")

            let deltaAsString = delta.map { Decimal($0).formattedDelta(for: units) } ?? "--"
            return (lastValue.date ?? Date(), glucoseAsString, directionAsString, deltaAsString)
        } catch {
            warning(.storage, "Fetching latest glucose for shortcut failed", error: error)
            return (Date(), "", "", "")
        }
    }

    /// IOB and COB, or nil for a value that is unknown, so that it is never shown as 0.
    func getIobAndCob() async -> (iob: Double?, cob: Double?) {
        let iob = iobService.currentIOB.map { Double(truncating: $0 as NSNumber) }

        let cobReading = await OnBoardIntentRequest.latestCOB(in: CoreDataStack.shared.newTaskContext())
        let cob = cobReading
            .flatMap { OnBoardAnswer.isCurrent($0) ? $0.value : nil }
            .map { Double(truncating: $0 as NSNumber) }

        return (iob, cob)
    }
}
