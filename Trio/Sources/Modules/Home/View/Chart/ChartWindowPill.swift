import SwiftUI

/// Pill at the chart's top-right corner that shows the visible time window and opens a menu of
/// presets. Picking one only posts a request on the state model; the chart applies it (see
/// `MainChartView.applyZoom`). A pinched, off-preset window is shown as-is with no checkmark.
struct ChartWindowPill: View {
    var state: Home.StateModel

    private static func label(for seconds: TimeInterval) -> String {
        let hours = MainChartHelper.zoomHoursString(for: seconds)
        return String(localized: "\(hours) hr", comment: "Chart time window in hours, e.g. \"6 hr\"")
    }

    var body: some View {
        let current = state.chartVisibleSeconds
        let active = MainChartHelper.matchingZoomPreset(for: current)

        Menu {
            // Widest first, so the list reads like the chart: far at the top.
            ForEach(MainChartHelper.Config.zoomPresets.reversed(), id: \.self) { preset in
                Button {
                    state.requestedChartWindow = preset
                } label: {
                    if preset == active {
                        Label(Self.label(for: preset), systemImage: "checkmark")
                    } else {
                        Text(Self.label(for: preset))
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(Self.label(for: current))
                    .font(.system(size: 13, weight: .semibold))
                    .fontDesign(.rounded)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .glassMaterialFill(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Chart time window"))
        .accessibilityValue(Text(Self.label(for: current)))
        .accessibilityHint(Text("Opens a menu of time window presets", comment: "Accessibility hint"))
    }
}
