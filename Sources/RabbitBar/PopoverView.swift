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

/// Presents the current `UsageState` when the owner opens the menu bar rabbit: the sentence and button of the
/// state, and the last verified reading shown, dimmed or hidden as that state asks.
struct PopoverView: View {
    @ObservedObject var model: UsageModel
    @State private var detail: UsageDetail?
    @FocusState private var helpFocused: Bool
    @AccessibilityFocusState private var helpAccessibilityFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("CodeRabbit").font(.system(size: 17, weight: .bold))
                    Text(model.organization.map { "\($0) · Personal Usage" } ?? "Personal Usage")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    if let until = model.signedInUntil, until > Date() {
                        // Information only: the sign-in ends at the cookie's expiry. A time already past would
                        // read as the same weekday next week, so it is not shown.
                        Text("Signed in until \(Self.signedInUntilText(until))")
                        Divider()
                    }
                    Toggle("Launch at Login", isOn: Binding(
                        get: { model.loginEnabled },
                        set: { model.toggleLogin($0) }
                    ))
                    Divider()
                    Button("Quit CodeRabbit Usage") { model.quit() }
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
            .padding(.horizontal, 17).padding(.top, 13).padding(.bottom, 10)
            Divider()

            if !model.loginMessage.isEmpty {
                Text(model.loginMessage).font(.caption).padding(.horizontal, 17).padding(.top, 8)
            }
            statePanel

            if model.state == .firstLaunch {
                // First launch offers its one button and nothing to refresh.
                EmptyView()
            } else {
                // A sentence or button above the panels is set apart from them.
                if hasStatePanel, model.showsReading || (model.busy && !model.readingSignIn) { Divider() }
                if model.showsReading {
                    if model.dimsReading {
                        // Says in words what the dimming means, for the eye and for VoiceOver alike.
                        Label("Last saved reading", systemImage: "clock")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 17).padding(.top, 8)
                            .accessibilityIdentifier("RabbitBar.lastReading")
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        ratePanel
                        Divider()
                        if let activity = model.activity, !activity.days.isEmpty {
                            DailyActivityView(activity: activity, showsPeriod: Binding(
                                get: { detail == .period }, set: { detail = $0 ? .period : nil }
                            ))
                                .id(model.visitID)
                                .padding(.horizontal, 17).padding(.vertical, 10)
                        } else {
                            unavailable("Daily activity")
                        }
                    }
                    // A reading that can no longer be refreshed without the owner is drawn dimmed, and stays legible.
                    .opacity(model.dimsReading ? 0.6 : 1)
                } else if model.busy, !model.readingSignIn {
                    // The read that Use Chrome Sign-In started already reports its progress under that button.
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading Personal Usage…")
                    }
                    .font(.callout).padding(.horizontal, 17).padding(.vertical, 12)
                }
                Divider()
                footer
            }
        }
        .frame(width: 350, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: model.visitID) { detail = nil }
        .onChange(of: model.account) { detail = nil }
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
                            .accessibilityIdentifier("RabbitBar.rule")
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: model.busy ? "arrow.triangle.2.circlepath" : "info.circle")
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 17).padding(.top, 10)
            .accessibilityIdentifier("RabbitBar.message")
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
                case .openSystemSettings:
                    Button {
                        model.openChromeDataSettings()
                    } label: {
                        HStack(spacing: 3) { Text("Open System Settings"); Image(systemName: "arrow.up.right") }
                    }
                    .buttonStyle(.borderedProminent)
                    // The second step for an owner who never completed a read: Refresh is not theirs yet.
                    if model.offersChromeSignInRetry {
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
                    .accessibilityIdentifier("RabbitBar.hourly")
                    Spacer(minLength: 2)
                    if let previous = model.previousRate, previous != rate.hourly {
                        Text("\(previous < rate.hourly ? "↑" : "↓") from \(number(previous)) last visit")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel("Previous visit \(number(previous)) reviews per hour")
                    }
                }
                HStack(spacing: 4) {
                    Text(rate.usedText)
                        .accessibilityIdentifier("RabbitBar.count")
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
                            .accessibilityIdentifier("RabbitBar.percent")
                    }
                }
                .font(.system(size: 11.5))
                // An open-ended band has no threshold, so its bar is full, as on the official card.
                ProgressView(value: rate.percent ?? 100, total: 100)
                    .tint(.secondary).controlSize(.small).accessibilityHidden(true)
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
                    .accessibilityIdentifier("RabbitBar.noActivity")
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

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                // A state that offers its own button into Chrome shows one route there, not two.
                if model.action != .openCodeRabbit, model.action != .signIn {
                    Button {
                        model.openDashboard()
                    } label: {
                        HStack(spacing: 3) { Text("Open Personal Usage"); Image(systemName: "arrow.up.right") }
                    }
                }
                Spacer()
                // One indicator per read: the footer's only when no progress line is on screen above.
                if model.busy, model.showsReading, !model.readingSignIn {
                    ProgressView().controlSize(.mini).accessibilityLabel("Refreshing")
                }
                Button {
                    model.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                // Before the owner pressed Use Chrome Sign-In there is nothing a refresh may read.
                .disabled(model.busy || !model.enrolled)
            }
            .buttonStyle(.link).font(.system(size: 12))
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
        .padding(.horizontal, 17).padding(.vertical, 9)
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
    @State private var selectedDate: String?
    @State private var lastHoverLocation = NSEvent.mouseLocation
    @Binding var showsPeriod: Bool
    @FocusState private var graphFocused: Bool
    @FocusState private var periodFocused: Bool
    @AccessibilityFocusState private var periodAccessibilityFocused: Bool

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
                Text("Daily activity").font(.headline)
                Spacer()
                Text("Events").font(.caption).foregroundStyle(.secondary)
            }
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
                .padding(.vertical, 5).padding(.horizontal, 8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("RabbitBar.selectedDay")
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
                RoundedRectangle(cornerRadius: 3)
                    .fill(selected ? Color.accentColor.opacity(0.10) : .clear)
                VStack(spacing: 0) {
                    Rectangle().fill(.green).frame(height: height * CGFloat(day.credits) / CGFloat(scale))
                    Rectangle().fill(.red).frame(height: height * CGFloat(day.limited) / CGFloat(scale))
                    Rectangle().fill(.blue).frame(height: height * CGFloat(day.within) / CGFloat(scale))
                }
                .frame(width: barWidth)
            }
            .frame(height: height)
            Text(verbatim: showLabel ? dayTick(day.date) : "")
                .font(.system(size: 9, weight: selected ? .bold : .regular))
                .foregroundStyle(selected ? .primary : .secondary)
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
        .accessibilityIdentifier("RabbitBar.day." + day.date)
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
