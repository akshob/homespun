// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// One review, even when folding replaces its sheet with a full-screen presentation.
@MainActor @Observable
final class FreeUpSession: Identifiable {
    enum Style { case compact, wide }

    let id = UUID()
    let scope: Set<String>?
    let review = FreeUpReview()
    var pairs: [FreeUpPair] = []
    var somethingWrong = false
    var howItWorks = false
    var working = false
    var comparisonPresented = false
    var reviewPosition = ScrollPosition()
    @ObservationIgnored var reviewOffset: CGFloat = 0
    @ObservationIgnored var columnOffset = CGPoint.zero
    private(set) var style: Style
    private(set) var desiredStyle: Style
    private(set) var isPresented = true
    private(set) var swapping = false
    private(set) var closing = false
    private(set) var finished = false

    init(scope: Set<String>?, wide: Bool) {
        self.scope = scope
        style = wide ? .wide : .compact
        desiredStyle = wide ? .wide : .compact
    }

    var blocksSwap: Bool {
        working || comparisonPresented || (style == .compact && review.showingComparison)
    }

    private var acceptsInput: Bool { isPresented && !swapping && !closing && !finished }

    func select(_ pair: FreeUpPair, comparing: Bool) {
        guard acceptsInput, !working else { return }
        review.selected = pair
        if comparing { review.showingComparison = true }
    }

    func beginWork() -> Bool {
        guard acceptsInput, !working else { return false }
        working = true
        return true
    }

    func adapt(wide: Bool, removing: Bool) {
        desiredStyle = wide ? .wide : .compact
        resume(removing: removing)
    }

    func resume(removing: Bool) {
        guard isPresented, !closing, !finished, style != desiredStyle, !removing, !blocksSwap else { return }
        swapping = true
        isPresented = false
    }

    func close() {
        guard !finished, !working else { return }
        closing = true
        swapping = false
        isPresented = false
    }

    /// Only a real close completes the request; an adaptive dismissal reuses the whole session.
    @discardableResult
    func presentationDismissed() -> Bool {
        guard !finished else { return false }
        if swapping, !closing {
            style = desiredStyle
            swapping = false
            isPresented = true
            return false
        }
        finished = true
        isPresented = false
        review.comparison.close()
        return true
    }
}
