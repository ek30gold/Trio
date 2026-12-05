import Foundation
import Testing

@testable import Trio

@Suite("Chart Zoom Presets") struct ChartZoomPresetTests {
    private let hour: TimeInterval = 3600

    @Test("Presets are ascending and include the default window") func presetsAreSane() {
        let presets = MainChartHelper.Config.zoomPresets
        #expect(presets == presets.sorted())
        #expect(presets.contains(MainChartHelper.Config.defaultVisibleSeconds))
        #expect(presets.allSatisfy {
            $0 >= MainChartHelper.Config.minVisibleSeconds && $0 <= MainChartHelper.Config.maxVisibleSeconds
        })
    }

    @Test("Next preset steps up and wraps from the widest to the narrowest", arguments: [
        (3.0, 6.0), (6.0, 12.0), (12.0, 24.0), (24.0, 3.0),
        // off-preset (pinched) windows step to the next preset above
        (1.0, 3.0), (7.3, 12.0), (30.0, 3.0)
    ]) func nextPreset(fromHours: Double, expectedHours: Double) {
        #expect(MainChartHelper.nextZoomPreset(after: fromHours * hour) == expectedHours * hour)
    }

    @Test("A window within tolerance of a preset matches it; anything else is custom") func matching() {
        #expect(MainChartHelper.matchingZoomPreset(for: 6 * hour) == 6 * hour)
        #expect(MainChartHelper.matchingZoomPreset(for: 6 * hour + 0.5) == 6 * hour)
        #expect(MainChartHelper.matchingZoomPreset(for: 6 * hour + 120) == nil)
        #expect(MainChartHelper.matchingZoomPreset(for: 8 * hour) == nil)
    }

    @Test("Hours string keeps at most one decimal and drops a trailing .0", arguments: [
        (3.0, "3"), (6.0, "6"), (24.0, "24"), (7.3, "7.3"), (7.34, "7.3"), (1.0, "1")
    ]) func hoursString(hours: Double, expected: String) {
        #expect(MainChartHelper.zoomHoursString(for: hours * hour, locale: Locale(identifier: "en_US")) == expected)
    }
}
