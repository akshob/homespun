// SPDX-License-Identifier: Apache-2.0
import XCTest

/// Opt-in, long-running regression: a manual selection is one run, not a succession of local leases.
/// Needs synthetic media and HOMESPUN_SERVER/HOMESPUN_PAIRING_CODE (TEST_RUNNER_ on xcodebuild).
final class BackupSmoothnessUITests: XCTestCase {
    @MainActor func testManualBackupHasOneStableStatusUntilEverythingIsBackedUp() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["HOMESPUN_SERVER"], !address.isEmpty,
              let code = environment["HOMESPUN_PAIRING_CODE"], !code.isEmpty else {
            throw XCTSkip("Set HOMESPUN_SERVER and HOMESPUN_PAIRING_CODE; use a disposable library and test server.")
        }
        let url = URLComponents(string: address.contains("://") ? address : "https://\(address)")
        guard url?.scheme == "https", let host = url?.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              let port = url?.port, (8890...8899).contains(port) else {
            return XCTFail("This local reproduction only pairs with HTTPS loopback ports 8890–8899.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips"]
        app.launchEnvironment["HOMESPUN_DISCOVER_ONLY"] = ""
        if let pacing = environment["HOMESPUN_SMOOTH_UPLOAD_PACING"] {
            app.launchEnvironment["HOMESPUN_TEST_UPLOAD_PACING"] = pacing
        }
        app.launch()
        app.pair(address: address, code: code)
        guard app.gridItems().firstMatch.waitForExistence(timeout: 30) else {
            return XCTFail("No synthetic media in the disposable simulator.")
        }

        var timeline = ["Backup smoothness: \(Date().ISO8601Format()); server=\(address)",
                        "seconds\ttab\tvisible\taccessory label\tActivity now\tremote\tproblems / retry"]
        var violations = Set<String>()
        defer {
            let attachment = XCTAttachment(string: timeline.joined(separator: "\n"))
            attachment.name = "backup-smoothness-timeline"
            attachment.lifetime = .keepAlways
            add(attachment)
            let screen = XCTAttachment(screenshot: app.screenshot())
            screen.name = "Backup smoothness final screen"
            screen.lifetime = .keepAlways
            add(screen)
        }

        let before = filterCounts(app)
        // This is the owner's path, not a limited on-screen selection or Automatic Mode.
        app.descendants(matching: .any)["grid.menu"].firstMatch
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let allNew = app.buttons["select.notBackedUp"]
        guard allNew.waitForExistence(timeout: 5) else { return XCTFail("No Select All Not Backed Up menu action.") }
        allNew.tap()
        let backUp = app.buttons["compact.selected"]
        guard wait(until: { backUp.exists && backUp.isEnabled && Self.firstNumber(backUp.label) != nil }, timeout: 20),
              let selected = Self.firstNumber(backUp.label), selected > 0 else {
            return XCTFail("Select All Not Backed Up selected no candidates. Seed fresh media; an empty retry is not a pass.")
        }
        timeline.append("selection=\(selected); before=\(before)")
        let started = Date()
        backUp.tap()
        let confirm = app.buttons["backup.confirm"]
        guard wait(until: { !app.buttons["select.done"].exists || confirm.exists }, timeout: 20) else {
            return XCTFail("Back Up did not leave selection mode or present its confirmation.")
        }
        if confirm.exists { confirm.tap() }
        guard wait(until: { !app.buttons["select.done"].exists && !confirm.exists }, timeout: 20) else {
            return XCTFail("Backup did not start after confirmation.")
        }

        let screen = app.windows.firstMatch.frame
        var tab = "Library"
        var nextTabChange = Date().addingTimeInterval(5)
        var firstAppearance: Date?
        var absentSince: Date?
        var lastAbsentSample: Date?
        var longestAbsence: TimeInterval = 0
        var activityAbsentSince: Date?
        var activityLastAbsent: Date?
        var longestActivityAbsence: TimeInterval = 0
        var maximumCount = 0
        var minimumCount: Int?
        var firstTotal: Int?
        var completed = false
        var finalCounts: [String: Int] = [:]
        var lastEvent = ""
        var largestSampleGap: TimeInterval = 0
        var previousSample: Date?
        let deadline = started.addingTimeInterval(15 * 60)
        let expectsOutage = (Int(environment["HOMESPUN_SMOOTH_OUTAGE"] ?? "") ?? 0) > 0
        var waitingLibrarySamples = 0, waitingActivitySamples = 0
        var capturedWaiting = Set<String>()

        while Date() < deadline {
            let tickStarted = Date()
            // One XCTest hierarchy snapshot per tick: separate attribute queries can otherwise
            // mix two different frames of a busy run and invent a disappearance or a count reset.
            let hierarchy = app.debugDescription
            let observed = Date()
            if let previousSample { largestSampleGap = max(largestSampleGap, observed.timeIntervalSince(previousSample)) }
            previousSample = observed
            let lines = hierarchy.components(separatedBy: "\n")
            let progress = lines.first { $0.contains("identifier: 'job.progress'") }
            let label = progress.flatMap(Self.label) ?? ""
            let visible = progress.flatMap(Self.frame).map {
                !$0.isEmpty && screen.contains(CGPoint(x: $0.midX, y: $0.midY))
            } ?? false
            let now = lines.first { $0.contains("identifier: 'activity.now'") }.flatMap(Self.label) ?? ""
            let phase = lines.first { $0.contains("identifier: 'activity.phase'") }.flatMap(Self.value)
            let remote = lines.filter {
                $0.contains("identifier: 'activity.remote'") || $0.contains("identifier: 'queue.remote'")
            }.compactMap(Self.label).joined(separator: " | ")
            let problems = Self.problemLines(lines)
            let workRemains = !now.isEmpty || !remote.isEmpty || lines.contains { line in
                line.contains("identifier: 'asset'") && ["Waiting", "Backing up", "Compact copy in progress"]
                    .contains(Self.value(line) ?? "")
            }
            let elapsed = observed.timeIntervalSince(started)
            let waiting = lines.filter { $0.contains("identifier: 'asset'") && Self.value($0) == "Waiting" }.count
            let working = lines.filter { $0.contains("identifier: 'asset'") && Self.value($0) == "Backing up" }.count
            let event = "\(tab)\t\(visible)\t\(label)\t\(now)\t\(remote)\t\(problems.joined(separator: " | "))\twaiting=\(waiting),working=\(working)"
            timeline.append(String(format: "%.3f\t", elapsed) + event)
            if event != lastEvent {
                print(String(format: "SMOOTH %.3f ", elapsed) + event)
                lastEvent = event
            }

            if !problems.isEmpty {
                violations.insert("Needs-attention / Try Again was shown: \(problems.joined(separator: " | "))")
            }
            if label.hasPrefix("Waiting for ") {
                if tab == "Library", waiting > 0 {
                    waitingLibrarySamples += 1
                    if working > 5 { violations.insert("Deferred items kept spinning: \(working) visible working badges during connection wait.") }
                }
                if tab == "Activity" {
                    waitingActivitySamples += 1
                    if !now.hasPrefix("Waiting for ") { violations.insert("Activity disagreed with the waiting accessory: \(now)") }
                }
                if capturedWaiting.insert(tab).inserted {
                    let attachment = XCTAttachment(string: hierarchy)
                    attachment.name = "Waiting hierarchy \(tab)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    let screenshot = XCTAttachment(screenshot: app.screenshot())
                    screenshot.name = "Waiting \(tab)"
                    screenshot.lifetime = .keepAlways
                    add(screenshot)
                }
            }
            if visible {
                if firstAppearance == nil { firstAppearance = observed }
                if let absentSince, let lastAbsentSample {
                    longestAbsence = max(longestAbsence, lastAbsentSample.timeIntervalSince(absentSince))
                    self.noteGap(absentSince, lastAbsentSample, started, &timeline, &violations)
                }
                absentSince = nil
                lastAbsentSample = nil
                if let counts = Self.counts(progress.flatMap(Self.value) ?? label) {
                    if let firstTotal, counts.total != firstTotal {
                        violations.insert("Accessory total changed from \(firstTotal) to \(counts.total).")
                    }
                    if firstTotal == nil { firstTotal = counts.total }
                    if counts.total != selected {
                        violations.insert("Accessory total \(counts.total) does not match the \(selected)-item selection.")
                    }
                    if counts.done < maximumCount {
                        violations.insert("Accessory count went backwards: \(maximumCount) to \(counts.done).")
                    }
                    maximumCount = max(maximumCount, counts.done)
                    minimumCount = min(minimumCount ?? counts.done, counts.done)
                } else if label != "Preparing backup" && !label.hasPrefix("Preparing backup,") {
                    violations.insert("Unparseable running accessory: \(label)")
                }
            } else if firstAppearance != nil, workRemains {
                if absentSince == nil { absentSince = observed }
                lastAbsentSample = observed
                if let absentSince { longestAbsence = max(longestAbsence, observed.timeIntervalSince(absentSince)) }
            }
            if tab == "Activity", now.isEmpty, workRemains, firstAppearance != nil {
                if activityAbsentSince == nil { activityAbsentSince = observed }
                activityLastAbsent = observed
                if let activityAbsentSince {
                    longestActivityAbsence = max(longestActivityAbsence, observed.timeIntervalSince(activityAbsentSince))
                }
            } else {
                if let activityAbsentSince, let activityLastAbsent {
                    noteGap(activityAbsentSince, activityLastAbsent, started, &timeline, &violations, component: "Activity status")
                }
                activityAbsentSince = nil
                activityLastAbsent = nil
            }

            // Remote encodes are NOT completion. Activity's global remote row covers off-screen
            // items; a final filter census proves all selected items have verified, finished copies.
            if tab == "Activity", (phase == "done" || now.isEmpty && remote.isEmpty),
               lines.contains(where: { $0.contains("identifier: 'activity.run'") }) {
                guard showTab("Library", app) else { continue }
                tab = "Library"
                finalCounts = filterCounts(app)
                timeline.append(String(format: "%.3f completion census: ", Date().timeIntervalSince(started)) + "\(finalCounts)")
                let savedBefore = (before["readyToFree"] ?? 0) + (before["atHome"] ?? 0)
                let savedNow = (finalCounts["readyToFree"] ?? 0) + (finalCounts["atHome"] ?? 0)
                if finalCounts["notBackedUp"] == 0, finalCounts["needsAttention"] == 0,
                   savedNow >= savedBefore + selected {
                    completed = true
                    if let absentSince, let lastAbsentSample {
                        longestAbsence = max(longestAbsence, lastAbsentSample.timeIntervalSince(absentSince))
                        noteGap(absentSince, lastAbsentSample, started, &timeline, &violations)
                    }
                    break
                }
                nextTabChange = Date().addingTimeInterval(5)
            }
            if observed >= nextTabChange {
                let target = tab == "Library" ? "Activity" : "Library"
                if showTab(target, app) { tab = target }
                nextTabChange = Date().addingTimeInterval(5)
            }
            let untilNextSample = 0.5 - Date().timeIntervalSince(tickStarted)
            if untilNextSample > 0 { Thread.sleep(forTimeInterval: untilNextSample) }
        }
        if let absentSince, let lastAbsentSample, !completed {
            noteGap(absentSince, lastAbsentSample, started, &timeline, &violations)
        }
        if let activityAbsentSince, let activityLastAbsent {
            noteGap(activityAbsentSince, activityLastAbsent, started, &timeline, &violations, component: "Activity status")
        }
        timeline.append("completed=\(completed); selected=\(selected); final=\(finalCounts); "
            + "longest accessory absence=\(longestAbsence); longest Activity absence=\(longestActivityAbsence); "
            + "largest actual sample gap=\(largestSampleGap); count min=\(minimumCount ?? 0); count max=\(maximumCount); total=\(firstTotal ?? 0)")
        XCTAssertNotNil(firstAppearance, "A manual backup never showed its status accessory.")
        XCTAssertLessThanOrEqual(longestAbsence, 1.5, "Running status disappeared while selected work remained.")
        XCTAssertLessThanOrEqual(longestActivityAbsence, 1.5, "Activity's Backing up status disappeared while selected work remained.")
        XCTAssertTrue(violations.isEmpty, violations.sorted().joined(separator: "\n"))
        if expectsOutage {
            XCTAssertGreaterThan(waitingLibrarySamples, 0, "The outage never showed waiting grid badges.")
            XCTAssertGreaterThan(waitingActivitySamples, 0, "The outage never showed Activity and the accessory waiting together.")
        }
        XCTAssertTrue(completed, "The \(selected)-item selection did not finish within 15 minutes; final=\(finalCounts).")
    }

    private func noteGap(_ from: Date, _ to: Date, _ started: Date, _ timeline: inout [String],
                         _ violations: inout Set<String>, component: String = "Accessory") {
        let duration = to.timeIntervalSince(from)
        guard duration > 1.5 else { return }
        let message = String(format: "%@ hidden %.3f–%.3f (%.3f s) while work remained.", component,
                             from.timeIntervalSince(started), to.timeIntervalSince(started), duration)
        timeline.append(message)
        violations.insert(message)
        print("SMOOTH \(message)")
    }

    @MainActor private func filterCounts(_ app: XCUIApplication) -> [String: Int] {
        app.descendants(matching: .any)["grid.filter"].firstMatch
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let all = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'All Items'")).firstMatch
        guard all.waitForExistence(timeout: 5) else { XCTFail("Library filter menu did not open."); return [:] }
        let filters = ["notBackedUp": "Not Backed Up", "needsAttention": "Needs Attention",
                       "readyToFree": "Ready to Free Up", "atHome": "Original at Home", "copyLater": "Compact Copy Later"]
        var result: [String: Int] = [:]
        for (id, title) in filters {
            let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            if item.exists { result[id] = Self.firstNumber(item.label) }
        }
        all.tap()
        _ = wait(until: { !all.exists }, timeout: 5)
        return result
    }

    @MainActor private func wait(until condition: @escaping () -> Bool, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor @discardableResult private func showTab(_ title: String, _ app: XCUIApplication) -> Bool {
        func shown() -> Bool {
            let tab = app.tab(title)
            if tab.exists, tab.isSelected { return true }
            let heading = app.screenTitle(title)
            return heading.exists && app.isOnScreen(heading)
        }
        let deadline = Date().addingTimeInterval(20)
        repeat {
            if shown() { return true }
            let tab = app.tab(title)
            if tab.exists, tab.isHittable {
                tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            } else if let list = app.contentLists.last {
                // Reveal a minimised tab bar without an app-wide, screen-relative gesture.
                list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                    .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)))
            }
            if wait(until: shown, timeout: 2) { return true }
        } while Date() < deadline
        XCTFail("Could not open \(title) during backup.")
        return false
    }

    private static func firstNumber(_ text: String) -> Int? {
        text.split(whereSeparator: { !$0.isNumber && $0 != "," }).compactMap {
            Int($0.replacingOccurrences(of: ",", with: ""))
        }.first
    }

    private static func counts(_ label: String) -> (done: Int, total: Int)? {
        guard let range = label.range(of: #"(?:Backing up )?(\d[\d,]*) of (\d[\d,]*)"#, options: .regularExpression) else { return nil }
        let numbers = label[range].split(whereSeparator: { !$0.isNumber && $0 != "," }).compactMap {
            Int($0.replacingOccurrences(of: ",", with: ""))
        }
        return numbers.count == 2 ? (numbers[0], numbers[1]) : nil
    }

    private static func label(_ line: String) -> String? {
        guard let start = line.range(of: "label: '") else { return nil }
        let tail = line[start.upperBound...]
        guard let end = tail.range(of: "', value:") ?? tail.range(of: "', identifier:") else {
            return tail.lastIndex(of: "'").map { String(tail[..<$0]) }
        }

        return String(tail[..<end.lowerBound])
    }

    private static func value(_ line: String) -> String? {
        guard let start = line.range(of: "value: ") else { return nil }
        return String(line[start.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
    }

    private static func frame(_ line: String) -> CGRect? {
        guard let range = line.range(of: #"\{\{[-\d.]+, [-\d.]+\}, \{[-\d.]+, [-\d.]+\}\}"#,
                                     options: .regularExpression) else { return nil }
        let numbers = line[range].split(whereSeparator: { !$0.isNumber && $0 != "." && $0 != "-" })
            .compactMap { Double($0) }
        guard numbers.count == 4 else { return nil }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    }

    private static func problemLines(_ lines: [String]) -> [String] {
        var result = Set<String>()
        var problemIndent: Int?
        for line in lines {
            let indent = line.prefix(while: \.isWhitespace).count
            if let depth = problemIndent, indent <= depth { problemIndent = nil }
            if line.contains("identifier: 'library.queueProblem'") || line.contains("identifier: 'library.backupHint'")
                || line.contains("identifier: 'activity.queueProblem'") {
                problemIndent = indent
            }
            guard let label = label(line) else { continue }
            if problemIndent != nil || label.localizedCaseInsensitiveContains("needs attention")
                || label.localizedCaseInsensitiveContains("need attention") || label == "Try Again" {
                result.insert(label)
            }
        }
        return result.sorted()
    }
}
