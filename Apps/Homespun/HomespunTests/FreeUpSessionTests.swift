// SPDX-License-Identifier: Apache-2.0
import SwiftUI
import Testing
@testable import Homespun

@MainActor struct FreeUpSessionTests {
    @Test func resizingTheReviewDoesNotDismissItOrChangeTheSelection() {
        let request = FreeUpRequest(scope: ["second"])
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
        #expect(session.layout(regular: false, reviewing: true) == .review)
        #expect(session.layout(regular: true, reviewing: true) == .wide(pairs[1]))
        #expect(session.layout(regular: false, reviewing: true) == .review)
        #expect(session.isPresented && !session.finished)
        #expect(request.id == session.id && request.session === session)
        #expect(session.scope == ["second"] && session.pairs == pairs)
        #expect(session.review.selected == pairs[1] && !session.review.showingComparison)
        #expect(session.review.comparison.mode == .original && session.review.comparison.split == 0.7)
        #expect(session.somethingWrong && session.howItWorks && session.columnOffset.y == 120)
        session.close()
        #expect(session.presentationDismissed())
        #expect(!session.presentationDismissed() && session.finished && !session.isPresented)
    }

    @Test func anActiveCoverComparisonUnfoldsWithoutBack() {
        let session = FreeUpSession(scope: nil)
        let pair = FreeUpPair(original: "second", compact: "copy-2")
        session.pairs = [pair]
        session.select(pair, comparing: true)
        let comparison = session.review.comparison
        comparison.mode = .original
        #expect(session.layout(regular: false, reviewing: true) == .comparison(pair))
        #expect(session.layout(regular: true, reviewing: true) == .wide(pair))
        #expect(session.layout(regular: false, reviewing: true) == .comparison(pair))
        #expect(session.review.comparison === comparison && comparison.mode == .original)
        session.backFromComparison()
        #expect(session.layout(regular: false, reviewing: true) == .review)
        #expect(session.layout(regular: true, reviewing: true) == .wide(pair))
    }

    @Test func protectedWorkCannotBeClosedOrReenteredDuringResize() {
        let session = FreeUpSession(scope: nil)
        let first = FreeUpPair(original: "first", compact: "copy-1")
        let second = FreeUpPair(original: "second", compact: "copy-2")
        session.pairs = [first, second]
        session.select(first, comparing: true)
        #expect(session.beginWork())
        #expect(!session.beginWork())
        session.close()
        session.backFromComparison()
        #expect(session.isPresented && !session.closing)
        #expect(session.layout(regular: true, reviewing: true) == .wide(first))
        #expect(session.layout(regular: true, reviewing: false) == .review)
        #expect(!session.beginWork())
        session.select(second, comparing: true)
        #expect(session.review.selected == first && session.review.showingComparison)
        session.working = false
        session.close()
        #expect(!session.beginWork())
    }
}
