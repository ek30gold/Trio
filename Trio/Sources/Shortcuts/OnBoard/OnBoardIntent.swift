import AppIntents
import Foundation

/// What the user can ask Siri about. The titles and synonyms are the words Siri matches in the shortcut phrases.
enum OnBoardMetric: String, AppEnum {
    case iob
    case cob

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "IOB or COB"

    static var caseDisplayRepresentations: [OnBoardMetric: DisplayRepresentation] = [
        .iob: DisplayRepresentation(title: "Insulin on board", synonyms: ["IOB", "Active insulin"]),
        .cob: DisplayRepresentation(title: "Carbs on board", synonyms: ["COB", "Active carbs"])
    ]
}

/// Speaks the current IOB or COB. Read-only: it never starts a loop or changes treatments.
///
/// One intent covers both values because an app may register at most 10 App Shortcuts, and this is the tenth.
struct OnBoardIntent: AppIntent {
    // Title of the action in the Shortcuts app
    static var title = LocalizedStringResource("Get IOB or COB")

    // Description of the action in the Shortcuts app
    static var description = IntentDescription(.init("Tells you the current insulin on board or carbs on board in Trio"))

    // Answer hands-free, also while the iPhone is locked
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(
        title: "Value",
        requestValueDialog: "Insulin on board or carbs on board?"
    ) var metric: OnBoardMetric

    static var parameterSummary: some ParameterSummary {
        Summary("Get current \(\.$metric)")
    }

    @MainActor func perform() async throws -> some ProvidesDialog {
        let text = await answer()
        return .result(dialog: IntentDialog(stringLiteral: text))
    }

    @MainActor private func answer() async -> String {
        do {
            // Siri can launch Trio in the background, before the store has finished loading
            try await CoreDataStack.shared.initializeStack()
        } catch {
            warning(.storage, "Core Data unavailable for the IOB/COB shortcut", error: error)
            return OnBoardAnswer.text(for: metric, reading: nil)
        }
        let reading = await OnBoardIntentRequest().latestReading(for: metric)
        return OnBoardAnswer.text(for: metric, reading: reading)
    }
}
