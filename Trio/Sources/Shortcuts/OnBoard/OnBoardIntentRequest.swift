import CoreData
import Foundation

/// An IOB (U) or COB (g) value and when it was calculated.
struct OnBoardReading: Equatable {
    let value: Decimal
    let date: Date
}

final class OnBoardIntentRequest: BaseIntentsRequest {
    func latestReading(for metric: OnBoardMetric) async -> OnBoardReading? {
        switch metric {
        case .iob:
            guard let reading = iobService.currentReading, let date = reading.date else { return nil }
            return OnBoardReading(value: reading.iob, date: date)
        case .cob:
            return await Self.latestCOB(in: CoreDataStack.shared.newTaskContext())
        }
    }

    /// COB from the latest determination that calculated it.
    ///
    /// When a loop cycle stops early, e.g. on bad CGM data, its determination has no IOB and its unknown COB is
    /// stored as 0. Those are skipped, so an unknown COB is never reported as 0 g.
    static func latestCOB(in context: NSManagedObjectContext) async -> OnBoardReading? {
        await context.perform {
            let request = NSFetchRequest<OrefDetermination>(entityName: "OrefDetermination")
            request.predicate = NSPredicate(format: "iob != nil AND deliverAt != nil")
            request.sortDescriptors = [NSSortDescriptor(key: "deliverAt", ascending: false)]
            request.fetchLimit = 1
            do {
                guard let determination = try context.fetch(request).first, let date = determination.deliverAt else {
                    return nil
                }
                return OnBoardReading(value: Decimal(Int(determination.cob)), date: date)
            } catch {
                warning(.storage, "Fetching COB for shortcut failed", error: error)
                return nil
            }
        }
    }
}
