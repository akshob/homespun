// SPDX-License-Identifier: Apache-2.0
import XCTest

/// iPhone Duo's inner display is one screen, held wide or tall, like Settings and Photos: the Library
/// is one grid across the whole width (no gap at the fold), Activity and Server show their list
/// beside what it opens (never an empty page), an item opens full screen with Details at the side, and
/// folding or unfolding at any point keeps the place without a crash.
///
/// Needs the iPhone Duo simulator, a server (`HOMESPUN_SERVER`, `HOMESPUN_PAIRING_CODE`) and
/// `DUO_POSE_FILE`: the test writes a pose there (landscape, portrait, laptop, folded) and waits
/// until the file is gone; `run-class.sh` with `DUO_POSES=1` folds and turns the simulator to match.
/// Pass all three with a `TEST_RUNNER_` prefix.
final class DuoLayoutUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testOneScreenInEveryPose() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let poses = environment["DUO_POSE_FILE"], let address = environment["HOMESPUN_SERVER"],
              let code = environment["HOMESPUN_PAIRING_CODE"] else {
            throw XCTSkip("Run on the iPhone Duo with run-class.sh and DUO_POSES=1.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips"]
        pose("landscape", file: poses)
        app.launchWithFeatures()
        checkLibrarySpan(app, pose: "launched open, landscape")
        app.pair(address: address, code: code)
        app.openTab("Library")
        if app.gridItems("Ready to free up").count < 2 { _ = app.compactOldestOnScreen(2) }

        for (name, columns) in [("landscape", 6), ("portrait", 5)] {
            pose(name, file: poses)
            XCTAssertTrue(app.wait(wide: name == "landscape"), "the screen didn't turn \(name)")
            checkGrid(app, columns: columns, pose: name)
            checkItem(app, pose: name)
            checkFreeUp(app, pose: name)
            checkActivity(app, pose: name)
            checkServer(app, pose: name)
        }

        // Partly folded, held tall like a laptop: the grid stays where it was (content doesn't move
        // for the fold; the system moves its own bars and sheets).
        app.openTab("Library")
        let flat = app.gridRow().map(\.frame)
        pose("laptop", file: poses)
        sleep(2)
        attach(app, "laptop, Library")
        XCTAssertEqual(app.gridRow().map(\.frame), flat, "the grid moved when half folded")
        XCTAssertEqual(app.state, .runningForeground)

        // Fold and unfold with pages open in every tab (nested stacks used to crash here).
        pose("landscape", file: poses)
        XCTAssertTrue(app.wait(wide: true))
        app.openTab("Server")
        XCTAssertTrue(app.scrollSidebar(to: app.buttons["settings.help"]), "no Help and About row")
        app.buttons["settings.help"].tap()
        XCTAssertTrue(app.buttons["help.report"].waitForExistence(timeout: 10), "no Help and About")
        app.openTab("Library")
        XCTAssertTrue(app.openItem(), "no item viewer")
        pose("folded", file: poses)
        XCTAssertTrue(app.wait(width: 0..<500), "didn't fold")
        attach(app, "folded, item open")
        XCTAssertEqual(app.state, .runningForeground, "crashed when folding")
        app.closeItem()
        XCTAssertTrue(app.openItem(), "no item viewer after folding")
        attach(app, "folded, another item")
        app.closeItem()
        checkGrid(app, columns: 4, pose: "folded")
        let accessory = app.descendants(matching: .any)["remove.originals"].firstMatch
        let serverTab = app.tab("Server")
        if accessory.exists, serverTab.exists, serverTab.frame.midX > app.windows.firstMatch.frame.width * 0.8 {
            XCTAssertLessThanOrEqual(accessory.frame.maxX, serverTab.frame.minX, "the floating status covers the folded tabs")
        }
        // Folding goes back to the list, and its pages open with Back.
        app.openTab("Server")
        let check = app.buttons["settings.check"]
        XCTAssertTrue(check.waitForExistence(timeout: 10) || app.scrollSidebar(to: check, up: true), "no Server list when folded")
        attach(app, "folded, Server")
        XCTAssertTrue(app.scrollSidebar(to: app.buttons["settings.help"]), "no Help and About row when folded")
        app.buttons["settings.help"].tap()
        XCTAssertTrue(app.buttons["help.report"].waitForExistence(timeout: 10), "Help and About didn't open when folded")
        // The visible Back (in the strip on the cover); a hidden one stays in the tree from the open layout.
        sleep(1)
        let back = app.buttons.matching(identifier: "BackButton").allElementsBoundByIndex
            .first { app.isOnScreen($0) && $0.frame.width > 20 }
        XCTAssertNotNil(back, "no Back after folding")
        back?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["help.report"].waitForNonExistence(timeout: 5), "Back didn't leave Help and About")
        XCTAssertTrue(app.scrollSidebar(to: check, up: true), "Back didn't return to the list")
        check.tap()
        XCTAssertTrue(app.descendants(matching: .any)["check.server"].waitForExistence(timeout: 10), "no Server Check when folded")
        pose("landscape", file: poses)
        XCTAssertTrue(app.wait(wide: true), "didn't unfold")
        XCTAssertEqual(app.state, .runningForeground, "crashed when unfolding")
        XCTAssertTrue(app.descendants(matching: .any)["check.server"].waitForExistence(timeout: 10),
                      "Server Check isn't beside the list after unfolding")
        XCTAssertTrue(app.buttons["settings.check"].exists, "no list after unfolding")
        attach(app, "unfolded again, Server")
    }

    @MainActor func testPreparingTheDemoOpen() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let poses = environment["DUO_POSE_FILE"], let address = environment["HOMESPUN_SERVER"],
              let code = environment["HOMESPUN_PAIRING_CODE"] else {
            throw XCTSkip("Run on the open iPhone Duo with DUO_POSES=1 and a test server.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips", "-resetDemo", "-holdDemoPreparation"]
        pose("landscape", file: poses)
        app.launchForTesting()
        app.pair(address: address, code: code)
        app.openTab("Server")
        XCTAssertTrue(app.scrollSidebar(to: app.buttons["settings.help"]))
        app.buttons["settings.help"].tap()
        let demo = app.buttons["help.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 10))
        demo.tap()
        let confirm = app.buttons["help.demo.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let preparing = app.descendants(matching: .any)["demo.prepare"]
        XCTAssertTrue(preparing.waitForExistence(timeout: 5))
        let title = app.staticTexts["setup.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(title.frame.width, 640, "the loading page isn't a centred column")
        attach(app, "Preparing, open")
        app.buttons["demo.prepare.cancel"].tap()
        XCTAssertTrue(preparing.waitForNonExistence(timeout: 10))
        XCTAssertTrue(demo.exists, "Cancel lost Help and About's navigation")
    }

    @MainActor func testStatusDoesNotCoverTheTabsAfterChangingColumns() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let poses = environment["DUO_POSE_FILE"], let address = environment["HOMESPUN_SERVER"],
              let code = environment["HOMESPUN_PAIRING_CODE"] else {
            throw XCTSkip("Run on the open iPhone Duo with DUO_POSES=1 and a test server.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips"]
        pose("landscape", file: poses)
        app.launchForTesting()
        app.pair(address: address, code: code)
        if app.gridItems("Ready to free up").count < 2 { _ = app.compactOldestOnScreen(2) }
        checkActivity(app, pose: "landscape")
        app.openTab("Server")
        XCTAssertTrue(app.descendants(matching: .any)["check.server"].waitForExistence(timeout: 15),
                      "the status intercepted the Server tab")
    }

    @MainActor func testVideosCompareSideBySide() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let poses = environment["DUO_POSE_FILE"], let address = environment["HOMESPUN_SERVER"],
              let code = environment["HOMESPUN_PAIRING_CODE"] else {
            throw XCTSkip("Run on the open iPhone Duo with DUO_POSES=1 and a test server.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips"]
        pose("landscape", file: poses)
        app.launchForTesting()
        app.pair(address: address, code: code)
        app.choose("grid.filter", "Videos")
        let videos = NSPredicate(format: "label BEGINSWITH 'Video'")
        // A retry finds the video the first attempt compacted (the test server keeps it).
        if !app.gridItems("Ready to free up").matching(videos).firstMatch.waitForExistence(timeout: 10) {
            XCTAssertEqual(app.compactNewest(1, matching: videos), 1)
        }

        for name in ["landscape", "portrait"] {
            pose(name, file: poses)
            XCTAssertTrue(app.wait(wide: name == "landscape"), "didn't turn \(name)")
            let offer = app.buttons["accessory.action"]
            XCTAssertTrue(offer.waitForExistence(timeout: 10), "no Free Up offer")
            offer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let play = app.buttons["compare.play"]
            if !play.waitForExistence(timeout: 5) {
                for thumbnail in app.buttons.matching(identifier: "remove.compare").allElementsBoundByIndex {
                    thumbnail.tap()
                    if play.waitForExistence(timeout: 3) { break }
                }
            }

            XCTAssertTrue(play.waitForExistence(timeout: 10), "no Side by Side for the video")
            let original = app.descendants(matching: .any)["compare.image.original"]
            let compact = app.descendants(matching: .any)["compare.image.compact"]
            XCTAssertTrue(app.descendants(matching: .any)["compare.original"].waitForExistence(timeout: 30))
            XCTAssertTrue(app.descendants(matching: .any)["compare.compact"].waitForExistence(timeout: 30))
            XCTAssertTrue(original.exists && compact.exists)
            attach(app, "\(name), videos side by side")
            XCTAssertTrue(original.frame.maxX <= compact.frame.minX + 1 || original.frame.maxY <= compact.frame.minY + 1,
                          "the original must come first without overlapping")
            let screen = app.windows.firstMatch.frame
            for pane in [original, compact] {
                XCTAssertTrue(pane.frame.height > screen.height * 0.4 || pane.frame.width > screen.width * 0.3,
                              "\(name): the video pane is small: \(pane.frame)")
            }
            play.tap()
            XCTAssertEqual(play.label, "Pause both")
            let position = app.sliders["compare.position"]
            let deadline = Date().addingTimeInterval(10)
            while (position.value as? String ?? "0:00").hasPrefix("0:00"), Date() < deadline { usleep(200_000) }
            // CI's videos last 2 s: on a busy machine they can end (and stop) before the second tap.
            if play.label == "Pause both" {
                play.tap()
            }
            XCTAssertTrue(play.wait(for: \.label, toEqual: "Play both", timeout: 10), "the videos didn't pause or stop")
            XCTAssertFalse((position.value as? String ?? "").hasPrefix("0:00"), "both videos stayed at the start")
            let sound = app.buttons["compare.sound"], heard = app.buttons["compare.sound"].value as? String
            sound.tap()
            XCTAssertNotEqual(sound.value as? String, heard, "Sound didn't switch sides")
            if name == "landscape" {
                let paused = position.value as? String, selectedSound = sound.value as? String
                pose("portrait", file: poses)
                XCTAssertTrue(app.wait(wide: false))
                XCTAssertEqual(app.buttons["compare.play"].label, "Play both", "rotation resumed paused videos")
                XCTAssertEqual(app.sliders["compare.position"].value as? String, paused, "rotation lost the playback position")
                XCTAssertEqual(app.buttons["compare.sound"].value as? String, selectedSound, "rotation changed the chosen sound")
                pose("landscape", file: poses)
                XCTAssertTrue(app.wait(wide: true))
            }
            let close = app.buttons["remove.close"]
            close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(app.descendants(matching: .any)["grid"].waitForExistence(timeout: 10))
            let video = app.gridItems().matching(NSPredicate(format: "label BEGINSWITH 'Video'")).firstMatch
            XCTAssertTrue(video.waitForExistence(timeout: 10))
            video.tap()
            XCTAssertTrue(app.buttons["item.play"].waitForExistence(timeout: 10))
            app.buttons["item.compare"].tap()
            XCTAssertTrue(app.buttons["compare.play"].waitForExistence(timeout: 15), "the viewer's Compare isn't side by side")
            app.goBack()
            app.goBack()
            XCTAssertTrue(app.descendants(matching: .any)["grid"].waitForExistence(timeout: 10))
        }
        app.choose("grid.filter", "Photos and Videos")
    }

    @MainActor func testNonFirstComparisonSurvivesUnfoldRotationAndFold() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let poses = environment["DUO_POSE_FILE"], let address = environment["HOMESPUN_SERVER"],
              let code = environment["HOMESPUN_PAIRING_CODE"] else {
            throw XCTSkip("Needs the iPhone Duo pose driver and a test server.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips"]
        pose("landscape", file: poses)
        app.launchWithFeatures()
        app.pair(address: address, code: code)
        app.choose("grid.filter", "Photos")
        if app.gridItems("Ready to free up").count < 3 { _ = app.compactOldestOnScreen(3) }
        let offer = app.buttons["accessory.action"]
        XCTAssertTrue(offer.waitForExistence(timeout: 20))
        offer.tap()
        let second = app.buttons.matching(identifier: "remove.compare").element(boundBy: 1)
        XCTAssertTrue(second.waitForExistence(timeout: 10), "no non-first compact copy")
        let identity = second.value as? String
        XCTAssertTrue(identity?.contains("item 2 of") == true)
        for _ in 0..<4 where second.frame.maxY > app.frame.maxY - 200 { app.swipeUpInContent() }
        second.tap()
        XCTAssertTrue(app.buttons["remove.keepOriginal"].waitForExistence(timeout: 20))
        app.segmentedControls["compare.mode"].buttons["Original"].tap()
        for name in ["portrait", "folded", "landscape"] {
            pose(name, file: poses)
            if name == "folded" {
                XCTAssertTrue(app.wait(width: 0..<500))
                let selected = app.buttons.matching(identifier: "remove.compare")
                    .matching(NSPredicate(format: "value == %@", identity ?? "")).firstMatch
                XCTAssertTrue(selected.waitForExistence(timeout: 15) && selected.isSelected, "folding lost the chosen copy")
                selected.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                XCTAssertTrue(app.buttons["remove.keepOriginal"].waitForExistence(timeout: 15))
            } else {
                XCTAssertTrue(app.wait(wide: name == "landscape"))
                if name == "landscape" {
                    let sheet = app.identified("remove.sheet")
                    XCTAssertTrue(sheet.exists, "a pushed Compare must defer the presentation swap")
                    backFromFreeUpCompare(app)
                    XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "Back didn't resume the deferred swap")
                }
                let selected = app.buttons.matching(identifier: "remove.compare")
                    .matching(NSPredicate(format: "value == %@", identity ?? "")).firstMatch
                XCTAssertTrue(selected.waitForExistence(timeout: 15) && selected.isSelected, "adaptation selected another item")
            }
            XCTAssertTrue(app.segmentedControls["compare.mode"].buttons["Original"].isSelected, "adaptation reset Compare")
        }
        pose("folded", file: poses)
        XCTAssertTrue(app.wait(width: 0..<500))
        let selected = app.buttons.matching(identifier: "remove.compare")
            .matching(NSPredicate(format: "value == %@", identity ?? "")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 15) && selected.isSelected)
        selected.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["remove.keepOriginal"].waitForExistence(timeout: 15), "folding left the active comparison")
        XCTAssertTrue(app.segmentedControls["compare.mode"].buttons["Original"].isSelected)
        backFromFreeUpCompare(app)
        app.buttons["remove.close"].tap()
        app.choose("grid.filter", "Photos and Videos")
    }

    @MainActor func testFreeUpFollowsFoldWithoutCompletingTheReview() throws {
        try checkFreeUpFoldHandoff(fromViewer: false)
    }

    @MainActor func testItemViewerFreeUpFollowsFold() throws {
        try checkFreeUpFoldHandoff(fromViewer: true)
    }

    @MainActor private func checkFreeUpFoldHandoff(fromViewer: Bool) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let poses = environment["DUO_POSE_FILE"], let address = environment["HOMESPUN_SERVER"],
              let code = environment["HOMESPUN_PAIRING_CODE"] else {
            throw XCTSkip("Needs the iPhone Duo pose driver and a test server.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips", "-trialConfirmed", "YES", "-probeFreeUp"]
        pose("folded", file: poses)
        app.launchWithFeatures()
        app.pair(address: address, code: code)
        app.choose("grid.filter", "Photos")
        if app.gridItems("Ready to free up").count < 3 { _ = app.compactOldestOnScreen(3) }
        if fromViewer {
            let ready = app.gridItems("Ready to free up").allElementsBoundByIndex.first { app.isOnScreen($0) }
            XCTAssertNotNil(ready)
            ready?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(app.buttons["item.action"].waitForExistence(timeout: 10))
            app.buttons["item.action"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            let offer = app.buttons["accessory.action"]
            XCTAssertTrue(offer.waitForExistence(timeout: 20))
            offer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        let sheet = app.identified("remove.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        assertFullHeightSheet(app)
        let copies = app.buttons.matching(identifier: "remove.compare")
        let chosen = copies.element(boundBy: fromViewer ? 0 : 1)
        XCTAssertTrue(chosen.waitForExistence(timeout: 10))
        let identity = chosen.value as? String ?? ""
        for attempt in 0..<4 where !app.isOnScreen(chosen) || chosen.frame.maxY > app.frame.maxY - 180 {
            app.swipeUpInContent(attempt: attempt)
        }
        chosen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["remove.keepOriginal"].waitForExistence(timeout: 15))
        let showOriginal = app.segmentedControls["compare.mode"].buttons["Original"]
        showOriginal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        backFromFreeUpCompare(app)
        XCTAssertTrue(sheet.buttons["remove.keepOriginal"].waitForNonExistence(timeout: 10), "Back didn't leave Compare")
        XCTAssertTrue(app.buttons["remove.confirm"].waitForExistence(timeout: 10))
        let approval = app.buttons["remove.confirm"].label
        let origin = fromViewer ? "viewer" : "library"
        attach(app, "freeup-\(origin)-folded-full")

        pose("landscape", file: poses)
        XCTAssertTrue(app.wait(wide: true))
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 15),
                      "unfolding left the sheet up: \(app.staticTexts["remove.dismissals"].firstMatch.value ?? "")")
        XCTAssertTrue(app.identified("remove.wide").waitForExistence(timeout: 15), "unfolding didn't open the wide presentation")
        XCTAssertTrue(showOriginal.waitForExistence(timeout: 10) && showOriginal.isSelected, "unfolding reset the comparison choice")
        let sideBySide = app.segmentedControls["compare.mode"].buttons["Side by Side"]
        XCTAssertTrue(sideBySide.exists)
        sideBySide.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let original = app.descendants(matching: .any)["compare.image.original"]
        XCTAssertTrue(original.waitForExistence(timeout: 15),
                      "wide comparison isn't side by side: \(app.segmentedControls["compare.mode"].debugDescription)")
        let selected = copies.matching(NSPredicate(format: "value == %@", identity)).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 10) && selected.isSelected, "unfolding lost the chosen copy")
        XCTAssertLessThanOrEqual(selected.frame.maxX, original.frame.minX + 1, "review isn't beside the comparison")
        XCTAssertEqual(app.buttons["remove.confirm"].label, approval, "unfolding changed the approved scope")
        attach(app, "freeup-\(origin)-unfolded-side-by-side")

        pose("folded", file: poses)
        XCTAssertTrue(app.wait(width: 0..<500))
        XCTAssertTrue(sheet.waitForExistence(timeout: 15), "folding didn't return to a sheet")
        assertFullHeightSheet(app)
        attach(app, "freeup-\(origin)-folded-again")
        XCTAssertTrue(selected.waitForExistence(timeout: 10) && selected.isSelected, "folding lost review selection")
        XCTAssertEqual(app.buttons["remove.confirm"].label, approval)
        let close = app.buttons["remove.close"]
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        let count = app.staticTexts["remove.dismissals"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 10))
        XCTAssertEqual(count.label, "1", "fold swaps completed or refreshed the request")
        if fromViewer { app.closeItem() }
        app.choose("grid.filter", "Photos and Videos")
    }

    @MainActor private func assertFullHeightSheet(_ app: XCUIApplication,
                                                 file: StaticString = #filePath, line: UInt = #line) {
        let screen = app.windows.firstMatch.frame, sheet = app.identified("remove.sheet").frame
        XCTAssertGreaterThan(sheet.height, screen.height * 0.9, "Free Up opened at a short detent", file: file, line: line)
        XCTAssertLessThan(sheet.minY - screen.minY, screen.height * 0.1, file: file, line: line)
        XCTAssertEqual(sheet.maxY, screen.maxY, accuracy: 2, file: file, line: line)
    }

    @MainActor private func backFromFreeUpCompare(_ app: XCUIApplication) {
        let sheet = app.identified("remove.sheet")
        let strip = sheet.buttons["BackButton"].firstMatch
        let back = strip.exists ? strip : sheet.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "no Back inside Free Up")
        back.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor func testUnfinishedNameAndFocusSurviveAdaptiveNavigation() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let poses = environment["DUO_POSE_FILE"], let address = environment["HOMESPUN_SERVER"],
              let code = environment["HOMESPUN_PAIRING_CODE"] else {
            throw XCTSkip("Needs the iPhone Duo pose driver and a test server.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips"]
        pose("folded", file: poses)
        app.launchWithFeatures()
        app.pair(address: address, code: code)
        app.openTab("Server")
        let row = app.buttons["settings.deviceName"]
        XCTAssertTrue(app.reveal(row))
        row.tap()
        let field = app.textFields["device.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        XCTAssertTrue(field.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        let old = field.value as? String ?? ""
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count) + "Unfinished family phone")
        XCTAssertEqual(field.value as? String, "Unfinished family phone", "typing didn't replace the folded draft")
        // Exercise the stack/split handoff before relying on the host's separate rotation action.
        for (index, name) in ["landscape", "folded", "landscape", "portrait", "folded"].enumerated() {
            pose(name, file: poses)
            if name == "folded" {
                XCTAssertTrue(app.wait(width: 0..<500), "the host didn't fold the display")
            } else {
                XCTAssertTrue(app.wait(wide: name == "landscape"), "the host didn't turn \(name)")
            }
            XCTAssertTrue(field.waitForExistence(timeout: 15), "the Name editor closed in \(name)")
            XCTAssertEqual(field.value as? String, "Unfinished family phone", "the draft was replaced in \(name)")
            let save = app.buttons["device.name.save"]
            let saveExists = save.exists
            XCTAssertTrue(saveExists, "the Name Save button disappeared in \(name)")
            if saveExists {
                XCTAssertTrue(save.isEnabled)
                checkNameSaveGeometry(app, pose: "review \(index), \(name)")
            }
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "focus didn't return in \(name)")
        }
        // Back abandons the draft; ordinary nonediting pages keep their fold-to-list policy.
        app.goBack()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10), "Back didn't leave the Name editor")
        XCTAssertFalse(app.buttons["device.name.save"].exists, "Save outlived the Name editor")
        XCTAssertTrue(app.reveal(row))
        row.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        XCTAssertTrue(field.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        XCTAssertEqual(field.value as? String, old, "Back saved or retained the abandoned draft")
        let reopenedSave = app.buttons["device.name.save"]
        let reopenedSaveExists = reopenedSave.exists
        XCTAssertTrue(reopenedSaveExists, "Save didn't return with the Name editor")
        if reopenedSaveExists { XCTAssertFalse(reopenedSave.isEnabled, "the abandoned draft is still eligible to save") }

        // Prove actual activation on the open display only after the entire unsaved-draft journey.
        // Open-Duo lists can report not hittable; use the element's coordinates, not rotated screen coordinates.
        let confirmed = "Continuity \(UUID().uuidString.prefix(8))"
        pose("landscape", file: poses)
        XCTAssertTrue(app.wait(wide: true))
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count) + confirmed)
        XCTAssertEqual(field.value as? String, confirmed)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        let activeSave = app.buttons["device.name.save"]
        XCTAssertTrue(activeSave.exists && activeSave.isEnabled)
        checkNameSaveGeometry(app, pose: "landscape, before activation")
        activeSave.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10), "the landscape Save did not close the editor")

        pose("folded", file: poses)
        XCTAssertTrue(app.wait(width: 0..<500))
        XCTAssertTrue(app.reveal(row))
        XCTAssertTrue(row.label.contains(confirmed), "Save did not receive the confirmed name from the server")
        row.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        XCTAssertTrue(field.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        // A new draft loads /devices again rather than trusting the locally confirmed setting.
        XCTAssertEqual(field.value as? String, confirmed, "the server did not retain the landscape rename")
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: confirmed.count) + old)
        let restoreSave = app.buttons["device.name.save"]
        XCTAssertTrue(restoreSave.exists && restoreSave.isEnabled)
        checkNameSaveGeometry(app, pose: "folded, restore original name")
        restoreSave.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10), "restoring the name did not close the editor")
        XCTAssertTrue(app.reveal(row))
        row.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        XCTAssertTrue(field.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        XCTAssertEqual(field.value as? String, old, "the server did not retain the restored name")
        app.goBack()
    }

    @MainActor private func checkNameSaveGeometry(_ app: XCUIApplication, pose: String,
                                                 file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields["device.name"].frame
        let button = app.buttons["device.name.save"]
        let save = button.frame
        let screen = app.windows.firstMatch.frame
        let keyboard = app.keyboards.firstMatch
        let keyboardFrame = keyboard.exists ? keyboard.frame : .zero
        let attachment = XCTAttachment(string: "screen=\(screen) field=\(field) save=\(save)"
            + " keyboard=\(keyboardFrame) hittable=\(button.isHittable)")
        attachment.name = "Name geometry, \(pose)"
        attachment.lifetime = .keepAlways
        add(attachment)
        attach(app, "Name, \(pose)")
        XCTAssertFalse(save.isEmpty, "\(pose): Save has no touch area", file: file, line: line)
        XCTAssertTrue(screen.insetBy(dx: -1, dy: -1).contains(save), "\(pose): Save is clipped offscreen",
                      file: file, line: line)
        XCTAssertGreaterThanOrEqual(save.minY, field.maxY - 1, "\(pose): Save overlaps the field", file: file, line: line)
        XCTAssertFalse(save.intersects(keyboardFrame), "\(pose): the keyboard covers Save", file: file, line: line)
    }

    @MainActor func testLibraryFillsTheOpenDisplayOnLaunchAndUnfold() throws {
        guard let poses = ProcessInfo.processInfo.environment["DUO_POSE_FILE"] else {
            throw XCTSkip("Needs the iPhone Duo pose driver.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-onboardingComplete", "YES", "-hideTips"]
        for name in ["landscape", "portrait"] {
            pose(name, file: poses)
            app.launchForTesting()
            let progress = app.buttons["job.progress"]
            if progress.exists {
                XCTAssertFalse(progress.label.hasPrefix("Preparing backup"),
                               "idle warm-up progress is exposed to accessibility")
            }
            checkLibrarySpan(app, pose: "launched open, \(name)")
            pose("folded", file: poses)
            XCTAssertTrue(app.wait(width: 0..<500))
            pose(name, file: poses)
            XCTAssertTrue(app.wait(wide: name == "landscape"))
            checkLibrarySpan(app, pose: "unfolded, \(name)")
            app.terminate()
        }
    }

    // MARK: - Checks

    @MainActor private func checkLibrarySpan(_ app: XCUIApplication, pose: String,
                                             file: StaticString = #filePath, line: UInt = #line) {
        let grid = app.descendants(matching: .any)["grid"].firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 20), file: file, line: line)
        XCTAssertTrue(app.gridItems().firstMatch.waitForExistence(timeout: 10), file: file, line: line)
        let screen = app.windows.firstMatch.frame
        if pose != "folded" {
            XCTAssertGreaterThan(screen.width, 500, "\(pose): not open", file: file, line: line)
        }
        XCTAssertEqual(grid.frame.minX, screen.minX, accuracy: 1, "\(pose): grid shifted", file: file, line: line)
        XCTAssertEqual(grid.frame.maxX, screen.maxX, accuracy: 1, "\(pose): grid container is narrow", file: file, line: line)
        let row = app.gridRow().map(\.frame)
        guard let first = row.first, let last = row.last else {
            return XCTFail("\(pose): no full row", file: file, line: line)
        }
        let tab = app.tab("Library")
        let strip = tab.exists && tab.frame.midX > screen.minX + screen.width * 0.8
        XCTAssertEqual(first.minX, screen.minX, accuracy: 1, "\(pose): empty leading space", file: file, line: line)
        XCTAssertLessThanOrEqual(screen.maxX - last.maxX, strip ? 100 : 4,
                                 "\(pose): visible rows don't span the display", file: file, line: line)
    }

    /// A full row of cells runs edge to edge with only the hairline spacing between them.
    @MainActor private func checkGrid(_ app: XCUIApplication, columns: Int, pose: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        app.openTab("Library")
        let grid = app.descendants(matching: .any)["grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 10), file: file, line: line)
        sleep(1)
        XCTAssertGreaterThan(app.gridItems().allElementsBoundByIndex.filter { app.isOnScreen($0) }.count, 0,
                             "\(pose): the grid is blank", file: file, line: line)
        // Full rows are with the newest (a month each); photos still being added can leave the grid short of them.
        for _ in 0..<4 where app.gridRow().count < columns {
            grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)),
                       withVelocity: .slow, thenHoldForDuration: 0)
            sleep(1)
        }
        checkLibrarySpan(app, pose: pose, file: file, line: line)
        attach(app, "\(pose), Library")
        let row = app.gridRow().map(\.frame)
        XCTAssertEqual(row.count, columns, "\(pose): \(row)", file: file, line: line)
        guard let first = row.first, let last = row.last else { return }
        XCTAssertLessThan(first.minX - grid.frame.minX, 4, "\(pose): space before the first column", file: file, line: line)
        // Up to the vertical bar strip (84 pt) when the tabs are in it, else to the edge.
        let tabs = app.tab("Library"), strip = tabs.exists && tabs.frame.midX > grid.frame.maxX * 0.8
        XCTAssertLessThan(grid.frame.maxX - last.maxX, strip ? 90 : 4, "\(pose): space after the last column",
                          file: file, line: line)
        for (left, right) in zip(row, row.dropFirst()) {
            XCTAssertLessThan(right.minX - left.maxX, 4, "\(pose): a gap between \(left) and \(right)", file: file, line: line)
            XCTAssertEqual(left.width, right.width, accuracy: 1, "\(pose): uneven columns", file: file, line: line)
        }
    }

    /// The viewer fills the screen; Details opens beside the photo and closes again.
    @MainActor private func checkItem(_ app: XCUIApplication, pose: String) {
        app.openTab("Library")
        let tabs = app.tabFrames()
        XCTAssertTrue(app.openItem(), "\(pose): no item viewer")
        let viewer = app.descendants(matching: .any)["item.viewer"], screen = app.windows.firstMatch.frame
        XCTAssertGreaterThan(viewer.frame.width, screen.width * 0.85, "\(pose): the viewer isn't full width")
        XCTAssertFalse(app.tab("Activity").isHittable, "\(pose): the tabs are reachable through the viewer")
        attach(app, "\(pose), item")
        app.buttons["item.details"].tap()
        let details = app.descendants(matching: .any)["details.list"]
        XCTAssertTrue(details.waitForExistence(timeout: 10), "\(pose): no Details")
        sleep(1)
        attach(app, "\(pose), item details")
        XCTAssertGreaterThan(details.frame.minX, screen.midX, "\(pose): Details isn't at the side")
        XCTAssertTrue(viewer.exists && viewer.frame.width > screen.width * 0.4, "\(pose): Details covers the photo")
        // Element-relative coordinates work in every open pose, unlike rotated screen coordinates.
        for startY in [0.2, 0.02] {
            details.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
                .press(forDuration: 0.05, thenDragTo: details.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)),
                       withVelocity: .fast, thenHoldForDuration: 0)
            sleep(2)
            let usable = viewer.exists && details.exists && app.buttons["details.done"].exists
            if !usable {
                let hierarchy = XCTAttachment(string: app.debugDescription)
                hierarchy.name = "\(pose), Details drag \(startY)"
                hierarchy.lifetime = .keepAlways
                add(hierarchy)
            }
            attach(app, "\(pose), Details drag \(startY)")
            XCTAssertTrue(usable, "\(pose): a Details column drag lost the viewer or Done")
        }
        app.buttons["details.done"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(details.waitForNonExistence(timeout: 5), "\(pose): Details didn't close")
        app.closeItem()
        app.assertTabFrames(tabs)
        let monitor = app.descendants(matching: .any)["perf.monitor"].firstMatch
        if monitor.exists {
            XCTAssertEqual(app.behind().changes, 0, "\(pose): the app behind the viewer changed")
        }
        XCTAssertTrue(app.descendants(matching: .any)["grid"].waitForExistence(timeout: 10), "\(pose): no grid after closing")
        XCTAssertTrue(app.openItem(), "\(pose): no viewer before an app link")
        app.open(URL(string: "homespun://activity")!)
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 5), "\(pose): an app link left the viewer over the app")
        let deadline = Date().addingTimeInterval(5)
        var arrived = false
        repeat {
            let activity = app.tab("Activity")
            arrived = activity.exists && activity.isSelected
            if arrived { break }
            usleep(200_000)
        } while Date() < deadline
        XCTAssertTrue(arrived, "\(pose): the app link didn't finish opening Activity")
        app.openTab("Library")
    }

    /// Free Up Space takes the whole screen: the chosen item compared side by side (beside or
    /// stacked, whichever shows the photo larger) with the review beside it held wide and under it
    /// held tall, Keep Original under it; never a sheet over a sheet.
    @MainActor private func checkFreeUp(_ app: XCUIApplication, pose: String) {
        app.openTab("Library")
        let offer = app.buttons["accessory.action"]
        guard offer.waitForExistence(timeout: 10) else { return XCTFail("\(pose): no Free Up offer") }
        offer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let original = app.descendants(matching: .any)["compare.image.original"]
        let compact = app.descendants(matching: .any)["compare.image.compact"]
        XCTAssertTrue(original.waitForExistence(timeout: 15) && compact.waitForExistence(timeout: 15),
                      "\(pose): Free Up Space doesn't compare side by side")
        XCTAssertTrue(app.descendants(matching: .any)["compare.compact"].waitForExistence(timeout: 30), "\(pose): no compact copy")
        sleep(2)
        attach(app, "\(pose), Free Up Space")
        let screen = app.windows.firstMatch.frame
        // The original first, the copy after it: beside it or under it, whichever shows the photo larger.
        XCTAssertTrue(original.frame.maxX <= compact.frame.minX + 1 || original.frame.maxY <= compact.frame.minY + 1,
                      "\(pose): the original and the copy overlap, or the copy comes first")
        if pose == "landscape" {
            XCTAssertTrue(app.buttons["remove.compare"].firstMatch.frame.maxX < original.frame.minX + 1,
                          "\(pose): the review isn't beside the comparison")
        } else {
            XCTAssertTrue(app.buttons["remove.compare"].firstMatch.frame.minY > max(original.frame.maxY, compact.frame.maxY) - 1,
                          "\(pose): the review isn't under the comparison")
        }
        // Each photo fills its pane one way (a portrait photo its height, a landscape one its width:
        // beside the other, held wide, a quarter of the screen and more).
        for image in [original, compact] {
            XCTAssertTrue(image.frame.height > screen.height * 0.4 || image.frame.width > screen.width * 0.25,
                          "\(pose): the comparison is small: \(image.frame)")
        }
        XCTAssertTrue(app.buttons["remove.keepOriginal"].exists, "\(pose): no Keep Original")
        XCTAssertEqual(app.sheets.count, 0, "\(pose): a sheet")
        let close = app.buttons["remove.close"]
        XCTAssertTrue(close.exists, "\(pose): no Close")
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["grid"].waitForExistence(timeout: 10), "\(pose): Close didn't return")
    }

    /// The newest run opens by itself; held wide, the list stays beside it.
    @MainActor private func checkActivity(_ app: XCUIApplication, pose: String) {
        app.openTab("Activity")
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'status.'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 15), "\(pose): Activity doesn't show the newest run")
        sleep(1)
        attach(app, "\(pose), Activity")
        let status = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@", ["remove.originals", "offer.free", "accessory.unreachable",
                                         "job.progress", "accessory.new", "remove.progress", "accessory.almostFull"]
        )).firstMatch
        let server = app.tab("Server")
        XCTAssertTrue(status.waitForExistence(timeout: 10), "\(pose): no floating status after backing up")
        if status.exists, server.exists, server.frame.midX > app.windows.firstMatch.frame.width * 0.8 {
            XCTAssertLessThanOrEqual(status.frame.maxX, server.frame.minX,
                                     "\(pose): the floating status covers the Server tab")
        }
        guard pose == "landscape" else {
            // Held tall the run is across the width, the list behind the sidebar button (like Settings).
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == 'Show Sidebar'")).firstMatch.exists,
                          "\(pose): the list covers the run")
            return
        }
        let run = app.descendants(matching: .any).matching(identifier: "activity.run").firstMatch
        XCTAssertTrue(app.scrollSidebar(to: run), "landscape: no list beside the run")
        XCTAssertLessThan(run.frame.maxX, rows.firstMatch.frame.minX + 1, "landscape: the list isn't beside the run")
    }

    /// Server Check opens by itself; another row replaces it (no Back, no empty page).
    @MainActor private func checkServer(_ app: XCUIApplication, pose: String) {
        app.openTab("Server")
        XCTAssertTrue(app.descendants(matching: .any)["check.server"].waitForExistence(timeout: 15),
                      "\(pose): Server doesn't open Server Check")
        sleep(1)
        attach(app, "\(pose), Server")
        if pose != "landscape" {
            // Held tall the list is behind the sidebar button, as in Settings.
            let sidebar = app.buttons.matching(NSPredicate(format: "label == 'Show Sidebar'"))
                .firstMatch
            guard sidebar.waitForExistence(timeout: 5) else { return XCTFail("\(pose): no sidebar button") }
            sidebar.tap()
        }
        let help = app.buttons["settings.help"]
        XCTAssertTrue(app.scrollSidebar(to: help), "\(pose): no list")
        help.tap()
        XCTAssertTrue(app.buttons["help.report"].waitForExistence(timeout: 10), "\(pose): Help and About didn't open")
        if pose != "landscape" {
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == 'Show Sidebar'")).firstMatch
                .waitForExistence(timeout: 5), "\(pose): the list stayed over Help and About")
        }
        sleep(1)
        attach(app, "\(pose), Server, Help and About")
        if pose == "landscape" {
            XCTAssertTrue(help.exists && help.frame.maxX < app.windows.firstMatch.frame.midX, "landscape: the list went away")
            XCTAssertTrue(help.isSelected, "landscape: the open row isn't highlighted")
        }
        // Back to Server Check, ready for the next pose.
        if pose != "landscape" {
            app.buttons.matching(NSPredicate(format: "label == 'Show Sidebar'")).firstMatch.tap()
        }
        let check = app.buttons["settings.check"]
        if app.scrollSidebar(to: check, up: true) { check.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["check.server"].waitForExistence(timeout: 10))
    }

    // MARK: - Poses

    /// Asks `ui.sh` to fold or turn the simulator and checks this request's result.
    @MainActor private func pose(_ name: String, file: String) {
        guard requestDuoHostAction(name, requestFile: file) else { return }
        sleep(3)
    }

    /// A screenshot by `run-class.sh` (duoctl): XCTest's own shows the cover, black while the Duo is open.
    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        guard let file = ProcessInfo.processInfo.environment["DUO_POSE_FILE"] else { return }
        requestDuoHostAction("shot \(name)", requestFile: file)
    }
}

private extension XCUIApplication {
    /// The fullest row of grid cells on screen, left to right: whole cells, clear of the title and of the
    /// status accessory and tab bar at the bottom (a tap there lands on them).
    @MainActor func gridRow() -> [XCUIElement] {
        let screen = windows.firstMatch.frame
        let cells = gridItems().allElementsBoundByIndex.filter {
            $0.exists && $0.frame.minY >= screen.minY + 60 && $0.frame.maxY <= screen.maxY - 140
        }
        let rows = Dictionary(grouping: cells) { Int($0.frame.minY.rounded()) }
        let fullest = rows.values.max { $0.count < $1.count || ($0.count == $1.count && $0[0].frame.minY < $1[0].frame.minY) }
        return (fullest ?? []).sorted { $0.frame.minX < $1.frame.minX }
    }

    /// Opens a cell in the middle of the screen.
    /// A few tries, like ItemViewerUITests: a tap while the grid is still settling only stops it.
    @MainActor func openItem() -> Bool {
        for _ in 0..<3 {
            let row = gridRow()
            guard !row.isEmpty else { return false }
            row[row.count / 2].tap()
            if descendants(matching: .any)["item.viewer"].waitForExistence(timeout: 8) { return true }
        }
        return false
    }

    /// Back to the grid: Back, or swiping the viewer down.
    @MainActor func closeItem() {
        let viewer = descendants(matching: .any)["item.viewer"]
        guard viewer.exists else { return }
        goBack()
        if !viewer.waitForNonExistence(timeout: 3) { viewer.swipeDown(velocity: .fast) }
        _ = viewer.waitForNonExistence(timeout: 5)
    }

    /// Scrolls the sidebar (the list beside the detail, or the only one) until `element` is whole on
    /// screen, clear of the status accessory at the bottom.
    @MainActor func scrollSidebar(to element: XCUIElement, up: Bool = false) -> Bool {
        let screen = windows.firstMatch.frame
        let lists = collectionViews.allElementsBoundByIndex.filter { $0.exists && $0.frame.height > 200 }
        guard let list = lists.min(by: { $0.frame.width < $1.frame.width }) else { return false }
        for _ in 0..<10 {
            if element.exists, element.frame.minY > screen.minY + 60, element.frame.maxY < screen.maxY - 90 { return true }
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.3 : 0.7))
            from.press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.7 : 0.3)))
            sleep(1)
        }
        return element.exists
    }

    /// Waits until the window is wide (or tall).
    @MainActor func wait(wide: Bool) -> Bool {
        let deadline = Date().addingTimeInterval(30)
        repeat {
            let frame = windows.firstMatch.frame
            if frame.width > 500, (frame.width > frame.height) == wide { return true }
            usleep(500_000)
        } while Date() < deadline
        return false
    }

    /// Waits until the window's width is in `range`.
    @MainActor func wait(width range: Range<CGFloat>) -> Bool {
        let deadline = Date().addingTimeInterval(15)
        repeat {
            if range.contains(windows.firstMatch.frame.width) { return true }
            usleep(500_000)
        } while Date() < deadline
        return false
    }
}
