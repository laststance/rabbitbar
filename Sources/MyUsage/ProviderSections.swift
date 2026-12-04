import SwiftUI

/// Draws one provider other than CodeRabbit: its name, its cards and what the owner can do next.
///
/// ``PopoverView`` places one per model of ``ProviderHub``. While the provider holds no sign-in it shows one
/// sentence and the provider's button; afterwards it shows one card per account, each allowance with a gauge as
/// wide as the card, and the link to the service's own page while the owner wants links.
struct ProviderSection: View {
    @ObservedObject var model: ProviderModel
    @ObservedObject var appearance: PopoverAppearance

    var body: some View {
        // In Liquid Glass two accounts, and an account and the buttons, stand further apart than a card's own rows.
        VStack(alignment: .leading, spacing: appearance.theme == .liquidGlass ? 12 : 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // Liquid Glass marks each section with its colour, as the design does.
                if appearance.theme == .liquidGlass {
                    Circle().fill(model.text.accent.color).frame(width: 7, height: 7)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                        .accessibilityHidden(true)
                }
                Text(model.text.name).font(.headline)
                Text(model.text.subtitle).font(.caption).foregroundStyle(.secondary)
                Spacer()
                // The press reports its own progress under the button.
                if model.busy, !model.pressing {
                    ProgressView().controlSize(.mini).accessibilityLabel("Reading \(model.text.name)")
                }
            }
            if model.cards.isEmpty, model.notice.isEmpty, !model.pressing, !model.waitingForSignIn {
                Text(model.text.invitation)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("MyUsage.\(model.id).invitation")
            }
            ForEach(model.cards) { card in
                QuotaCardView(card: card, problem: model.problems[card.id], clock: model.clock,
                              provider: model.text.name, button: model.text.button, accent: model.text.accent)
            }
            if !model.notice.isEmpty {
                Label(model.notice, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("MyUsage.\(model.id).notice")
            }
            // While a press waits for the owner to sign in in Chrome, the waiting line replaces the button.
            if model.waitingForSignIn { waitingRow } else { buttons }
            // Beside a quiet button the link shares its row, as in the design; otherwise it has its own.
            if showsLink, !linkSharesTheButtonRow { dashboardLink }
            if let retrieved = model.retrieved {
                Text("Retrieved \(retrieved.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 17).padding(.vertical, appearance.theme == .liquidGlass ? SectionSurface.insideEdge : 10)
        .sectionSurface(appearance.theme)
        .accessibilityIdentifier("MyUsage.\(model.id)")
    }

    /// The line shown while a press waits for the owner to sign in in Chrome: a spinner, what it waits for, and a
    /// Cancel. It replaces the provider's button, so the owner does not press it again.
    @ViewBuilder private var waitingRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for your \(model.text.name) sign-in in Chrome…")
            }
            .font(.callout)
            Button("Cancel") { model.cancelWaiting() }
                .accessibilityIdentifier("MyUsage.\(model.id).cancelWait")
        }
        .accessibilityIdentifier("MyUsage.\(model.id).waiting")
    }

    /// The button a failed press offers, the provider's button and the progress of its press.
    @ViewBuilder private var buttons: some View {
        if model.offersButton || model.offer != nil {
            VStack(alignment: .leading, spacing: 6) {
                // The step a press asked for comes first, as the notice above names it first.
                offeredStep
                if model.offersButton {
                    if model.connected, !model.cards.isEmpty {
                        // Beside a card the button is the quieter of the section's controls.
                        HStack(spacing: 8) {
                            quietButton
                                .disabled(model.pressing)
                                .help(model.text.addHint ?? "")
                            if showsLink {
                                Spacer(minLength: 8)
                                dashboardLink
                            }
                        }
                    } else {
                        Button(model.text.button) { model.connect() }
                            .buttonStyle(.borderedProminent).disabled(model.pressing)
                    }
                }
                if let progress = model.pressProgress {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(progress)
                    }
                    .font(.callout)
                }
                // Liquid Glass keeps the hint in the button's tooltip, as design F shows no sentence there.
                if model.connected, appearance.theme == .classic, let hint = model.text.addHint {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The provider's button beside its cards: in Liquid Glass the pill of the link beside it, in Classic a small
    /// system button.
    @ViewBuilder private var quietButton: some View {
        switch appearance.theme {
        case .liquidGlass:
            Button(model.text.button) { model.connect() }.buttonStyle(GlassPillButtonStyle())
        case .classic:
            Button(model.text.button) { model.connect() }.controlSize(.small)
        }
    }

    /// Whether the section shows its link to the service's own page. One route into Chrome at a time: a section
    /// that offers its sign-in page shows no second link.
    private var showsLink: Bool {
        appearance.showsLinks && model.text.dashboardURL != nil && model.connected && model.offer == nil
    }

    /// Whether the link is drawn in the row of the quiet button beside the cards. While the section waits for a
    /// sign-in that row is not drawn, so the link has a row of its own.
    private var linkSharesTheButtonRow: Bool {
        model.offersButton && model.connected && !model.cards.isEmpty && !model.waitingForSignIn
    }

    private var dashboardLink: some View {
        ServiceLink(title: model.text.dashboardTitle, theme: appearance.theme) { model.openDashboard() }
            .accessibilityIdentifier("MyUsage.\(model.id).dashboard")
    }

    /// The button for the step a failed press asked for: the provider's sign-in page, or System Settings.
    @ViewBuilder private var offeredStep: some View {
        switch model.offer {
        case .signIn:
            Button {
                model.signIn()
            } label: {
                HStack(spacing: 3) { Text(model.text.signInTitle); Image(systemName: "arrow.up.right") }
            }
        case .openSystemSettings:
            Button {
                model.openChromeDataSettings()
            } label: {
                HStack(spacing: 3) { Text("Open System Settings"); Image(systemName: "arrow.up.right") }
            }
        case nil:
            EmptyView()
        }
    }
}

extension ProviderAccent {
    /// The SwiftUI colour of the accent.
    var color: Color {
        switch self {
        case .blue: return .blue
        case .violet: return .purple
        case .green: return .green
        }
    }
}

/// One account's card: its title, its plan badge, its rows and, when it could not be refreshed, why.
struct QuotaCardView: View {
    let card: QuotaCard
    let problem: QuotaProblem?
    /// The moment countdowns are computed against.
    let clock: Date
    let provider: String
    let button: String
    /// The colour of the card's gauges and badge.
    var accent: ProviderAccent = .blue

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // A card without a title, a badge and a state, such as Muse's when the plan is not known, has no title row.
            if !card.title.isEmpty || !(card.badge ?? "").isEmpty || problem != nil {
                HStack(spacing: 6) {
                    Text(card.title)
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .opacity(Self.opacity(of: problem))
                    // The state of a card that could not be refreshed stands beside its title at full strength, so
                    // that eye and VoiceOver meet it before the amounts.
                    if problem != nil {
                        Text(Self.notRefreshed)
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    if let badge = card.badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(accent.color)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(accent.color.opacity(0.14)))
                            .opacity(Self.opacity(of: problem))
                    }
                }
            }
            // The line that tells two cards with one title apart has a line of its own, so that a long title does
            // not cut it short.
            if let subtitle = card.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .opacity(Self.opacity(of: problem))
            }
            // What to do and the date of the last reading come before the amounts they speak about.
            if let problem {
                Text(ProviderModel.caption(for: problem, provider: provider, button: button))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Last reading \(card.retrieved.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in
                    row(line)
                }
            }
            // A card that could not be refreshed is drawn dimmed, title and rows alike, and stays legible. Its
            // state, and the sentence that says what to do, keep their full strength.
            .opacity(Self.opacity(of: problem))
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MyUsage.card.\(card.id)")
    }

    @ViewBuilder private func row(_ line: QuotaLine) -> some View {
        switch line {
        case .meter(let label, let usedPercent, let value, let ends, let kind):
            let countdown = ends.map { Quota.countdown(to: $0, now: clock) }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // The label takes what the value leaves. A long name gets a second line before it is cut short.
                    Text(label).lineLimit(2).truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(value).monospacedDigit().lineLimit(1).fontWeight(.medium)
                }
                .font(.system(size: 12))
                HStack(spacing: 8) {
                    UsageGauge(usedPercent: usedPercent,
                               tint: tint(Quota.barTint(usedPercent: usedPercent, kind: kind)))
                    // An allowance's value is its used share already; a credit shows the share beside its gauge.
                    if case .credit = kind {
                        Text("\(Quota.percent(usedPercent)) used").monospacedDigit().lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    if let countdown {
                        CountdownChip(text: countdown,
                                      tint: Quota.countdownTint(usedPercent: usedPercent, ends: ends, kind: kind,
                                                                now: clock))
                    }
                }
                .font(.system(size: 11))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.spokenMeter(label: label, usedPercent: usedPercent, value: value,
                                                 countdown: countdown, kind: kind))
        case .amount(let label, let value):
            HStack(spacing: 8) {
                Text(label).lineLimit(1)
                Spacer(minLength: 4)
                Text(value).monospacedDigit().lineLimit(1)
            }
            .font(.system(size: 12))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(label), \(value)")
        }
    }

    /// The state beside the title of a card that could not be refreshed.
    static let notRefreshed = "Not refreshed"

    /// How strongly a card's title and rows are drawn: fully while the card reads, at 60 % once it could not be
    /// refreshed, as the CodeRabbit section draws a reading it can no longer refresh.
    static func opacity(of problem: QuotaProblem?) -> Double {
        problem == nil ? 1 : 0.6
    }

    /// What VoiceOver says for one meter row, which it reads as a single element.
    ///
    /// A credit's value names the money left, so the used share is added; an allowance's value is the used
    /// share already. A credit ends, an allowance resets.
    ///
    /// - Parameters:
    ///   - value: The row's value text, such as `$50.00 left` or `9% used`.
    ///   - countdown: The row's countdown text, or `nil` when the row has no end.
    static func spokenMeter(label: String, usedPercent: Double, value: String, countdown: String?,
                            kind: MeterKind) -> String {
        switch kind {
        case .credit:
            return "\(label), \(value), \(Quota.percent(usedPercent)) used" + (countdown.map { ", ends in \($0)" } ?? "")
        case .allowance:
            return "\(label), \(value)" + (countdown.map { ", resets in \($0)" } ?? "")
        }
    }

    /// The gauge's colour: the provider's own unless the meter warns.
    private func tint(_ tint: Quota.Tint) -> Color {
        switch tint {
        case .normal: return accent.color
        case .warning: return .orange
        case .critical: return .red
        }
    }
}

/// The time left on a small capsule, orange or red when the meter warns, as the urgent chip of the design.
private struct CountdownChip: View {
    let text: String
    let tint: Quota.Tint

    var body: some View {
        Text(text).monospacedDigit().lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .foregroundStyle(foreground)
            .background(Capsule().fill(background))
    }

    private var foreground: Color {
        switch tint {
        case .normal: return .secondary
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private var background: Color {
        switch tint {
        case .normal: return Color.primary.opacity(0.07)
        case .warning: return Color.orange.opacity(0.18)
        case .critical: return Color.red.opacity(0.18)
        }
    }
}
