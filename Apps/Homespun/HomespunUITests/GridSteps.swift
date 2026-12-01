// SPDX-License-Identifier: Apache-2.0
import UIKit
import XCTest

/// Steps shared by the workflow tests: pair, select in the Library, back up, and check Activity.
extension XCUIApplication {
    @MainActor func launchWithFeatures() {
        launchEnvironment["HOMESPUN_RELEASE_FEATURES"] = "1"
        launchForTesting()
    }

    @MainActor func launchForTesting() {
        if ProcessInfo.processInfo.environment["HOMESPUN_ISOLATED_LOCAL"] == "1" {
            precondition(ProcessInfo.processInfo.environment["HOMESPUN_DISCOVER_ONLY"] == "",
                         "Isolated runs must disable discovery before launch.")
            if let address = ProcessInfo.processInfo.environment["HOMESPUN_SERVER"], !address.isEmpty {
                let url = URLComponents(string: address.contains("://") ? address : "https://\(address)")
                precondition(url?.scheme == "https" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url?.host ?? "")
                    && (8890...8899).contains(url?.port ?? 0), "Invalid isolated server before launch.")
            }
            launchEnvironment["HOMESPUN_DISCOVER_ONLY"] = ""
        }
        launch()
    }

    /// Menus can be PopUpButton in modern AX attributes but Button in legacy attributes.
    @MainActor func identified(_ identifier: String) -> XCUIElement {
        descendants(matching: .any).matching(identifier: identifier).element(boundBy: 0)
    }

    /// Pairs with the server at `address` using a code from `homespun-server pair`, unless
    /// already paired, and waits until it's connected. Goes through setup from the Library's Set Up
    /// notice: Connect Another Way › Enter Address and Code, then Ready, and Not Now on the estimate.
    /// `shareAnalytics` answers the analytics page (asked once, after Ready); off by default.
    @MainActor func pair(address: String, code: String, shareAnalytics: Bool = false, file: StaticString = #filePath,
                         line: UInt = #line) {
        if ProcessInfo.processInfo.environment["HOMESPUN_ISOLATED_LOCAL"] == "1" {
            let url = URLComponents(string: address.contains("://") ? address : "https://\(address)")
            precondition(url?.scheme == "https" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url?.host ?? "")
                && (8890...8899).contains(url?.port ?? 0), "Isolated pairing must use an approved loopback port.")
        }
        let connect = buttons["connect.open"]
        if connect.waitForExistence(timeout: 5) {
            connect.tap()
            // The Local Network promises come once, then setup looks on the Wi‑Fi. Every page after
            // that (still looking, a server found, the question) offers Connect Another Way.
            let promises = buttons["network.continue"]
            if promises.waitForExistence(timeout: 5) { promises.tap() }
            let other = buttons["setup.otherWays"].firstMatch
            let enter = buttons["other.address"]
            let deadline = Date().addingTimeInterval(30)
            while !enter.exists, Date() < deadline {
                if other.exists, other.isHittable { other.tap() }
                _ = enter.waitForExistence(timeout: 2)
            }
            XCTAssertTrue(enter.exists, "no way to enter an address", file: file, line: line)
            enter.tap()
            let addressField = textFields["server.address"]
            XCTAssertTrue(addressField.waitForExistence(timeout: 10), file: file, line: line)
            // Both fields are kept from an earlier try (L6); empty ones show their placeholders.
            func replace(_ field: XCUIElement, placeholder: String, with text: String) {
                // At the end of what's there, so deleting removes all of it.
                field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
                if let kept = field.value as? String, !kept.isEmpty, kept != placeholder {
                    field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: kept.count))
                }
                field.typeText(text)
            }
            replace(addressField, placeholder: "192.168.1.20:8787", with: address)
            replace(textFields["pair.code"], placeholder: "XXXX-XXXX", with: code)
            buttons["pair.submit"].tap()
            let ready = buttons["ready.continue"]
            XCTAssertTrue(ready.waitForExistence(timeout: 30), "not paired with \(address)", file: file, line: line)
            ready.tap()
            let analytics = buttons[shareAnalytics ? "analytics.share" : "analytics.dontShare"]
            if analytics.waitForExistence(timeout: 5) { analytics.tap() }
            let photos = buttons["photos.continue"]
            if photos.waitForExistence(timeout: 3) {
                photos.tap()
                let full = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Full Access"].firstMatch
                if full.waitForExistence(timeout: 10) { full.tap() }
            }
            // The estimate before the first task; with nothing to back up, setup ends by itself.
            let notNow = buttons["estimate.notNow"]
            if notNow.waitForExistence(timeout: 30) {
                notNow.tap()
                if !notNow.waitForNonExistence(timeout: 5), notNow.exists, notNow.isHittable {
                    XCTContext.runActivity(named: "setup dismissal tap not delivered; retrying once") { activity in
                        let shot = XCTAttachment(screenshot: screenshot())
                        shot.lifetime = .keepAlways
                        activity.add(shot)
                    }
                    notNow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                }
                guard notNow.waitForNonExistence(timeout: 10) else {
                    XCTFail("the setup estimate didn't close; cannot interact with the Library behind it",
                            file: file, line: line)
                    return
                }
            }
        }
        XCTAssertTrue(isConnected(), "server not reachable", file: file, line: line)
    }

    /// Opens a tab by its title.
    /// Scrolling down minimises the tab bar (the Library opens at the newest items), so a tab
    /// may need a scroll up before it can be tapped; tries a few times until it's selected.
    /// A tab: in the tab bar (iPhone), or in iPhone Duo's vertical bar strip, where it's a radio
    /// button on the inner display and a plain button on the cover.
    @MainActor func tab(_ title: String) -> XCUIElement {
        let strip = buttons.matching(NSPredicate(format: "identifier == %@ OR (label == %@ AND identifier BEGINSWITH 'tab.')",
                                                 "tab." + title.lowercased(), title)).firstMatch
        for candidate in [tabBars.buttons[title], radioButtons[title], strip] where candidate.exists { return candidate }
        return tabBars.buttons[title]
    }

    @MainActor func tabFrames() -> [String: CGRect] {
        Dictionary(uniqueKeysWithValues: ["Library", "Activity", "Server"].compactMap {
            let element = tab($0)
            return element.exists ? ($0, element.frame) : nil
        })
    }

    @MainActor func assertTabFrames(_ before: [String: CGRect], file: StaticString = #filePath, line: UInt = #line) {
        let now = tabFrames()
        XCTAssertEqual(Set(now.keys), Set(before.keys), "tabs disappeared", file: file, line: line)
        for (title, frame) in before {
            guard let actual = now[title] else { continue }
            XCTAssertEqual(actual.minX, frame.minX, accuracy: 0.5, title, file: file, line: line)
            XCTAssertEqual(actual.minY, frame.minY, accuracy: 0.5, title, file: file, line: line)
            XCTAssertEqual(actual.width, frame.width, accuracy: 0.5, title, file: file, line: line)
            XCTAssertEqual(actual.height, frame.height, accuracy: 0.5, title, file: file, line: line)
        }
    }

    @MainActor func behind() -> (changes: Double, samples: Double) {
        var values: [String: Double] = [:]
        for part in descendants(matching: .any)["perf.monitor"].firstMatch.label.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, let value = Double(pair[1]) { values[String(pair[0])] = value }
        }
        return (values["behind.changes"] ?? .nan, values["behind.samples"] ?? .nan)
    }

    /// Whether an element is on screen, from its frame (asking whether far-off cells are hittable
    /// fails the test instead of answering).
    @MainActor func isOnScreen(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame, screen = windows.firstMatch.frame
        return !frame.isEmpty && screen.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    /// Waits for a tab, wherever the device puts tabs.
    @MainActor func hasTab(_ title: String, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if tab(title).exists { return true }
            usleep(250_000)
        } while Date() < deadline
        return false
    }

    /// A screen's title: a navigation bar on an iPhone; on iPhone Duo, where bar items move to the
    /// strip, a header with the title as its label.
    @MainActor func screenTitle(_ title: String) -> XCUIElement {
        let bar = navigationBars.matching(NSPredicate(format: "identifier ==[c] %@", title)).firstMatch
        if bar.exists { return bar }
        let header = descendants(matching: .any).matching(NSPredicate(format: "label ==[c] %@ AND elementType != %d",
                                                                      title, XCUIElement.ElementType.button.rawValue)).firstMatch
        return header.exists ? header : bar
    }

    /// Waits for a screen's title, wherever the device shows it.
    @MainActor func hasScreen(_ title: String, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if screenTitle(title).exists { return true }
            usleep(250_000)
        } while Date() < deadline
        return false
    }

    /// Goes back one screen: the navigation bar's Back on an iPhone, the strip's on iPhone Duo. On a
    /// wide screen (the open Duo) a page opened from a tab's list has no Back, since the list is still
    /// beside it, so without a Back button this does nothing (a bar's first button there is
    /// something else, such as More).
    @MainActor func goBack(from title: String? = nil) {
        let close = descendants(matching: .any)["item.close"].firstMatch
        if close.exists {
            return close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        // The strip's buttons on the open Duo say they can't be hit, though they can.
        let strip = descendants(matching: .any)["BackButton"]
        // Relative to the element: screen coordinates are rotated on the open Duo.
        if strip.waitForExistence(timeout: 1) {
            return strip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        guard windows.firstMatch.frame.width < 700 else { return }
        let bar = title.map { screenTitle($0) }.flatMap { $0.elementType == .navigationBar ? $0 : nil }
            ?? navigationBars.firstMatch
        let inBar = bar.buttons.firstMatch
        if inBar.exists, inBar.isHittable { inBar.tap() }
    }

    /// The automatic mode control on its page (Server › Automatic Mode): a switch on an iPhone, a
    /// checkbox on iPhone Duo's inner display.
    @MainActor var automaticToggle: XCUIElement { descendants(matching: .any)["automatic.toggle"] }

    /// Opens Server › Automatic Mode.
    @MainActor func openAutomaticMode(file: StaticString = #filePath, line: UInt = #line) {
        openTab("Server")
        let row = buttons["settings.automatic"]
        XCTAssertTrue(reveal(row), "no Automatic Mode row", file: file, line: line)
        row.tap()
        // A busy simulator can drop the first tap.
        if !automaticToggle.waitForExistence(timeout: 10), row.exists, row.isHittable { row.tap() }
        XCTAssertTrue(automaticToggle.waitForExistence(timeout: 10), "no Automatic Mode page", file: file, line: line)
    }

    /// Never drag a switch in a pushed page: iOS can interpret that as a navigation pop.
    @MainActor func tapSwitch(_ toggle: XCUIElement) {
        let control = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        control.tap()
    }

    @MainActor @discardableResult
    func turnOnSwitch(_ toggle: XCUIElement, asks outcome: XCUIElement,
                      file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let control = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        let ready = Date().addingTimeInterval(10)
        while Date() < ready, !(control.exists && control.isHittable && control.isEnabled) { usleep(250_000) }
        guard control.exists, control.isHittable, control.isEnabled, !sheets.firstMatch.exists,
              !alerts.firstMatch.exists else {
            XCTFail("switch page is not ready", file: file, line: line)
            return false
        }
        for attempt in 0...1 {
            control.tap()
            if outcome.waitForExistence(timeout: 10) { return true }
            guard toggle.exists, screenTitle("Automatic Mode").exists else {
                XCTFail("switch tap left the Automatic Mode page", file: file, line: line)
                return false
            }
            guard control.value as? String == "0" else {
                XCTFail("product bug: switch is on but nothing was asked", file: file, line: line)
                return false
            }
            guard !sheets.firstMatch.exists, !alerts.firstMatch.exists else {
                XCTFail("switch presented an unexpected question", file: file, line: line)
                return false
            }
            if attempt == 0 {
                XCTContext.runActivity(named: "switch tap not delivered; retrying once") { activity in
                    let shot = XCTAttachment(screenshot: screenshot())
                    shot.lifetime = .keepAlways
                    activity.add(shot)
                }
            }
        }
        XCTFail("switch tap was not delivered after one retry", file: file, line: line)
        return false
    }

    @MainActor func assertSwitch(_ toggle: XCUIElement, value: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, toggle.value as? String != value { usleep(250_000) }
        XCTAssertEqual(toggle.value as? String, value, file: file, line: line)
    }

    /// Turns automatic mode on from its page for everything not backed up yet (Debug builds have
    /// the purchase), and lets it send notifications.
    @MainActor func turnOnAutomaticMode(file: StaticString = #filePath, line: UInt = #line) {
        if !automaticToggle.exists { openAutomaticMode(file: file, line: line) }
        let everything = buttons["Everything not backed up yet"].firstMatch
        guard turnOnSwitch(automaticToggle, asks: everything, file: file, line: line) else { return }
        everything.tap()
        // iOS asks once whether Homespun may send notifications.
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 10) { allow.tap() }
        XCTAssertTrue(automaticToggle.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertEqual(automaticToggle.value as? String, "1", "automatic mode isn't on", file: file, line: line)
    }

    /// On iPhone Duo the tabs are in the vertical bar strip, where they're radio buttons.
    @MainActor func openTab(_ title: String) {
        _ = hasTab(title, timeout: 10)
        for _ in 0..<5 {
            let bar = tabBars.buttons[title]
            if bar.exists {
                // iPhone: a minimised tab bar comes back when the content scrolls up.
                if bar.isSelected { return }
                if bar.isHittable { bar.tap() } else { swipeDown() }
            } else if let strip = stripTab(title) {
                // iPhone Duo's strip, at the trailing edge: its tabs say they can't be hit, though they can.
                if strip.isSelected { return }
                strip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            } else {
                swipeDown()
            }
            usleep(1_500_000)
            let now = tab(title)
            if now.exists, now.isSelected { return }
        }
    }

    /// A tab in iPhone Duo's vertical strip: a radio button or button at the screen's trailing edge.
    @MainActor private func stripTab(_ title: String) -> XCUIElement? {
        let candidate = radioButtons[title].exists ? radioButtons[title]
            : buttons.matching(NSPredicate(format: "identifier == %@", "tab." + title.lowercased())).firstMatch
        guard candidate.exists else { return nil }
        let width = windows.firstMatch.frame.width
        return candidate.frame.midX > width * 0.8 ? candidate : nil
    }

    /// Swipes up on a scrolling list or page, newest first (a sheet's, before what's under it). On the
    /// open iPhone Duo the screen's middle is the fold, so swiping the lists themselves is what works.
    /// The scrolling lists on screen, hittable ones first. On the open Duo, lists can report not
    /// hittable although swiping them works (and the app-wide swipe does nothing there).
    @MainActor var contentLists: [XCUIElement] {
        let lists = (collectionViews.allElementsBoundByIndex + scrollViews.allElementsBoundByIndex
                     + tables.allElementsBoundByIndex).filter { $0.exists && $0.frame.height > 200 }
        let hittable = lists.filter(\.isHittable)
        return hittable.isEmpty ? lists.filter { frame.intersects($0.frame) } : hittable
    }

    @MainActor func swipeUpInContent(attempt: Int = 0) {
        let lists = contentLists
        guard !lists.isEmpty else { return swipeUp() }
        lists.reversed()[attempt % lists.count].swipeUp()
    }

    /// Swipes down on a scrolling list a little, newest first (the counterpart of `swipeUpInContent`).
    @MainActor func swipeDownInContent(near element: XCUIElement? = nil) {
        let lists = contentLists
        let x = element.map { $0.frame.midX }
        guard let list = lists.last(where: { list in x.map { list.frame.minX <= $0 && $0 <= list.frame.maxX } ?? true })
        else { return swipeDown() }
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)))
    }

    /// Scrolls the current screen until the element exists (lists load rows lazily).
    /// If the swipes carried the list past it (rows above the top are unloaded too), it scrolls back.
    @MainActor @discardableResult func scrollTo(_ element: XCUIElement, swipes: Int = 8) -> Bool {
        var left = swipes
        while !element.exists, left > 0 {
            swipeUpInContent(attempt: swipes - left)
            left -= 1
        }
        if element.waitForExistence(timeout: 2) { return true }
        left = swipes
        while !element.exists, left > 0 {
            if let list = contentLists.last { list.swipeDown() } else { swipeDown() }
            left -= 1
        }
        return element.waitForExistence(timeout: 2)
    }

    /// Whether the Server tab says the server is connected (waits a little), back on Library.
    @MainActor func isConnected(timeout: TimeInterval = 30) -> Bool {
        openTab("Server")
        let status = descendants(matching: .any)["server.status"]
        let connected = NSPredicate(format: "label CONTAINS 'Connected' OR value CONTAINS 'Connected'")
        let deadline = Date().addingTimeInterval(timeout)
        var ok = false
        var waited = 0
        while Date() < deadline {
            if status.exists, connected.evaluate(with: status) { ok = true; break }
            sleep(1)
            waited += 1
            // A busy simulator can drop the tab switch; try it again now and then.
            if waited % 5 == 0, !status.exists { openTab("Server") }
        }
        openTab("Library")
        return ok
    }

    /// A slow simulator can lose a swipe. Observe the page before trying exactly once more.
    @MainActor func pageItem(older: Bool, file: StaticString = #filePath, line: UInt = #line,
                             gesture: (() -> Void)? = nil) {
        let viewer = descendants(matching: .any)["item.viewer"].firstMatch
        let state = staticTexts["item.state"].firstMatch
        let before = viewer.value as? String
        let sentence = state.exists ? state.label : nil
        let swipe = gesture ?? {
            let start: CGFloat = older ? 0.2 : 0.8
            let end: CGFloat = older ? 0.8 : 0.2
            viewer.coordinate(withNormalizedOffset: CGVector(dx: start, dy: 0.35))
                .press(forDuration: 0.05, thenDragTo: viewer.coordinate(withNormalizedOffset: CGVector(dx: end, dy: 0.35)),
                       withVelocity: .fast, thenHoldForDuration: 0)
        }
        for _ in 0..<2 {
            swipe()
            let deadline = Date().addingTimeInterval(4)
            repeat {
                if !viewer.exists { return XCTFail("a horizontal swipe closed the viewer", file: file, line: line) }
                if let before, let shown = viewer.value as? String, shown != before { return }
                if before == nil, let sentence, state.exists, state.label != sentence { return }
                usleep(200_000)
            } while Date() < deadline
        }
        XCTFail("the viewer didn't page after two swipes", file: file, line: line)
    }

    /// Grid items, optionally only those with this badge (`Badge.label` in the app).
    func gridItems(_ badge: String? = nil) -> XCUIElementQuery {
        let predicate = badge.map { NSPredicate(format: "identifier == 'asset' AND value BEGINSWITH %@", $0) }
            ?? NSPredicate(format: "identifier == 'asset'")
        return descendants(matching: .any).matching(predicate)
    }

    @MainActor func pendingBackupItems() -> XCUIElementQuery {
        gridItems().matching(NSPredicate(format: "value IN {'Waiting', 'Backing up', 'Compact copy in progress'}"))
    }

    /// Selects the newest `count` items that aren't backed up, compacts them, and waits until
    /// done. Returns how many were selected.
    @MainActor func compactNewest(_ count: Int, matching: NSPredicate? = nil,
                                  file: StaticString = #filePath, line: UInt = #line) -> Int {
        compactOnScreen(count, newest: true, matching: matching, file: file, line: line)
    }

    /// The same with the oldest items on screen: CI's synthetic photos (`EXTRA=`, the newest) are too
    /// small to be made smaller, so they'd be kept as they are and never be ready to free up.
    @MainActor func compactOldestOnScreen(_ count: Int, file: StaticString = #filePath, line: UInt = #line) -> Int {
        compactOnScreen(count, newest: false, file: file, line: line)
    }

    @MainActor private func compactOnScreen(_ count: Int, newest: Bool, matching: NSPredicate? = nil,
                                           file: StaticString, line: UInt) -> Int {
        let selected = startCompacting(count, newest: newest, matching: matching, file: file, line: line)
        let busy = pendingBackupItems()
        let progress = descendants(matching: .any)["job.progress"]
        let deadline = Date().addingTimeInterval(900)
        repeat { sleep(2) } while (busy.count > 0 || progress.exists) && Date() < deadline
        XCTAssertEqual(busy.count, 0, "items still working after 15 minutes", file: file, line: line)
        XCTAssertFalse(progress.exists, "local work still running after 15 minutes", file: file, line: line)
        return selected
    }

    /// Selects and starts a backup, without waiting for transfers or server processing.
    @MainActor func startCompacting(_ count: Int, newest: Bool = true, matching: NSPredicate? = nil,
                                   file: StaticString = #filePath, line: UInt = #line) -> Int {
        let candidates = matching.map { gridItems("Not backed up").matching($0) } ?? gridItems("Not backed up")
        XCTAssertTrue(candidates.firstMatch.waitForExistence(timeout: 20), "the grid shows nothing to compact",
                      file: file, line: line)
        buttons["select.start"].tap()
        XCTAssertTrue(hasScreen("Select Items", timeout: 5), "Select did not enter selection mode",
                      file: file, line: line)
        var tapBounds: CGRect?
        if !newest {
            let screen = windows.firstMatch.frame
            if screen.width > 500 {
                let top = navigationBars.allElementsBoundByIndex.map(\.frame)
                    .filter { $0.width > screen.width / 2 && $0.intersects(screen) }
                    .map(\.maxY).max() ?? screen.minY
                let bounds = CGRect(x: screen.minX, y: top + 8, width: screen.width,
                                    height: max(0, screen.maxY - top - 16))
                tapBounds = bounds
                // Duo reports clipped cells as hittable, but their native hit point can land on the toolbar.
                if let clipped = candidates.allElementsBoundByIndex.first(where: {
                    let frame = $0.frame
                    return frame.minY < bounds.minY && frame.maxY > screen.minY && isOnScreen($0)
                }) {
                    let grid = collectionViews["grid"]
                    let from = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
                    let delta = min(220, max(80, bounds.minY - clipped.frame.minY + 16))
                    from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: delta)),
                               withVelocity: .slow, thenHoldForDuration: 0)
                }
            }
        }
        // In the grid's order (oldest first).
        let all = candidates.allElementsBoundByIndex.filter {
            isOnScreen($0) && $0.isHittable && (tapBounds?.contains($0.frame) ?? true)
        }
        let chosen = Array(newest ? all.suffix(min(count, all.count)) : all.prefix(min(count, all.count)))
        for item in chosen {
            if tapBounds != nil {
                item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            } else {
                item.tap()
            }
        }
        XCTAssertTrue(hasScreen("\(chosen.count) Selected", timeout: 5), "selection count",
                      file: file, line: line)
        buttons["compact.selected"].tap()
        return chosen.count
    }

    /// Picks an option from a Library menu, including menus in iPhone Duo's strip.
    @MainActor func choose(_ menu: String, _ item: String, file: StaticString = #filePath, line: UInt = #line) {
        descendants(matching: .any)[menu].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let option = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5), "no \(item)", file: file, line: line)
        option.tap()
        sleep(1)
    }

    /// Opens Activity's latest run and checks every item finished without failing. Returns the
    /// statuses, back on Library.
    @MainActor func checkActivity(file: StaticString = #filePath, line: UInt = #line) -> [String] {
        openTab("Activity")
        _ = hasScreen("Activity", timeout: 5)
        let run = descendants(matching: .any).matching(identifier: "activity.run").firstMatch
        XCTAssertTrue(run.waitForExistence(timeout: 20), "no run in Activity", file: file, line: line)
        run.tap()
        let rows = descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'status.'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 10), "no items in the run", file: file, line: line)
        let failed = descendants(matching: .any).matching(identifier: "status.failed")
        XCTAssertEqual(failed.count, 0, failed.allElementsBoundByIndex.map(\.label).joined(separator: "; "),
                       file: file, line: line)
        let statuses = rows.allElementsBoundByIndex.map(\.identifier)
        goBack()
        openTab("Library")
        return statuses
    }

    /// Taps one of Free Up Space's compact copies. They're a UIKit row in a SwiftUI page, which
    /// XCTest doesn't scroll by itself: in a half-height sheet the row can be under the buttons at the
    /// bottom (a tap there lands on them), so the sheet is pulled up to full height first by its grabber
    /// (Close is on the left on an iPhone and on the right on the iPhone Duo's cover), then the page is
    /// scrolled if the row is still covered.
    @MainActor func tapCompactCopy(_ thumbnail: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let buttons = self.buttons["remove.confirm"]
        func covered() -> Bool { thumbnail.exists && buttons.exists && thumbnail.frame.maxY > buttons.frame.minY - 12 }
        func settle() { let end = Date().addingTimeInterval(3); while covered(), Date() < end { usleep(200_000) } }
        if covered() {
            let grabber = self.buttons["Sheet Grabber"].firstMatch
            let bar = navigationBars["Free Up Space"]
            let from = grabber.exists ? grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                                      : bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            from.press(forDuration: 0.1, thenDragTo: coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)),
                       withVelocity: .slow, thenHoldForDuration: 0.2)
            settle()
        }
        let amount = staticTexts["remove.bytes"]
        for _ in 0..<3 {
            guard covered(), amount.exists else { break }
            let from = amount.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let distance = thumbnail.frame.maxY - buttons.frame.minY + 40
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -distance)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
            settle()
        }
        XCTAssertFalse(covered(), "the compact copy is still under Free Up Space's buttons", file: file, line: line)
        thumbnail.tap()
    }

    /// The item viewer's page on screen (its photo). Tap or double-tap it rather than the viewer: XCTest
    /// taps a collection view near its corner, which on the viewer is the bottom toolbar.
    @MainActor func shownPage() -> XCUIElement {
        let pages = descendants(matching: .any).matching(identifier: "item.page")
        return pages.allElementsBoundByIndex.first { isOnScreen($0) } ?? pages.firstMatch
    }

    /// The share of the screen that isn't near black (the viewer's background).
    static func colourful(_ image: UIImage) -> Double {
        guard let cgImage = image.cgImage else { return 0 }
        let width = 60, height = 120
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        let bright = stride(from: 0, to: pixels.count, by: 4).filter { max(pixels[$0], pixels[$0 + 1], pixels[$0 + 2]) > 48 }
        return Double(bright.count) / Double(width * height)
    }
}
