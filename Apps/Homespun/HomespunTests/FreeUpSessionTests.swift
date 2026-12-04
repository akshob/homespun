// SPDX-License-Identifier: Apache-2.0
import SwiftUI
import Testing
@testable import Homespun

@MainActor struct FreeUpSessionTests {
    @Test func swappingKeepsTheRequestAndItsReviewUntilOneRealDismissal() {
        let request = FreeUpRequest(scope: ["second"], wide: false)
        let session = request.session
        let pairs = [FreeUpPair(original: "first", compact: "copy-1"),
                     FreeUpPair(original: "second", compact: "copy-2")]
        session.pairs = pairs
        session.review.select(pairs[1])
        session.review.showingComparison = false
        session.review.comparison.mode = .original
        session.review.comparison.split = 0.7
        session.somethingWrong = true
        session.howItWorks = true
        session.columnOffset = CGPoint(x: 0, y: 120)
        var dismissals = 0

        for wide in [true, false] {
            session.adapt(wide: wide, removing: false)
            #expect(session.swapping && !session.isPresented)
            if session.presentationDismissed() { dismissals += 1 }
            #expect(session.isPresented && !session.finished)
            #expect(request.id == session.id && request.session === session)
            #expect(session.scope == ["second"] && session.pairs == pairs)
            #expect(session.review.selected == pairs[1] && !session.review.showingComparison)
            #expect(session.review.comparison.mode == .original && session.review.comparison.split == 0.7)
            #expect(session.somethingWrong && session.howItWorks && session.columnOffset.y == 120)
        }
        #expect(dismissals == 0)
        session.close()
        if session.presentationDismissed() { dismissals += 1 }
        if session.presentationDismissed() { dismissals += 1 }
        session.adapt(wide: true, removing: false)
        #expect(dismissals == 1 && session.finished && !session.isPresented)
    }

    @Test(arguments: ["removal", "confirmation", "compare", "compareNavigation"])
    func protectedWorkDefersTheSwapUntilItFinishes(blocker: String) {
        let session = FreeUpSession(scope: nil, wide: false)
        session.review.selected = .init(original: "original", compact: "copy")
        session.review.showingComparison = blocker == "compareNavigation"
        session.comparisonPresented = blocker == "compare"
        session.working = blocker == "confirmation"
        session.adapt(wide: true, removing: blocker == "removal")
        #expect(session.isPresented && !session.swapping && session.style == .compact)
        session.working = false
        session.comparisonPresented = false
        session.review.showingComparison = false
        session.resume(removing: false)
        #expect(session.swapping && !session.isPresented)
        #expect(!session.presentationDismissed())
        #expect(session.style == .wide && session.isPresented)
    }

    @Test func returningToTheCurrentSizeOrClosingCancelsADeferredSwap() {
        for close in [false, true] {
            let session = FreeUpSession(scope: nil, wide: true)
            session.working = true
            session.adapt(wide: false, removing: false)
            if close {
                session.working = false
                session.close()
            } else { session.adapt(wide: true, removing: false) }
            session.working = false
            session.resume(removing: false)
            #expect(!session.swapping)
            if close {
                #expect(session.presentationDismissed())
                #expect(!session.isPresented && session.finished)
            } else {
                #expect(session.isPresented && session.style == .wide)
            }
        }
    }

    @Test func aSizeChangeDuringDismissalUsesTheLatestStableSize() {
        let session = FreeUpSession(scope: nil, wide: false)
        session.adapt(wide: true, removing: false)
        session.adapt(wide: false, removing: false)
        #expect(!session.presentationDismissed())
        #expect(session.isPresented && session.style == .compact)
    }

    @Test func aCommittedHandoffRejectsLateActionsAndWorkRejectsClose() {
        let session = FreeUpSession(scope: nil, wide: false)
        let first = FreeUpPair(original: "first", compact: "copy-1")
        let second = FreeUpPair(original: "second", compact: "copy-2")
        session.select(first, comparing: false)
        #expect(session.beginWork())
        #expect(!session.beginWork())
        session.close()
        #expect(session.isPresented && !session.closing)
        session.working = false
        session.adapt(wide: true, removing: false)
        #expect(!session.beginWork())
        session.select(second, comparing: true)
        #expect(session.review.selected == first && !session.review.showingComparison)
        #expect(!session.presentationDismissed())
        #expect(session.beginWork())
        session.working = false
        session.close()
        #expect(!session.beginWork())
    }
}
