// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// The review lifetime is independent of the window's layout.
@MainActor @Observable
final class FreeUpSession: Identifiable {
    enum Layout: Equatable {
        case review, comparison(FreeUpPair), wide(FreeUpPair)

        var pair: FreeUpPair? {
            switch self {
            case .review: nil
            case .comparison(let pair), .wide(let pair): pair
            }
        }

        var isWide: Bool {
            if case .wide = self { return true }
            return false
        }

        var showsBack: Bool {
            if case .comparison = self { return true }
            return false
        }
    }

    let id = UUID()
    let scope: Set<String>?
    let review = FreeUpReview()
    var pairs: [FreeUpPair] = []
    var somethingWrong = false
    var howItWorks = false
    var working = false
    var reviewPosition = ScrollPosition()
    @ObservationIgnored var reviewOffset: CGFloat = 0
    @ObservationIgnored var columnOffset = CGPoint.zero
    private(set) var closing = false
    private(set) var finished = false

    init(scope: Set<String>?) {
        self.scope = scope
    }

    var isPresented: Bool { !closing && !finished }

    func layout(regular: Bool, reviewing: Bool) -> Layout {
        guard reviewing, !pairs.isEmpty, let selected = review.selected else { return .review }
        if regular { return .wide(selected) }
        return review.showingComparison ? .comparison(selected) : .review
    }

    func select(_ pair: FreeUpPair, comparing: Bool) {
        guard isPresented, !working else { return }
        review.selected = pair
        if comparing { review.showingComparison = true }
    }

    func beginWork() -> Bool {
        guard isPresented, !working else { return false }
        working = true
        return true
    }

    func backFromComparison() {
        guard isPresented, !working else { return }
        review.showingComparison = false
    }

    func close() {
        guard isPresented, !working else { return }
        closing = true
    }

    @discardableResult
    func presentationDismissed() -> Bool {
        guard !finished else { return false }
        finished = true
        review.comparison.close()
        return true
    }
}
