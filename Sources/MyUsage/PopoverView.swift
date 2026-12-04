import SwiftUI

/// Only one explanation can receive Escape inside the menu bar popover.
private enum UsageDetail { case refill, period }

/// AppKit delivers Escape to transient popovers before SwiftUI's focused chart receives it.
/// Install this local handler only while an explanation is visible in the active window.
private struct DisclosureEscape: NSViewRepresentable {
    let dismiss: () -> Void

    final class Coordinator { var monitor: Any? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view] event in
            guard event.keyCode == 53, let window = view?.window, window.isKeyWindow,
                  event.window == nil || event.window === window,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            dismiss()
            return nil
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

/// The popover behind the menu bar item: the CodeRabbit section, then one section per further provider.
///
/// The CodeRabbit section presents the current `UsageState`: the sentence and button of the state, and the last
/// verified reading shown, dimmed or hidden as that state asks. The sections of ``ProviderHub``'s providers
/// follow it. The header and the footer stay in place; the sections between them scroll once they would not fit
/// on the screen.
struct PopoverView: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var hub: ProviderHub
    /// The look the owner chose in the … menu.
    @ObservedObject var appearance: PopoverAppearance
    /// The CodeRabbit CLI's reviews for the repository the owner chose, a row of the CodeRabbit section.
    @ObservedObject var cliReviews: CLIReviews
    @State private var detail: UsageDetail?
    /// The height the sections need, measured where they are drawn, so the scroll area can hug them.
    @State private var sectionsHeight: CGFloat = 0
    @FocusState private var helpFocused: Bool
    @AccessibilityFocusState private var helpAccessibilityFocused: Bool
    @Environment(\.displayScale) private var displayScale

    /// - Parameters:
    ///   - model: The CodeRabbit model.
    ///   - hub: The further providers.
    ///   - appearance: The owner's look; `nil` draws the default look without saving a choice, as tests do.
    ///   - cliReviews: The CLI reviews row; `nil` leaves the row out and saves no choice, as tests do.
    @MainActor init(model: UsageModel, hub: ProviderHub, appearance: PopoverAppearance? = nil,
                    cliReviews: CLIReviews? = nil) {
        self.model = model
        self.hub = hub
        self.appearance = appearance ?? PopoverAppearance(defaults: nil)
        self.cliReviews = cliReviews ?? CLIReviews(defaults: nil, statusFile: nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            // Liquid Glass separates the sections with their cards, Classic with lines.
            if appearance.theme == .classic { Divider() }
            if !model.loginMessage.isEmpty {
                Text(model.loginMessage).font(.caption).padding(.horizontal, 17).padding(.top, 8)
            }
            scrollingSections
            if appearance.theme == .classic { Divider() }
            footer
        }
        .frame(width: 350, alignment: .leading)
        .background(PopoverBackground(appearance: appearance))
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: model.visitID) { detail = nil }
        .onChange(of: model.account) { detail = nil }
    }

    /// The app's name and the settings menu.
    private var header: some View {
        HStack(alignment: .center) {
            Text("MyUsage").font(.system(size: 17, weight: .bold))
            Spacer()
            Menu {
                if let until = model.signedInUntil, until > Date() {
                    // Information only: the sign-in ends at the cookie's expiry. A time already past would
                    // read as the same weekday next week, so it is not shown.
                    Text("CodeRabbit: signed in until \(Self.signedInUntilText(until))")
                    // Restarts the 72 hours when the owner chooses: they sign out and in again in Chrome (issue #5).
                    Button("Renew Sign-In…") {
                        Task { if CodeRabbitQuestions.confirmsRenewal() { model.renewSignIn() } }
                    }
                }
                // The way in for a day MyUsage cannot read Chrome's cookie store (issue #4).
                Button("Paste CodeRabbit Session…") {
                    Task { if let text = CodeRabbitQuestions.pastedSession() { model.pasteSession(text) } }
                }
                if model.offersDisconnect {
                    Button("Disconnect CodeRabbit…") {
                        Task { if CodeRabbitQuestions.confirmsDisconnect() { model.disconnect() } }
                    }
                }
                Divider()
                Picker("Theme", selection: $appearance.theme) {
                    ForEach(PopoverAppearance.Theme.allCases) { Text($0.title).tag($0) }
                }
                Picker("Appearance", selection: $appearance.scheme) {
                    ForEach(PopoverAppearance.Scheme.allCases) { Text($0.title).tag($0) }
                }
                // The frosted background and its opacity belong to Liquid Glass; Classic keeps today's background.
                Toggle("Frosted Background", isOn: $appearance.frosted)
                    .disabled(appearance.theme == .classic)
                Picker("Background Opacity", selection: $appearance.opacity) {
                    ForEach(PopoverAppearance.opacities, id: \.self) { opacity in
                        Text(opacity.formatted(.percent.precision(.fractionLength(0)))).tag(opacity)
                    }
                }
                .disabled(appearance.theme == .classic)
                Toggle("Show Links to Each Service", isOn: $appearance.showsLinks)
                Divider()
                // The CLI's reviews are shown for one repository the owner chooses; the default popover leaves them out.
                Button("Choose Repository for CLI Reviews…") { cliReviews.chooseRepository() }
                if cliReviews.folder != nil {
                    Button("Stop Showing CLI Reviews") { cliReviews.stopShowing() }
                }
                Divider()
                Toggle("Launch at Login", isOn: Binding(
                    get: { model.loginEnabled },
                    set: { model.toggleLogin($0) }
                ))
                // The rabbit in the menu bar carries a dot while a sign-in has ended (issue #3).
                Toggle("Badge Icon When a Sign-In Ends", isOn: $appearance.badgesIcon)
                // One item per stored account of the further providers, to forget it.
                let removable = hub.models.flatMap { provider in provider.removals.map { (provider, $0) } }
                if !removable.isEmpty {
                    Divider()
                    ForEach(removable, id: \.1.id) { provider, removal in
                        Button(removal.title) { provider.remove(removal.id) }
                            .disabled(!removal.enabled)
                    }
                }
                Divider()
                Button("Quit MyUsage") { model.quit() }
                    .keyboardShortcut("q")
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 14, weight: .bold))
                    .frame(width: 25, height: 23)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Settings")
            .help("Settings")
        }
        .padding(.horizontal, 17).padding(.top, 11).padding(.bottom, 9)
    }

    /// The sections, scrolling once they are taller than the room the screen leaves them.
    @ViewBuilder private var scrollingSections: some View {
        if let cap = hub.sectionsCap {
            ScrollView(.vertical) {
                sections.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sectionsHeight = $0 }
                    // Swap the regular-size scroller for a thin overlay one.
                    .background(ThinScroller())
            }
            .scrollBounceBehavior(.basedOnSize)
            // The scroll area hugs its content up to the cap; before the first measurement it takes the cap.
            .frame(height: sectionsHeight > 0 ? min(sectionsHeight, cap) : cap)
            // Liquid Glass has no dividers, so sections that scroll meet a hairline under the title and above
            // Refresh instead of a bare cut. Classic draws its dividers there anyway.
            .overlay(alignment: .top) { scrollEdge(visible: scrollsUnderEdges(cap: cap)) }
            .overlay(alignment: .bottom) { scrollEdge(visible: scrollsUnderEdges(cap: cap)) }
        } else {
            sections
        }
    }

    /// Whether the Liquid Glass sections are taller than their room, so that they pass under the title and Refresh.
    private func scrollsUnderEdges(cap: CGFloat) -> Bool {
        appearance.theme == .liquidGlass && sectionsHeight > cap
    }

    /// The hairline at one edge of the scrolling sections, one device pixel thick.
    private func scrollEdge(visible: Bool) -> some View {
        Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1 / displayScale)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// CodeRabbit first, then each further provider under a divider.
    private var sections: some View {
        VStack(alignment: .leading, spacing: 0) {
            codeRabbitSection.sectionSurface(appearance.theme)
            ForEach(hub.models) { provider in
                if appearance.theme == .classic { Divider() }
                ProviderSection(model: provider, appearance: appearance)
            }
        }
    }

    /// The line between two parts of the CodeRabbit section. In Liquid Glass it stops short of the card's rim, so
    /// that it does not cut the rounded card into square boxes; Classic keeps its full-width lines.
    @ViewBuilder private var innerDivider: some View {
        if appearance.theme == .liquidGlass {
            Divider().padding(.horizontal, 17)
        } else {
            Divider()
        }
    }

    /// The CodeRabbit section: its title, the state's sentence and button, the panels and its own links.
    private var codeRabbitSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // Liquid Glass marks each section with its colour, CodeRabbit's orange.
                if appearance.theme == .liquidGlass {
                    Circle().fill(Color.orange).frame(width: 7, height: 7)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                        .accessibilityHidden(true)
                }
                Text("CodeRabbit").font(.headline)
                Text(model.organization.map { "\($0) · Personal Usage" } ?? "Personal Usage")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 17).padding(.top, appearance.theme == .liquidGlass ? SectionSurface.insideEdge : 10)
            statePanel

            if model.state == .firstLaunch {
                // First launch offers its one button, and the CLI's reviews once the owner chose a repository.
                cliReviewsRow
            } else {
                // A sentence or button above the panels is set apart from them.
                if hasStatePanel, model.showsReading || (model.busy && !model.readingSignIn) { innerDivider }
                if model.showsReading {
                    if model.dimsReading {
                        // Says in words what the dimming means, for the eye and for VoiceOver alike.
                        Label(model.lastReadingLabel, systemImage: "clock")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 17).padding(.top, 8)
                            .accessibilityIdentifier("MyUsage.lastReading")
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        // A reading that can no longer be refreshed without the owner is drawn dimmed, and stays legible.
                        ratePanel.opacity(model.dimsReading ? 0.6 : 1)
                        innerDivider
                        if let activity = model.activity, !activity.days.isEmpty {
                            DailyActivityView(activity: activity, folded: $appearance.activityFolded, showsPeriod: Binding(
                                get: { detail == .period }, set: { detail = $0 ? .period : nil }
                            ), dimmed: model.dimsReading)
                                .id(model.visitID)
                                .padding(.horizontal, 17).padding(.vertical, 10)
                        } else {
                            unavailable("Daily activity")
                        }
                    }
                } else if model.busy, !model.readingSignIn {
                    // The read that Use Chrome Sign-In started already reports its progress under that button.
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading Personal Usage…")
                    }
                    .font(.callout).padding(.horizontal, 17).padding(.vertical, 12)
                }
                cliReviewsRow
                innerDivider
                codeRabbitLinks
            }
        }
    }

    /// The CLI reviews row under a divider, once the owner chose a repository in the … menu. The CLI needs no web
    /// sign-in, so every state shows the row, and it is never dimmed.
    @ViewBuilder private var cliReviewsRow: some View {
        if cliReviews.folder != nil {
            innerDivider
            CLIReviewsRow(model: cliReviews, theme: appearance.theme)
        }
    }

    /// Whether anything is drawn above the panels: a sentence, a notice, a save warning or a button.
    private var hasStatePanel: Bool {
        !model.message.isEmpty || !model.notice.isEmpty || model.cacheWarning != nil || model.action != nil
    }

    /// The sentence of the current state, what the owner just tried, a save warning, and the state's one button.
    @ViewBuilder private var statePanel: some View {
        let message = model.message
        if !message.isEmpty {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(message)
                    // The rule's name lets the owner report exactly what changed.
                    if case .formatChanged(let rule) = model.state {
                        Text("Rule: \(rule)").font(.caption).monospaced()
                            .accessibilityIdentifier("MyUsage.rule")
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: model.busy ? "arrow.triangle.2.circlepath" : "info.circle")
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 17).padding(.top, 10)
            .accessibilityIdentifier("MyUsage.message")
        }
        if !model.notice.isEmpty {
            Label(model.notice, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 17).padding(.top, 8)
        }
        if let warning = model.cacheWarning {
            Text(warning).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 17).padding(.top, 8)
        }
        if let action = model.action {
            VStack(alignment: .leading, spacing: 6) {
                switch action {
                case .useChromeSignIn:
                    Button("Use Chrome Sign-In") { model.useChromeSignIn() }
                        .buttonStyle(.borderedProminent).disabled(model.readingSignIn)
                    readingSignInRow
                    Text(UsageState.keychainHint).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                case .signIn:
                    Button {
                        model.signInToCodeRabbit()
                    } label: {
                        HStack(spacing: 3) { Text("Sign In to CodeRabbit"); Image(systemName: "arrow.up.right") }
                    }
                    .buttonStyle(.borderedProminent)
                case .openCodeRabbit:
                    Button {
                        model.openDashboard()
                    } label: {
                        HStack(spacing: 3) { Text("Open CodeRabbit"); Image(systemName: "arrow.up.right") }
                    }
                    .buttonStyle(.borderedProminent)
                    // macOS also keeps MyUsage out of Chrome's data: the switch that lets it look there again.
                    if model.offersChromeDataSettings {
                        Button {
                            model.openChromeDataSettings()
                        } label: {
                            HStack(spacing: 3) { Text("Open System Settings"); Image(systemName: "arrow.up.right") }
                        }
                    }
                case .openSystemSettings:
                    Button {
                        model.openChromeDataSettings()
                    } label: {
                        HStack(spacing: 3) { Text("Open System Settings"); Image(systemName: "arrow.up.right") }
                    }
                    .buttonStyle(.borderedProminent)
                    // The second step for an owner who never completed a read: Refresh is not theirs yet. The cue
                    // above it says when it is the one to press.
                    if let cue = model.chromeSignInRetryCue {
                        Text(cue).font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                        Button("Use Chrome Sign-In") { model.useChromeSignIn() }
                            .disabled(model.readingSignIn)
                        readingSignInRow
                    }
                }
            }
            .padding(.horizontal, 17).padding(.vertical, 12)
        } else if hasStatePanel {
            // Without a button the text still needs room below it.
            Color.clear.frame(height: 10)
        }
    }

    /// The spinner under Use Chrome Sign-In while the read that button started is running.
    @ViewBuilder private var readingSignInRow: some View {
        if model.readingSignIn {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading your sign-in from Chrome…")
            }
            .font(.callout)
        }
    }

    @ViewBuilder private var ratePanel: some View {
        if let rate = model.rate {
            VStack(alignment: .leading, spacing: 6) {
                Text("Refill rate").font(.headline)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(number(rate.hourly))
                            .font(.system(size: 39, weight: .semibold)).monospacedDigit()
                        Text("reviews/hour").font(.system(size: 14, weight: .medium))
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(number(rate.hourly)) reviews/hour")
                    .accessibilityIdentifier("MyUsage.hourly")
                    Spacer(minLength: 2)
                    if let previous = model.previousRate, previous != rate.hourly {
                        Text("\(previous < rate.hourly ? "↑" : "↓") from \(number(previous)) last visit")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel("Previous visit \(number(previous)) reviews per hour")
                    }
                }
                HStack(spacing: 4) {
                    Text(rate.usedText)
                        .accessibilityIdentifier("MyUsage.count")
                    // Only a band with an upper bound has a threshold to explain.
                    if rate.threshold != nil {
                        Button {
                            detail = detail == .refill ? nil : .refill
                            helpFocused = true
                        } label: {
                            Image(systemName: "info.circle")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("About the usage bar")
                        .accessibilityValue(detail == .refill ? "Expanded" : "Collapsed")
                        .focusable().focused($helpFocused)
                        .accessibilityFocused($helpAccessibilityFocused)
                    }
                    Spacer()
                    if let percent = rate.percent {
                        Text("\(number(percent))% used").fontWeight(.semibold)
                            .accessibilityIdentifier("MyUsage.percent")
                    }
                }
                .font(.system(size: 11.5))
                switch rate.gauge {
                case .share(let percent):
                    // The gauge of the other sections, in the neutral tone this bar always had.
                    UsageGauge(usedPercent: percent, tint: .secondary)
                case .highestBand:
                    // No threshold to measure against: a note, where a full bar could read as "all used".
                    Label(RateReading.highestBandText, systemImage: "arrow.up.to.line")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("MyUsage.highestBand")
                }
                if detail == .refill, let threshold = rate.threshold {
                    Text("\(rate.used) included reviews count toward the current refill-rate band’s threshold of \(threshold).")
                        .font(.caption).foregroundStyle(.secondary)
                        .background(DisclosureEscape {
                            detail = nil
                            helpFocused = true
                            helpAccessibilityFocused = true
                        })
                }
                if let observed = rate.observed, !observed.isEmpty {
                    Text("Observed \(observed)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 17).padding(.vertical, 10)
            .onAppear { model.notePresentedRate(rate) }
            .onChange(of: model.rateRetrieved) { model.notePresentedRate(rate) }
            .onChange(of: model.account) { model.notePresentedRate(rate) }
        } else if model.noActivity {
            // A week without reviews is a result of its own, not a missing panel.
            VStack(alignment: .leading, spacing: 6) {
                Text("Refill rate").font(.headline)
                Text(RateReading.noActivityText).font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("MyUsage.noActivity")
            }
            .padding(.horizontal, 17).padding(.vertical, 10)
        } else {
            unavailable("Refill rate")
        }
    }

    /// Stands in for a panel that a saved reading does not hold. A live reading always has both panels.
    private func unavailable(_ name: String) -> some View {
        Text("\(name) unavailable").font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 17).padding(.vertical, 12)
    }

    /// The link to the official page and the retrieval times of the CodeRabbit reading.
    private var codeRabbitLinks: some View {
        VStack(alignment: .leading, spacing: 6) {
            // A state that offers its own button into Chrome shows one route there, not two.
            if appearance.showsLinks, model.showsPersonalUsageLink {
                ServiceLink(title: "Open Personal Usage", theme: appearance.theme) { model.openDashboard() }
            }
            VStack(alignment: .leading, spacing: 2) {
                let hasRefill = model.rate != nil || model.noActivity
                if let rateTime = model.rateRetrieved, let chartTime = model.activityRetrieved,
                   rateTime == chartTime, hasRefill, model.activity != nil {
                    Text("Retrieved \(rateTime.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    if let date = model.rateRetrieved, hasRefill {
                        Text("Refill rate retrieved \(date.formatted(date: .abbreviated, time: .shortened))")
                    }
                    if let date = model.activityRetrieved, model.activity != nil {
                        Text("Daily activity retrieved \(date.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 17).padding(.top, 9)
        .padding(.bottom, appearance.theme == .liquidGlass ? SectionSurface.insideEdge : 9)
    }

    /// Refresh for every provider. It is always drawn, so an owner who uses only a further provider has it too.
    private var footer: some View {
        HStack {
            Spacer()
            // One indicator per read: the footer's only when no progress line is on screen above.
            if model.showsFooterProgress || hub.busy || cliReviews.busy {
                ProgressView().controlSize(.mini).accessibilityLabel("Refreshing")
            }
            Button {
                model.refresh()
                hub.refresh()
                cliReviews.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(!Self.refreshEnabled(codeRabbit: (model.enrolled, model.busy),
                                           providers: hub.models.map { ($0.connected, $0.busy) },
                                           cliReviews: (cliReviews.folder != nil, cliReviews.busy)))
        }
        .buttonStyle(.link).font(.system(size: 12))
        .padding(.horizontal, 17).padding(.vertical, 9)
    }

    /// Whether Refresh may be pressed: a provider that holds a sign-in is not reading at the moment.
    ///
    /// Before any provider holds a sign-in there is nothing a refresh may read. A provider that is reading is
    /// not read twice, so Refresh is off while every provider it could read is busy and stays on while one of
    /// them is idle: a slow service does not keep the owner from refreshing the others.
    ///
    /// - Parameters:
    ///   - codeRabbit: Whether the owner completed Use Chrome Sign-In for CodeRabbit, and whether it is reading.
    ///   - providers: For each further provider, whether it holds a stored sign-in and whether it is reading.
    ///   - cliReviews: Whether the owner chose a repository for the CLI reviews row, and whether the CLI runs.
    static func refreshEnabled(codeRabbit: (enrolled: Bool, busy: Bool),
                               providers: [(connected: Bool, busy: Bool)],
                               cliReviews: (chosen: Bool, busy: Bool) = (false, false)) -> Bool {
        (codeRabbit.enrolled && !codeRabbit.busy) || providers.contains { $0.connected && !$0.busy }
            || (cliReviews.chosen && !cliReviews.busy)
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }

    /// The end of the sign-in as the menu shows it, for example "Tue 2:16 AM".
    ///
    /// - Parameters:
    ///   - date: The expiry of the stored session.
    ///   - locale: The locale to format in; tests pin it.
    ///   - timeZone: The time zone to format in; tests pin it.
    static func signedInUntilText(_ date: Date, locale: Locale = .autoupdatingCurrent,
                                  timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var style = Date.FormatStyle(locale: locale, timeZone: timeZone)
        style = style.weekday(.abbreviated).hour().minute()
        return date.formatted(style)
    }
}

/// Renders the verified daily buckets and shares one selection across the plot and its text readout.
struct DailyActivityView: View {
    let activity: ActivityReading
    /// Whether the chart is folded away to its title: the owner's choice, saved with the popover's look. A plain
    /// binding with a default, so that a view built without it, as in the tests, is unfolded.
    var folded: Binding<Bool> = .constant(false)
    @State private var selectedDate: String?
    @State private var lastHoverLocation = NSEvent.mouseLocation
    @Binding var showsPeriod: Bool
    /// Whether the reading is drawn dimmed. Only its bars and numbers are; see ``opacity(of:dimmed:)``.
    var dimmed = false
    @FocusState private var graphFocused: Bool
    @FocusState private var periodFocused: Bool
    @AccessibilityFocusState private var periodAccessibilityFocused: Bool

    /// The parts of the chart that a dimmed reading draws differently.
    enum Part { case bars, numbers, labels, periodButton }

    /// How strongly a part of the chart is drawn. A dimmed reading dims its bars and the selected day's numbers.
    /// The 9-point labels and the period button keep full strength: dimmed, the labels were hard to read and the
    /// button looked disabled although it works (#8).
    static func opacity(of part: Part, dimmed: Bool) -> Double {
        guard dimmed else { return 1 }
        switch part {
        case .bars, .numbers: return 0.6
        case .labels, .periodButton: return 1
        }
    }

    private var days: [UsageDay] { activity.days }
    private var selection: UsageDay? { activity.selectedDay(for: selectedDate) }
    private var ceiling: Int {
        let highest = max(1, days.map(\.total).max() ?? 1)
        let magnitude = pow(10.0, floor(log10(Double(highest))))
        let multiple = [1.0, 1.5, 2, 3, 5, 6, 8, 10].first { $0 * magnitude >= Double(highest) } ?? 10
        return max(highest, Int(ceil(multiple * magnitude)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                foldButton
                Spacer()
                if !folded.wrappedValue { Text("Events").font(.caption).foregroundStyle(.secondary) }
            }
            // Folded, the chart keeps only its title, which brings the sections below it into view.
            if !folded.wrappedValue { details }
        }
    }

    /// The title, which folds the chart away or unfolds it, with a chevron that shows which.
    private var foldButton: some View {
        Button {
            folded.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                Text("Daily activity").font(.headline)
                Image(systemName: folded.wrappedValue ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folded.wrappedValue ? "Show the chart" : "Fold the chart away")
        .accessibilityLabel("Daily activity")
        .accessibilityValue(folded.wrappedValue ? "Collapsed" : "Expanded")
        .accessibilityIdentifier("MyUsage.activityFold")
    }

    /// The period, the chart, its legend and the selected day: what folding the chart hides.
    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                showsPeriod.toggle()
                periodFocused = true
            } label: {
                HStack(spacing: 4) {
                    Text(shortPeriod())
                    Image(systemName: showsPeriod ? "chevron.up" : "chevron.down").imageScale(.small)
                }
            }
            .buttonStyle(.plain).focusable().focused($periodFocused)
            .accessibilityFocused($periodAccessibilityFocused)
            .font(.system(size: 12)).foregroundStyle(.secondary)
            .opacity(Self.opacity(of: .periodButton, dimmed: dimmed))
            .accessibilityLabel("Activity period, \(shortPeriod())")
            .accessibilityValue(showsPeriod ? "Expanded" : "Collapsed")
            if showsPeriod {
                Text("\(activity.period)\nThe first and last dates include only events within this interval.")
                    .font(.caption).foregroundStyle(.secondary)
                    .background(DisclosureEscape {
                        showsPeriod = false
                        periodFocused = true
                        periodAccessibilityFocused = true
                    })
            }
            chart
            HStack(spacing: 9) {
                legend("Within limit", .blue)
                legend("Rate limited", .red)
                legend("Continued with credits", .green)
            }
            if let day = selection {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(dateName(day.date)) · \(day.total) total").fontWeight(.semibold)
                    Text("\(day.within) within · \(day.limited) limited · \(day.credits) with credits")
                }
                .font(.system(size: 11)).monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 7).padding(.horizontal, 10)
                .background(Color.popoverWell, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .opacity(Self.opacity(of: .numbers, dimmed: dimmed))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("MyUsage.selectedDay")
            }
        }
    }

    /// The period button and its accessibility label show both years when the user's calendar crosses New Year.
    func shortPeriod(locale: Locale = .autoupdatingCurrent) -> String {
        guard let first = days.first, let last = days.last else { return activity.timezone }
        guard let start = calendarDate(first.date), let end = calendarDate(last.date) else {
            return "\(first.date) – \(last.date) · \(activity.timezone)"
        }
        var calendar = locale.calendar
        calendar.timeZone = .gmt
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: .gmt).month(.abbreviated).day()
        let sameYear = calendar.isDate(start, equalTo: end, toGranularity: .year)
        return "\(start.formatted(sameYear ? style : style.year())) – \(end.formatted(style.year())) · \(activity.timezone)"
    }

    /// The chart labels both ends of the interval and spaces intermediate labels across its width.
    static func dateLabelIndices(dayCount: Int) -> Set<Int> {
        let maximumLabels = 8
        guard dayCount > maximumLabels else { return Set(0..<max(0, dayCount)) }
        let intervals = maximumLabels - 1
        return Set((0...intervals).map { tick in
            Int((Double(tick) * Double(dayCount - 1) / Double(intervals)).rounded())
        })
    }

    private var chart: some View {
        let scale = ceiling
        let buckets = days
        let highlightedDate = selection?.date
        let dateLabels = Self.dateLabelIndices(dayCount: buckets.count)
        let ticks = Array(Set([0, Int((Double(scale) / 3).rounded()),
                               Int((Double(scale) * 2 / 3).rounded()), scale])).sorted()
        return GeometryReader { geometry in
            let left: CGFloat = 24
            let plotHeight = geometry.size.height - 18
            let plotWidth = max(0, geometry.size.width - left)
            let column = plotWidth / CGFloat(max(buckets.count, 1))
            ZStack(alignment: .topLeading) {
                ForEach(ticks, id: \.self) { tick in
                    let y = plotHeight * (1 - CGFloat(tick) / CGFloat(scale))
                    Text(verbatim: "\(tick)").font(.system(size: 9)).foregroundStyle(.secondary)
                        .opacity(Self.opacity(of: .labels, dimmed: dimmed))
                        .frame(width: left - 4, alignment: .trailing)
                        .position(x: (left - 4) / 2, y: y)
                    Path { p in
                        p.move(to: CGPoint(x: left, y: y))
                        p.addLine(to: CGPoint(x: geometry.size.width, y: y))
                    }
                    .stroke(.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 0.6, dash: tick == 0 ? [] : [3, 2]))
                }
                .accessibilityHidden(true)
                ForEach(Array(buckets.enumerated()), id: \.element.date) { index, day in
                    dayColumn(day, selected: day.date == highlightedDate, height: plotHeight, width: column, scale: scale,
                              showLabel: dateLabels.contains(index))
                        .offset(x: left + CGFloat(index) * column)
                }
            }
            .focusable().focused($graphFocused)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Daily review events")
            .accessibilityHint("Use the left and right arrow keys to select a date.")
            .onKeyPress(.home) { selectedDate = buckets.first?.date; return .handled }
            .onKeyPress(.end) { selectedDate = buckets.last?.date; return .handled }
            .onMoveCommand { direction in
                guard let current = buckets.firstIndex(where: { $0.date == selection?.date }) else { return }
                switch direction {
                case .left: selectedDate = buckets[max(0, current - 1)].date
                case .right: selectedDate = buckets[min(buckets.count - 1, current + 1)].date
                default: break
                }
            }
        }
        .frame(height: 99).padding(.top, 5)
    }

    private func dayColumn(_ day: UsageDay, selected: Bool, height: CGFloat, width: CGFloat,
                           scale: Int, showLabel: Bool) -> some View {
        let barWidth = min(width, 20, max(2, width * 0.52))
        let eventLabel = day.total == 1 ? "1 event" : "\(day.total) events"
        return VStack(spacing: 2) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.10) : .clear)
                VStack(spacing: 0) {
                    Rectangle().fill(.green).frame(height: height * CGFloat(day.credits) / CGFloat(scale))
                    Rectangle().fill(.red).frame(height: height * CGFloat(day.limited) / CGFloat(scale))
                    Rectangle().fill(.blue).frame(height: height * CGFloat(day.within) / CGFloat(scale))
                }
                .frame(width: barWidth)
                .opacity(Self.opacity(of: .bars, dimmed: dimmed))
            }
            .frame(height: height)
            Text(verbatim: showLabel ? dayTick(day.date) : "")
                .font(.system(size: 9, weight: selected ? .bold : .regular))
                .foregroundStyle(selected ? .primary : .secondary)
                .opacity(Self.opacity(of: .labels, dimmed: dimmed))
                .lineLimit(1).fixedSize().frame(height: 13)
        }
        .frame(width: width).contentShape(Rectangle())
        .onContinuousHover { phase in
            let location = NSEvent.mouseLocation
            // A popover opening beneath a stationary pointer must still select the busiest day.
            guard case .active = phase, location != lastHoverLocation else { return }
            lastHoverLocation = location
            selectedDate = day.date
        }
        .onTapGesture { selectedDate = day.date; graphFocused = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(dateName(day.date, includeYear: true)), \(eventLabel), \(day.within) within limit, \(day.limited) rate limited, \(day.credits) continued with credits")
        .accessibilityIdentifier("MyUsage.day." + day.date)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selectedDate = day.date }
    }

    private func legend(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title).font(.system(size: 10))
        }
        .accessibilityElement(children: .combine)
    }

    /// Dashboard day keys represent Gregorian calendar dates, independent of the Mac's current time zone.
    private func calendarDate(_ raw: String) -> Date? {
        let values = raw.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard values.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: values[0], month: values[1], day: values[2]))
    }

    private func dateName(_ raw: String, includeYear: Bool = false) -> String {
        guard let date = calendarDate(raw) else { return raw }
        let style = Date.FormatStyle(timeZone: .gmt).month(.abbreviated).day()
        return date.formatted(includeYear ? style.year() : style)
    }

    /// Each bar uses the local calendar's day number so the tick agrees with the selected date above it.
    func dayTick(_ raw: String, locale: Locale = .autoupdatingCurrent) -> String {
        guard let date = calendarDate(raw) else { return raw }
        var calendar = locale.calendar
        calendar.timeZone = .gmt
        return calendar.component(.day, from: date).formatted(.number.locale(locale))
    }
}

/// Makes the scroll bar of the enclosing `NSScrollView` thin.
///
/// SwiftUI's `ScrollView` draws the regular-size system scroller, which looks thick and heavy next to the
/// popover's small type. This view sits in the scrolled content, finds the `NSScrollView` around it once it joins
/// a window, and switches its vertical scroller to the overlay style at the mini control size.
/// `PopoverView.scrollingSections` puts it behind the sections.
private struct ThinScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    /// An empty view that only reaches up to its scroll view.
    private final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // The scroll view is in place only once the view is in a window.
            guard let scrollView = enclosingScrollView else { return }
            scrollView.scrollerStyle = .overlay
            scrollView.verticalScroller?.controlSize = .mini
        }

        // Clicks and scrolls pass through to the sections.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
