import AppKit
import Combine
import SwiftUI

/// The look the owner chose for the popover in the … menu.
///
/// It exists because the owner wanted the Liquid Glass design of 2026-12-01 and today's background side by side, a
/// frosted background whose strength they set, light or dark regardless of macOS, and the links to each service's
/// own page only when they want them. `AppDelegate` creates one on the app's preferences and hands it to
/// ``PopoverView``; a change is saved at once.
@MainActor final class PopoverAppearance: ObservableObject {
    /// How the sections are drawn.
    enum Theme: String, CaseIterable, Identifiable, Sendable {
        /// Each section on a translucent card over a frosted background.
        case liquidGlass
        /// Today's flat sections on the popover's own background.
        case classic

        var id: String { rawValue }

        /// The menu item's title.
        var title: String {
            switch self {
            case .liquidGlass: return "Liquid Glass"
            case .classic: return "Classic"
            }
        }
    }

    /// Light or dark, or as macOS is set.
    enum Scheme: String, CaseIterable, Identifiable, Sendable {
        case system, light, dark

        var id: String { rawValue }

        /// The menu item's title.
        var title: String {
            switch self {
            case .system: return "Same as macOS"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }

        /// The appearance the popover is given, or `nil` to follow macOS.
        var appearance: NSAppearance? {
            switch self {
            case .system: return nil
            case .light: return NSAppearance(named: .aqua)
            case .dark: return NSAppearance(named: .darkAqua)
            }
        }
    }

    /// The opacities the … menu offers, strongest first.
    static let opacities: [Double] = [1, 0.85, 0.7, 0.55, 0.4]

    /// The preference keys. A version suffix lets a later meaning take a new key.
    enum Key {
        static let theme = "popover-theme-v1"
        static let scheme = "popover-scheme-v1"
        static let frosted = "popover-frosted-v1"
        static let opacity = "popover-opacity-v1"
        /// Still named after the dimming that the dot replaced in 1.6.4, so that the owner's choice carries over.
        static let badgesIcon = "popover-dims-icon-v1"
        static let showsLinks = "popover-shows-links-v1"
        static let activityFolded = "popover-activity-folded-v1"
    }

    @Published var theme: Theme { didSet { defaults?.set(theme.rawValue, forKey: Key.theme) } }
    @Published var scheme: Scheme { didSet { defaults?.set(scheme.rawValue, forKey: Key.scheme) } }
    /// Whether the Liquid Glass background blurs what lies behind the popover, as CSS `backdrop-filter: blur()`
    /// does.
    @Published var frosted: Bool { didSet { defaults?.set(frosted, forKey: Key.frosted) } }
    /// How strongly the Liquid Glass background's tint covers what lies behind it: 1 is solid, 0.4 lets most through.
    @Published var opacity: Double { didSet { defaults?.set(opacity, forKey: Key.opacity) } }
    /// Whether the rabbit in the menu bar carries a dot while a sign-in has ended, the … menu's Badge Icon When a
    /// Sign-In Ends (issue #3). On until the owner turns it off. ``MenuBarIcon`` reads it.
    @Published var badgesIcon: Bool { didSet { defaults?.set(badgesIcon, forKey: Key.badgesIcon) } }
    /// Whether each section shows its link to the service's own page, as CodeRabbit's Open Personal Usage.
    @Published var showsLinks: Bool { didSet { defaults?.set(showsLinks, forKey: Key.showsLinks) } }
    /// Whether the CodeRabbit section's Daily activity chart is folded away to its title, so that all three sections
    /// fit on a smaller screen. Unfolded by default.
    @Published var activityFolded: Bool { didSet { defaults?.set(activityFolded, forKey: Key.activityFolded) } }

    private let defaults: UserDefaults?

    /// Reads the saved choices, or the defaults of the 2026-12-01 design: Liquid Glass, frosted, 70 %, links shown.
    ///
    /// - Parameter defaults: Where the choices are saved; `nil` keeps them in memory only, for a drawn preview.
    init(defaults: UserDefaults?) {
        self.defaults = defaults
        theme = defaults?.string(forKey: Key.theme).flatMap(Theme.init(rawValue:)) ?? .liquidGlass
        scheme = defaults?.string(forKey: Key.scheme).flatMap(Scheme.init(rawValue:)) ?? .system
        frosted = defaults?.object(forKey: Key.frosted) as? Bool ?? true
        // An opacity the menu does not offer, written by hand or by a later version, falls back to the default.
        let saved = defaults?.object(forKey: Key.opacity) as? Double
        opacity = saved.flatMap { Self.opacities.contains($0) ? $0 : nil } ?? 0.7
        badgesIcon = defaults?.object(forKey: Key.badgesIcon) as? Bool ?? true
        showsLinks = defaults?.object(forKey: Key.showsLinks) as? Bool ?? true
        activityFolded = defaults?.object(forKey: Key.activityFolded) as? Bool ?? false
    }
}

/// The popover's background for the chosen look, drawn behind ``PopoverView``.
///
/// Classic leaves the popover's own background as it always was. Liquid Glass blurs what lies behind the popover
/// when frosted, then lays the theme's tint over it at the chosen opacity and a faint sky-to-lavender wash.
struct PopoverBackground: View {
    @ObservedObject var appearance: PopoverAppearance
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch appearance.theme {
        case .classic:
            Color.clear
        case .liquidGlass:
            // Dark mode is a deeper black with half the wash: the wash's light sky and lavender lifted the dark
            // background to a blue-grey (owner, 2026-12-03: "もうちょい暗く").
            let dark = colorScheme == .dark
            let wash = dark ? 0.09 : 0.16
            ZStack {
                if appearance.frosted { BehindWindowBlur() }
                (dark ? Color(white: 0.055) : Color(white: 0.97)).opacity(appearance.opacity)
                LinearGradient(colors: [Color(red: 0.55, green: 0.75, blue: 1).opacity(wash),
                                        Color(red: 0.75, green: 0.62, blue: 1).opacity(wash)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
    }
}

/// A blur of whatever lies behind the popover's window: the frosted part of the Liquid Glass background.
struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

extension View {
    /// Draws a section on its surface for the theme: a translucent card in Liquid Glass, flat in Classic.
    ///
    /// - Parameter theme: The owner's theme.
    func sectionSurface(_ theme: PopoverAppearance.Theme) -> some View {
        modifier(SectionSurface(theme: theme))
    }
}

/// The surface of one section. Used by ``PopoverView`` for CodeRabbit and by ``ProviderSection``.
struct SectionSurface: ViewModifier {
    let theme: PopoverAppearance.Theme
    @Environment(\.colorScheme) private var colorScheme

    /// The corner of a Liquid Glass card. 12 read as boxy and cramped beside the popover's own round corner
    /// (owner, 2026-12-04: "border-radiusが足りなくて窮屈でカクカク").
    static let cornerRadius: CGFloat = 16
    /// The space between a card and the popover's sides.
    static let sideMargin: CGFloat = 10
    /// Half the space between two cards, and between a card and the title or Refresh: each card keeps this much
    /// above and below itself.
    static let halfGap: CGFloat = 5
    /// The space inside a card above its title and below its last line.
    static let insideEdge: CGFloat = 14

    func body(content: Content) -> some View {
        switch theme {
        case .classic:
            content
        case .liquidGlass:
            let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
            content
                // In Dark mode the card sits just above the background, so the rim draws its edge more than the
                // fill does (owner, 2026-12-04: "前面パネルの色もうちょいBGに近づけて").
                .background(shape.fill(colorScheme == .dark ? Color.white.opacity(0.03) : Color.white.opacity(0.6)))
                // The light rim of glass: brighter at the top, as light falls on it.
                .overlay(shape.strokeBorder(LinearGradient(
                    colors: colorScheme == .dark ? [Color.white.opacity(0.18), Color.white.opacity(0.06)]
                                                 : [Color.white.opacity(0.95), Color.white.opacity(0.45)],
                    startPoint: .top, endPoint: .bottom), lineWidth: 1))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.3 : 0.07), radius: 8, y: 2)
                .padding(.horizontal, Self.sideMargin).padding(.vertical, Self.halfGap)
        }
    }
}

extension Color {
    /// The fill of a recessed part of a section: a gauge's track, the selected day's numbers, a pill button.
    ///
    /// It exists because the hierarchical styles (`.quaternary`, `.thinMaterial`) turn near black over the frosted
    /// popover in Dark mode, so tracks read as holes and the selected day as a black box. A tint of the text colour
    /// is a little lighter than the card in Dark mode and a little darker in Light mode, on screen and in drawn
    /// images alike. Used by ``UsageGauge``, ``GlassPillButtonStyle`` and `DailyActivityView`.
    static let popoverWell = Color.primary.opacity(0.1)
    /// The outline of a pill button, a step stronger than its fill. Used by ``GlassPillButtonStyle``.
    static let popoverPillRim = Color.primary.opacity(0.14)
}

/// A usage gauge as wide as its row: the share used, in the provider's colour, orange or red when it warns.
///
/// It replaces the 48-point bar of 1.3, which the owner found hard to read. Used by ``QuotaCardView`` and by the
/// CodeRabbit section's refill-rate band.
struct UsageGauge: View {
    /// The share used, 0 to 100. Values outside are drawn at the nearest end.
    let usedPercent: Double
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            let share = min(100, max(0, usedPercent)) / 100
            ZStack(alignment: .leading) {
                Capsule().fill(Color.popoverWell)
                // A share above zero stays visible as a dot, as CodeRabbit's bar does.
                if share > 0 {
                    Capsule().fill(tint).frame(width: max(6, proxy.size.width * share))
                }
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

/// The link from a section to the service's own page: a glass pill in Liquid Glass, a text link in Classic.
///
/// Shown only while ``PopoverAppearance/showsLinks`` is on. Used by ``PopoverView`` and ``ProviderSection``.
struct ServiceLink: View {
    let title: String
    let theme: PopoverAppearance.Theme
    let action: () -> Void

    var body: some View {
        switch theme {
        case .classic:
            Button(action: action) { label }
                .buttonStyle(.link).font(.system(size: 12))
        case .liquidGlass:
            Button(action: action) { label }
                .buttonStyle(GlassPillButtonStyle())
        }
    }

    private var label: some View {
        HStack(spacing: 3) { Text(title); Image(systemName: "arrow.up.right") }
    }
}

/// The pill of Liquid Glass's quieter buttons: the links to each service and a section's button beside its cards.
///
/// It exists so that **Add Account** and **Open Claude Console ↗** in one row share one shape, and so that the pill
/// is drawn with ``Color/popoverWell`` rather than a material that turns black over the frosted background. Used
/// by ``ServiceLink`` and ``ProviderSection``.
struct GlassPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        GlassPill(label: configuration.label, pressed: configuration.isPressed)
    }

    /// The drawn pill. A view of its own, because only a view can read whether the button is enabled.
    private struct GlassPill<Label: View>: View {
        let label: Label
        let pressed: Bool
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(enabled ? .primary : .secondary)
                .padding(.horizontal, 12).padding(.vertical, 5)
                // A press deepens the fill, as a system button darkens while it is held.
                .background(Capsule().fill(pressed ? Color.primary.opacity(0.18) : Color.popoverWell))
                .overlay(Capsule().strokeBorder(Color.popoverPillRim, lineWidth: 1))
                .contentShape(Capsule())
        }
    }
}
