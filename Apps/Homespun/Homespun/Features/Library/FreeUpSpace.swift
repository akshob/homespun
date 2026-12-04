// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// An original ready to free up, and its compact copy in Photos.
struct FreeUpPair: Hashable, Identifiable, Sendable {
    let original: String
    let compact: String
    var id: String { original }
}

@MainActor @Observable
final class FreeUpReview {
    var selected: FreeUpPair?
    var showingComparison = false
    let comparison = CompareModel()

    var path: [FreeUpPair] {
        get { showingComparison ? selected.map { [$0] } ?? [] : [] }
        set {
            showingComparison = !newValue.isEmpty
            if let pair = newValue.last { selected = pair }
        }
    }

    func select(_ pair: FreeUpPair) {
        selected = pair
        showingComparison = true
    }

    func reconcile(_ pairs: [FreeUpPair]) {
        if selected.map({ !pairs.contains($0) }) ?? true { selected = pairs.first }
        if pairs.isEmpty { showingComparison = false }
    }
}

/// Free Up Space (DESIGN 02·3.1–3.5): explains, checks each original with the server again, lets
/// iOS ask, and shows what was freed. Each compact copy can be compared with its original first
/// (the first time, before anything is removed, that's the point), and any item can keep its
/// original instead (its compact copy goes). On a phone and iPhone Duo's cover it's one sheet, and
/// Compare opens inside it; on the open iPhone Duo it's the whole screen: the review beside the item
/// compared side by side.
struct FreeUpSpaceScreen: View {
    let controller: LibraryController
    @Bindable var session: FreeUpSession
    private var scope: Set<String>? { session.scope }
    private var review: FreeUpReview { session.review }
    private var pairs: [FreeUpPair] { session.pairs }
    private var wide: Bool { session.style == .wide }
    private var busy: Bool { controller.isRemoving || session.working }

    private var originals: [String] {
        guard let scope else { return controller.ready.originals }
        return controller.ready.originals.filter { scope.contains($0) }
    }

    private var reviewing: Bool {
        if case .idle = controller.removal { return true }
        return false
    }

    var body: some View {
        // Back history belongs to the session, not to either presentation's stack.
        NavigationStack(path: Binding(get: { review.path }, set: { review.path = $0 })) {
            FreeUpSpacePanel(controller: controller, session: session, pairs: pairs, selected: review.selected,
                             close: session.close) { review.select($0) }
                .navigationTitle("Free Up Space")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { closeButton }
                .navigationDestination(for: FreeUpPair.self) { pair in
                    if wide, reviewing, !pairs.isEmpty {
                        whole.navigationBarBackButtonHidden().toolbar { closeButton }
                    } else {
                        CompareView(model: AppModel.current, compactIdentifier: pair.compact, comparison: review.comparison)
                            .safeAreaBar(edge: .bottom) {
                                KeepOriginalButton(controller: controller, session: session, pair: pair) { review.showingComparison = false }
                                    .padding(.horizontal, 24).padding(.bottom, 8)
                            }
                            .toolbar { closeButton }
                            .onAppear { session.comparisonPresented = true }
                            .onDisappear { session.comparisonPresented = false }
                    }
                }
        }
        .accessibilityIdentifier(wide ? "remove.wide" : "remove.sheet")
        .presentationDetents([.large])
        .interactiveDismissDisabled(busy)
        .task(id: originals) { await loadPairs() }
        .onChange(of: wide, initial: true) { _, wide in
            if wide, reviewing, review.selected != nil { review.showingComparison = true }
        }
        .onChange(of: reviewing) { _, reviewing in
            if !reviewing {
                review.showingComparison = false
                review.comparison.close()
            }
        }
    }

    private var closeButton: some ToolbarContent {
        ToolbarItem(id: "remove.close", placement: .cancellationAction) {
            if !busy {
                Button("Close", systemImage: "xmark", action: session.close).accessibilityIdentifier("remove.close")
            }
        }
    }

    /// The whole screen of the open iPhone Duo: held wide, the review as a column beside the item
    /// compared side by side; held tall, the comparison above and the review below it.
    private var whole: some View {
        GeometryReader { proxy in
            if proxy.size.height > proxy.size.width {
                VStack(spacing: 0) {
                    comparison
                    Divider()
                    FreeUpSpacePanel(controller: controller, session: session, pairs: pairs, selected: review.selected, brief: true,
                                     close: session.close) { review.select($0) }
                        .frame(height: min(300, proxy.size.height * 0.34))
                }
            } else {
                HStack(spacing: 0) {
                    FreeUpSpacePanel(controller: controller, session: session, pairs: pairs, selected: review.selected, grid: true,
                                     close: session.close) { review.select($0) }
                        .frame(width: min(400, max(320, proxy.size.width * 0.36)))
                    Divider()
                    comparison
                }
            }
        }
        .navigationTitle("Free Up Space")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var comparison: some View {
        if let selected = review.selected {
            CompareView(model: AppModel.current, compactIdentifier: selected.compact, standalone: false, comparison: review.comparison)
                .id(selected)
                .safeAreaBar(edge: .bottom) {
                    KeepOriginalButton(controller: controller, session: session, pair: selected) { advance(from: selected) }
                        .padding(.horizontal, 24).padding(.bottom, 8)
                }
        } else {
            ContentUnavailableView("Choose a photo to compare", systemImage: "rectangle.split.2x1")
        }
    }

    /// After keeping one original, the next item (it leaves the list as the library updates).
    private func advance(from kept: FreeUpPair) {
        guard let index = pairs.firstIndex(of: kept) else { return }
        let rest = pairs.filter { $0 != kept }
        review.selected = rest.isEmpty ? nil : rest[min(index, rest.count - 1)]
    }

    /// Each original's compact copy, from the ledger.
    private func loadPairs() async {
        let wanted = originals
        let ledger: [String: CompactLedger.Entry]
        do { ledger = try await controller.job.ledger.snapshot() }
        catch { controller.job.showQueueProblem(error); return }
        guard !Task.isCancelled else { return }
        let found = wanted.compactMap { original in
            ledger[original].map { FreeUpPair(original: original, compact: $0.compactIdentifier) }
        }
        session.pairs = found
        review.reconcile(found)
        if wide, reviewing, review.selected != nil { review.showingComparison = true }
    }
}

/// Keep Original: the compact copy goes (iOS asks first) and the original stays on this iPhone,
/// kept full size, out of Free Up Space and automatic mode until Make Compact Copy.
struct KeepOriginalButton: View {
    let controller: LibraryController
    let session: FreeUpSession
    let pair: FreeUpPair
    var kept: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Button {
                session.working = true
                Task {
                    defer { session.working = false }
                    let done = await controller.keepOriginals([pair.original])
                    if done { kept() }
                }
            } label: {
                BusyLabel(title: "Keep Original", busy: session.working).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .disabled(session.working || controller.isRemoving)
            .accessibilityHint(controller.settings.isDemo
                               ? "Keeps this original full size and deletes its compact copy from the demo. You're asked first."
                               : "Keeps this original on this iPhone full size and deletes its compact copy. iOS asks first.")
            .accessibilityIdentifier("remove.keepOriginal")
            Text("Keeps this one full size here; its compact copy is deleted.")
                .font(.footnote).foregroundStyle(Theme.secondaryLabel).multilineTextAlignment(.center)
            if let problem = controller.keepProblem {
                Text(problem).font(.footnote).foregroundStyle(Theme.red).accessibilityIdentifier("remove.keepProblem")
            }
        }
    }
}

/// The review, the check, and the result: the sheet's page, or the open Duo's column.
struct FreeUpSpacePanel: View {
    let controller: LibraryController
    @Bindable var session: FreeUpSession
    private var scope: Set<String>? { session.scope }
    /// Each original's compact copy, to compare (and keep originals) before freeing up.
    var pairs: [FreeUpPair] = []
    /// The item compared beside the panel (the open Duo).
    var selected: FreeUpPair? = nil
    /// The compact copies as a grid (a column beside the comparison) rather than a row.
    var grid = false
    /// Under the comparison on the open iPhone Duo held tall: one line and the row of compact
    /// copies, so the comparison gets the room.
    var brief = false
    var close: () -> Void
    var compare: (FreeUpPair) -> Void = { _ in }

    private var settings: AppSettings { controller.settings }
    private var trial: Bool { !settings.trialConfirmed }

    private var originals: [String] {
        guard let scope else { return controller.ready.originals }
        return controller.ready.originals.filter { scope.contains($0) }
    }

    private var count: Int { originals.count }

    private var bytes: Int {
        let sizes = controller.readySizes
        return originals.prefix(count).reduce(0) { $0 + (sizes[$1] ?? 0) }
    }

    private var reviewing: Bool {
        if case .idle = controller.removal { return true }
        return false
    }

    var body: some View {
        Group {
            if grid, reviewing, !originals.isEmpty, !pairs.isEmpty {
                column
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: brief ? 10 : 20) {
                        switch controller.removal {
                        case .idle: review
                        case .checking(let message): checking(message)
                        case .done(let report): result(report)
                        }
                    }
                    .padding(brief ? 16 : 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollPosition($session.reviewPosition)
                .onAppear { session.reviewPosition.scrollTo(y: session.reviewOffset) }
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
                    session.reviewOffset = offset
                }
            }
        }
        .background(Theme.background)
        .safeAreaBar(edge: .bottom) { actions.padding(.horizontal, 24).padding(.bottom, 12) }
    }

    // MARK: Review

    @ViewBuilder private var review: some View {
        if originals.isEmpty {
            ContentUnavailableView("Nothing to free up yet", systemImage: "circle.lefthalf.filled",
                                   description: Text("Back up some photos first. Their originals can then be removed here."))
        } else if brief {
            demoNotice
            Text("\(LibraryController.bytes(bytes)) · \(count) original\(count == 1 ? "" : "s") safe on \(controller.serverName)")
                .font(.headline).monospacedDigit().foregroundStyle(Theme.label)
                .accessibilityIdentifier("remove.bytes")
            Text(demo ? "Homespun checks each original with \(controller.serverName) again, then asks you, as iOS would. "
                    + "In the demo, nothing is deleted."
                 : "Homespun checks each original with \(controller.serverName) again, then iOS asks you. "
                    + "Removed originals stay in Recently Deleted for 30 days.")
                .font(.footnote).foregroundStyle(Theme.secondaryLabel)
            if !pairs.isEmpty { strip }
        } else {
            summary
            if trial || !pairs.isEmpty { compareCard }
            promises
        }
    }

    /// The review as one column with the compact copies as a grid in it (beside the comparison).
    private var column: some View {
        FreeUpColumn(pairs: pairs, selected: selected, library: controller.library, session: session, compare: compare) {
            VStack(alignment: .leading, spacing: 20) { summary }
                .frame(maxWidth: .infinity, alignment: .leading)
        } title: {
            VStack(alignment: .leading, spacing: 10) { cardWords }
                .padding([.top, .horizontal], FreeUpColumnLayout.padding)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        } tail: {
            VStack(alignment: .leading, spacing: 20) { promises }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// How much, and from how many originals.
    @ViewBuilder private var summary: some View {
        demoNotice
        Text(LibraryController.bytes(bytes)).font(.system(size: 44, weight: .semibold, design: .rounded))
            .monospacedDigit().foregroundStyle(Theme.label)
            .accessibilityIdentifier("remove.bytes")
        Text("\(count) original\(count == 1 ? " is" : "s are") safe on \(controller.serverName). "
             + (trial ? "Their compact copies stay in Photos."
                : demo ? "Homespun checks each one again, then asks you, as iOS would."
                : "Homespun checks each one again, then iOS asks you."))
            .foregroundStyle(Theme.secondaryLabel)
    }

    /// What happens next: spelled out the first time, then behind How it works.
    @ViewBuilder private var promises: some View {
        if trial {
            promise("checkmark.shield", "First, Homespun checks each original with \(controller.serverName) again, byte for byte.")
            promise("trash", demo ? "Then Homespun asks you, as iOS would. In the demo, nothing is deleted."
                    : "Then iOS asks you. Removed originals stay in Recently Deleted for 30 days.")
            promise("icloud", "With iCloud Photos, they're also removed from iCloud and your other devices. Compact copies stay.")
            if session.somethingWrong {
                InlineNotice(tone: .info, title: "Nothing has been removed",
                             message: "Keep the originals on this iPhone for now. Server › Report a Problem tells us "
                                + "what looked wrong.")
                    .accessibilityIdentifier("remove.wrongNotice")
            }
        } else {
            DisclosureGroup("How it works", isExpanded: $session.howItWorks) {
                VStack(alignment: .leading, spacing: 12) {
                    promise("checkmark.shield", "Each original on this iPhone must match \(controller.serverName)'s copy exactly.")
                    promise("trash", "Removed originals stay in Recently Deleted for 30 days.")
                    promise("icloud", "With iCloud Photos, they're also removed from iCloud. Compact copies stay.")
                }
                .padding(.top, 8)
            }
            .tint(Theme.accent)
        }
    }

    private var demo: Bool { controller.settings.isDemo }

    @ViewBuilder private var demoNotice: some View {
        if demo {
            InlineNotice(tone: .info, title: "In the demo, nothing is deleted",
                         message: "You'll see every step and a question like the one iOS asks; the sample photos only leave the demo.")
                .accessibilityIdentifier("remove.demo")
        }
    }

    /// The compact copies that will stay, each comparing with its original (and able to keep the
    /// original instead). The first time, checking them is the point.
    private var compareCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            cardWords
            if !pairs.isEmpty { strip }
        }
        .card()
    }

    @ViewBuilder private var cardWords: some View {
        Text(trial ? "Check the compact copies first" : "Compare before freeing up").font(.headline).foregroundStyle(Theme.label)
        Text(trial ? "They take the originals' place in Photos. Tap one to compare it with its original on \(controller.serverName)."
             : "Tap one to compare it with its original, or to keep that original instead.")
            .font(.subheadline).foregroundStyle(Theme.secondaryLabel)
    }

    /// The compact copies in a row that scrolls sideways (UIKit: a reused cell per copy on screen).
    private var strip: some View {
        ThumbnailRow(items: thumbnails, library: controller.library, side: 72, spacing: 8,
                     accessibility: (FreeUpThumbnails.label, FreeUpThumbnails.identifier),
                     itemAccessibility: FreeUpThumbnails.accessibility(library: controller.library, count: pairs.count)) {
            compare(pairs[$0])
        }
    }

    private var thumbnails: [ThumbnailRow.Item] {
        FreeUpThumbnails.items(pairs, selected: selected)
    }

    // MARK: Checking

    @ViewBuilder private func checking(_ message: String) -> some View {
        Text("Checking with \(controller.serverName)").font(.title2.weight(.semibold))
        ProgressView().frame(maxWidth: .infinity)
        Text(message).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.secondaryLabel)
            .accessibilityIdentifier("remove.progress")
        Text(demo ? "Each original must match the server's copy exactly (SHA-256). Nothing is removed until you say so, "
                + "and in the demo nothing is deleted."
             : "Each original on this iPhone must match the server's copy exactly (SHA-256). Nothing is removed until iOS asks you.")
            .font(.footnote).foregroundStyle(Theme.secondaryLabel)
    }

    // MARK: Result

    @ViewBuilder private func result(_ report: OriginalRemover.Report) -> some View {
        if !report.removed.isEmpty {
            Label {
                Text("Freed \(LibraryController.bytes(report.freedBytes))").foregroundStyle(Theme.label)
            } icon: {
                Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, Theme.teal)
            }
            .font(.title2.weight(.semibold))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("remove.summary")
            Text(controller.settings.isDemo
                 ? "In the demo, nothing was deleted: \(report.removed.count == 1 ? "the original has" : "the originals have") left "
                    + "only the demo's library. With your own photos, they'd stay in Recently Deleted for 30 days."
                 : "\(report.removed.count) original\(report.removed.count == 1 ? " is" : "s are") in Recently Deleted until "
                    + "\(Date.now.addingTimeInterval(30 * 86_400).formatted(.dateTime.month(.wide).day())).")
                .foregroundStyle(Theme.secondaryLabel)
        } else if report.cancelled {
            Label("Nothing was removed", systemImage: "hand.raised").font(.title2.weight(.semibold))
                .accessibilityIdentifier("remove.summary")
            Text("iOS asked, and you chose not to delete them. They stay on this iPhone.")
                .foregroundStyle(Theme.secondaryLabel)
        } else if report.blocked.isEmpty {
            Label("Nothing to free up", systemImage: "circle.dashed").font(.title2.weight(.semibold))
                .accessibilityIdentifier("remove.summary")
        }
        if !report.blocked.isEmpty {
            InlineNotice(tone: .warning, title: "Kept \(report.blocked.count)",
                         message: report.blocked.joined(separator: "\n"))
                .accessibilityIdentifier("remove.blocked")
        }
    }

    // MARK: Actions

    @ViewBuilder private var actions: some View {
        switch controller.removal {
        case .idle:
            let approved = Set(originals)
            let approvedCount = approved.count
            if !approved.isEmpty {
                VStack(spacing: 8) {
                    Button {
                        // Looked at (or not) before anything is removed: the answer is this tap.
                        if trial { settings.trialConfirmed = true }
                        session.working = true
                        Task {
                            defer { session.working = false }
                            await controller.freeUp(only: approved)
                        }
                    } label: {
                        Text((trial ? "They Look Right · " : "") + "Free Up \(approvedCount) Original\(approvedCount == 1 ? "" : "s")")
                            .frame(maxWidth: .infinity)
                    }
                    .primaryAction()
                    .disabled(controller.job.isRunning || session.working)
                    .accessibilityIdentifier("remove.confirm")
                    .accessibilityHint(controller.job.hasPendingWork
                        ? "Review now. Confirm after local backup work stops, or pause backups in Activity." : "")
                    if controller.job.hasPendingWork {
                        Text("Review ready copies now. Confirmation waits for local backup work to stop; you can pause backups in Activity.")
                            .font(.caption).foregroundStyle(Theme.secondaryLabel)
                    }
                    if trial {
                        Button("Something Looks Wrong") { withAnimation { session.somethingWrong = true } }
                            .accessibilityIdentifier("remove.wrong")
                    }
                    Button("Not Now", action: close).accessibilityIdentifier("remove.notNow")
                }
            }
        case .checking:
            EmptyView()
        case .done:
            Button(action: close) { Text("Done").frame(maxWidth: .infinity) }
                .primaryAction()
                .accessibilityIdentifier("remove.dismiss")
        }
    }

    private func promise(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(Theme.accent).frame(width: 28).accessibilityHidden(true)
            Text(text).font(.subheadline).foregroundStyle(Theme.label)
        }
    }
}

/// One item's thumbnail, loaded on appear.
struct Thumbnail: View {
    let identifier: String
    let library: LibraryModel
    var side: CGFloat = 56
    @State private var image: UIImage?

    var body: some View {
        Theme.fill
            .frame(width: side, height: side)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .task(id: identifier) {
                await library.requestThumbnail(identifier, side: side) { image = $0 }
            }
    }
}
