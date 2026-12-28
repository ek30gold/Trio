import CoreData
import SwiftUI

/// What an Override or Temp Target form is opened for.
enum AdjustmentFormPurpose {
    /// Change a preset or the running adjustment in place.
    case edit
    /// Schedule a copy; the row the form was opened from stays as it is.
    case schedule
    /// Change an entry that is still waiting to start, including when it starts.
    case editScheduled
}

struct ScheduledAdjustmentDescription {
    let name: String
    let window: ScheduledAdjustmentWindow?
    let details: [String]
    let spokenDetails: [String]
}

/// One scheduled Override or Temp Target: its name, when it runs, its settings and a countdown.
struct ScheduledAdjustmentRow<Stored: NSManagedObject>: View {
    /// Observed, so an edit shows up without the list itself changing.
    @ObservedObject var stored: Stored
    let describe: @MainActor(Stored) -> ScheduledAdjustmentDescription
    let onTap: () -> Void

    var body: some View {
        let description = describe(stored)

        TimelineView(.everyMinute) { timeline in
            HStack(spacing: 12) {
                Image(systemName: "clock.fill")
                    .imageScale(.large)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(description.name)
                            .fontWeight(.semibold)
                        Spacer()
                        Text(countdown(to: description.window, now: timeline.date).text)
                            .font(.footnote)
                            .monospacedDigit()
                            .layoutPriority(1)
                    }
                    if let window = description.window {
                        Text(window.rangeText)
                            .font(.subheadline)
                    }
                    if description.details.isNotEmpty {
                        Text(description.details.joined(separator: "  |  "))
                            .font(.footnote)
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(description.name))
            .accessibilityValue(Text(
                (
                    [description.window?.rangeText, countdown(to: description.window, now: timeline.date).spoken]
                        .compactMap { $0 } + description.spokenDetails
                ).joined(separator: ", ")
            ))
            .accessibilityHint(Text(String(localized: "Double tap to edit", comment: "Accessibility hint")))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onTap() }
        }
    }

    private func countdown(to window: ScheduledAdjustmentWindow?, now: Date) -> (text: String, spoken: String) {
        guard let start = window?.start, start > now else {
            // Trio starts due entries once a minute.
            let starting = String(localized: "Starting…", comment: "A scheduled override or temp target is due")
            return (starting, starting)
        }
        let remaining = Duration.seconds(start.timeIntervalSince(now))
        return (
            String(
                localized: "in \(remaining.formattedTimeSpan(.largestTwoUnits))",
                comment: "Countdown to a scheduled start; the value is a duration, e.g. 9h 12m"
            ),
            String(
                localized: "in \(remaining.formattedSpokenTimeSpan(.largestTwoUnits))",
                comment: "Countdown to a scheduled start; the value is a duration, e.g. 9h 12m"
            )
        )
    }
}

/// When a scheduled adjustment starts and ends.
struct ScheduledStartSection: View {
    @Binding var start: Date
    /// Nil until a duration is set.
    let window: ScheduledAdjustmentWindow?
    /// Why this start cannot be used.
    let problem: String?
    let note: String

    var body: some View {
        Section {
            DatePicker(
                "Starts",
                selection: Binding(get: { start }, set: { start = ScheduledAdjustmentWindow.wholeMinute($0) }),
                in: ScheduledAdjustmentWindow.selectableStarts(),
                displayedComponents: [.date, .hourAndMinute]
            )
            if let window {
                HStack {
                    Text("Ends")
                    Spacer()
                    Text(window.endText).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        } footer: {
            Text(problem ?? note)
                .foregroundStyle(problem == nil ? Color.secondary : Color.red)
        }
        .listRowBackground(Color.chart)
    }
}

extension View {
    /// The purple that marks scheduled entries.
    func scheduledAdjustmentRowBackground() -> some View {
        listRowBackground(Color.purple.opacity(0.8))
            .listRowSeparatorTint(Color.white.opacity(0.35))
    }
}

extension OverrideStored {
    var scheduledWindow: ScheduledAdjustmentWindow? {
        date.map {
            ScheduledAdjustmentWindow(start: $0, durationMinutes: duration?.decimalValue ?? 0, indefinite: indefinite)
        }
    }
}

extension TempTargetStored {
    var scheduledWindow: ScheduledAdjustmentWindow? {
        date.map { ScheduledAdjustmentWindow(start: $0, durationMinutes: duration?.decimalValue ?? 0) }
    }
}
