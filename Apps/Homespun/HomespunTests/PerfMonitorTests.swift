// SPDX-License-Identifier: Apache-2.0
import Testing
@testable import Homespun

struct PerfMonitorTests {
    @Test @MainActor func snapshotsAreReportedSeparatelyFromProductFrames() {
        var totals = PerfMonitor.FrameTotals()
        totals.add(0.016, refresh: 0.016, snapshot: false)
        totals.add(0.160, refresh: 0.016, snapshot: true)
        totals.add(0.032, refresh: 0.016, snapshot: false)
        let values = totals.values("paging")
        #expect(values["paging.frames"] == 2)
        #expect(values["paging.seconds"] == 0.048)
        #expect(values["paging.slowFrames"] == 0)
        #expect(values["paging.longestMs"] == 32)
        #expect(values["paging.xctestFrames"] == 1)
        #expect(values["paging.xctestMs"] == 160)
        #expect(abs((values["paging.hitchMsPerS"] ?? 0) - 16 / 0.048) < 0.001)
    }

    @Test @MainActor func successiveSegmentsKeepEarlierHitchesAndSlowFrames() {
        var totals = PerfMonitor.FrameTotals()
        totals.add(0.064, refresh: 0.016, snapshot: false)
        _ = totals.values("backup")
        totals.add(0.016, refresh: 0.016, snapshot: false)
        let values = totals.values("backup")
        #expect(values["backup.frames"] == 2)
        #expect(values["backup.slowFrames"] == 1)
        #expect(values["backup.longestMs"] == 64)
        #expect(abs((values["backup.hitchMsPerS"] ?? 0) - 600) < 0.001)
    }
}
