import SwiftUI

/// Draws one provider other than CodeRabbit: its name, its cards and what the owner can do next.
///
/// ``PopoverView`` places one per model of ``ProviderHub``. While the provider holds no sign-in it shows one
/// sentence and the provider's button; afterwards it shows one card per account in rows of label, bar, value
/// and countdown.
struct ProviderSection: View {
    @ObservedObject var model: ProviderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(model.text.name).font(.headline)
                Text(model.text.subtitle).font(.caption).foregroundStyle(.secondary)
                Spacer()
                // The press reports its own progress under the button.
                if model.busy, !model.pressing {
                    ProgressView().controlSize(.mini).accessibilityLabel("Reading \(model.text.name)")
                }
            }
            if model.cards.isEmpty, model.notice.isEmpty, !model.pressing {
                Text(model.text.invitation)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("MyUsage.\(model.id).invitation")
            }
            ForEach(model.cards) { card in
                QuotaCardView(card: card, problem: model.problems[card.id], clock: model.clock,
                              provider: model.text.name, button: model.text.button)
            }
            if !model.notice.isEmpty {
                Label(model.notice, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("MyUsage.\(model.id).notice")
            }
            buttons
            if let retrieved = model.retrieved {
                Text("Retrieved \(retrieved.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 17).padding(.vertical, 10)
        .accessibilityIdentifier("MyUsage.\(model.id)")
    }

    /// Whether the provider's own button is drawn: always before a sign-in is stored, always for a provider
    /// with several accounts, and for a single account whose sign-in ended.
    private var offersButton: Bool {
        !model.connected || model.text.addHint != nil || model.problems.values.contains(.signInEnded)
    }

    /// The provider's button, the progress of its press, and the button a failed press offers.
    @ViewBuilder private var buttons: some View {
        if offersButton || model.offer != nil {
            VStack(alignment: .leading, spacing: 6) {
                if offersButton {
                    if model.connected {
                        // With a sign-in stored the button is the quieter of the section's controls.
                        Button(model.text.button) { model.connect() }
                            .controlSize(.small).disabled(model.pressing)
                    } else {
                        Button(model.text.button) { model.connect() }
                            .buttonStyle(.borderedProminent).disabled(model.pressing)
                    }
                }
                if model.pressing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading your sign-in from Chrome…")
                    }
                    .font(.callout)
                }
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
                if model.connected, let hint = model.text.addHint {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(card.title)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let badge = card.badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in
                    row(line)
                }
            }
            // A card that could not be refreshed is drawn dimmed, and stays legible.
            .opacity(problem == nil ? 1 : 0.6)
            if let problem {
                Text(ProviderModel.caption(for: problem, provider: provider, button: button))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Last reading \(card.retrieved.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MyUsage.card.\(card.id)")
    }

    @ViewBuilder private func row(_ line: QuotaLine) -> some View {
        switch line {
        case .meter(let label, let usedPercent, let value, let ends, let kind):
            let countdown = ends.map { Quota.countdown(to: $0, now: clock) }
            HStack(spacing: 8) {
                Text(label).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ProgressView(value: min(100, max(0, usedPercent)), total: 100)
                    .tint(color(Quota.barTint(usedPercent: usedPercent, kind: kind)))
                    .controlSize(.small).frame(width: 56).accessibilityHidden(true)
                Text(value).monospacedDigit().lineLimit(1).fixedSize()
                Text(countdown ?? "")
                    .monospacedDigit().lineLimit(1)
                    .foregroundStyle(color(Quota.countdownTint(usedPercent: usedPercent, ends: ends, kind: kind, now: clock)))
                    .frame(width: 50, alignment: .trailing)
            }
            .font(.system(size: 12))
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

    /// The colour of a tint: the secondary colour unless the meter warns.
    private func color(_ tint: Quota.Tint) -> Color {
        switch tint {
        case .normal: return .secondary
        case .warning: return .orange
        case .critical: return .red
        }
    }
}
