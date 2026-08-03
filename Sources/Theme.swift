import SwiftUI

// Design tokens.
//
// Direction: the app icon is a blue tile that warms into teal, so the interface
// carries the same ramp instead of an unrelated brand colour. Blue is the
// resting accent — selection, links, the primary button — and the blue→teal
// gradient is spent only on things that *move*: the progress bar and the hero
// tile. Motion is the one place a gradient earns its keep.
//
// Status keeps its own vocabulary (green / amber / red) and never borrows the
// accent, because "this is interactive" and "this passed" must not look alike.
// Teal appears only at the far end of a gradient, never as a status dot, so it
// cannot be mistaken for green at 6 points.
//
// One typographic rule carries the app: **filenames are the product.** Every
// filename is set in SF Mono and nothing else is. Chrome stays SF Pro.

enum Theme {
    static let accent = Color(red: 0.106, green: 0.486, blue: 0.910)      // #1B7CE8
    static let accentDeep = Color(red: 0.059, green: 0.384, blue: 0.871)  // #0F62DE
    static let accentTeal = Color(red: 0.173, green: 0.776, blue: 0.745)  // #2CC6BE

    static let pass = Color(red: 0.204, green: 0.780, blue: 0.349)        // #34C759
    static let review = Color(red: 1.000, green: 0.624, blue: 0.039)      // #FF9F0A
    static let failure = Color(red: 0.941, green: 0.271, blue: 0.235)     // #F0453C

    static var accentGradient: LinearGradient {
        LinearGradient(colors: [accentDeep, accent, accentTeal],
                       startPoint: .leading, endPoint: .trailing)
    }

    /// Card surface. Sits just above the window background in both appearances.
    static let card = Color(nsColor: .controlBackgroundColor)
    static let hairline = Color.primary.opacity(0.07)

    /// Barely-there accent wash for the one card that leads the screen.
    static var heroWash: LinearGradient {
        LinearGradient(
            colors: [accent.opacity(0.13), accentTeal.opacity(0.07)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static let cardRadius: CGFloat = 12
    static let smallRadius: CGFloat = 8
    static let gutter: CGFloat = 24
}

// MARK: - Surfaces

extension View {
    /// The repeated container in this UI: a padded surface with a hairline.
    func cardSurface(padding: CGFloat = 14) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .strokeBorder(Theme.hairline, lineWidth: 1))
    }

    /// Same shape, tinted. Reserved for the single card that owns the screen —
    /// if two cards on one pane use it, neither leads.
    func heroSurface(padding: CGFloat = 18) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .background(Theme.heroWash, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .strokeBorder(Theme.accent.opacity(0.22), lineWidth: 1))
    }

    /// Small uppercase label above a group. Used only where it names a real
    /// grouping, never as decoration.
    func eyebrow() -> some View {
        self
            .font(.system(size: 10, weight: .semibold))
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(.tertiary)
    }
}

// MARK: - Atoms

/// Section header: large title plus the one sentence that says what this pane does.
struct PaneHeader<Trailing: View>: View {
    private let title: String
    private let subtitle: String
    private let trailing: Trailing

    init(_ title: String, _ subtitle: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 22, weight: .semibold))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, Theme.gutter)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }
}

extension PaneHeader where Trailing == EmptyView {
    init(_ title: String, _ subtitle: String) {
        self.init(title, subtitle) { EmptyView() }
    }
}

/// A filename rendered as the app's central artifact.
///
/// The timestamp prefix is derived mechanically from the capture time and can
/// never be wrong; the summary is the model's judgment and is the only part
/// worth reviewing. Dimming the first and brightening the second tells the eye
/// where to go.
struct FilenameView: View {
    let name: String
    var isProposal: Bool
    var size: CGFloat = 11.5
    /// Off where the filename is also a tap target — text selection swallows
    /// the tap, and a name you cannot click is worse than one you cannot select.
    var selectable: Bool = true

    private var parts: (prefix: String, body: String) {
        // Proposals look like 20260321-220352_요약설명.png
        guard isProposal, let underscore = name.firstIndex(of: "_") else {
            return ("", name)
        }
        return (String(name[..<name.index(after: underscore)]),
                String(name[name.index(after: underscore)...]))
    }

    /// The two `textSelection` values are different concrete types, so this
    /// branches instead of feeding a ternary to one modifier.
    @ViewBuilder var body: some View {
        if selectable {
            styled.textSelection(.enabled)
        } else {
            styled.textSelection(.disabled)
        }
    }

    private var styled: some View {
        let p = parts
        return (
            Text(p.prefix).foregroundStyle(.tertiary)
            + Text(p.body).foregroundStyle(isProposal ? .primary : .secondary)
        )
        .font(.system(size: size, design: .monospaced))
        .lineLimit(2)
        .truncationMode(.middle)
    }
}

struct StatusDot: View {
    let color: Color
    var size: CGFloat = 6
    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}

enum ChipTone {
    case neutral, accent, success, warning, danger

    var foreground: Color {
        switch self {
        case .neutral: return .secondary
        case .accent: return Theme.accent
        case .success: return Theme.pass
        case .warning: return Theme.review
        case .danger: return Theme.failure
        }
    }

    var background: Color {
        switch self {
        case .neutral: return Color.primary.opacity(0.07)
        case .accent: return Theme.accent.opacity(0.14)
        case .success: return Theme.pass.opacity(0.16)
        case .warning: return Theme.review.opacity(0.16)
        case .danger: return Theme.failure.opacity(0.16)
        }
    }
}

/// Compact status/metadata pill. Carries one fact, never a sentence.
struct Chip: View {
    let text: String
    var tone: ChipTone = .neutral
    var icon: String?

    var body: some View {
        HStack(spacing: 3) {
            if let icon { Image(systemName: icon).font(.system(size: 8, weight: .semibold)) }
            Text(text).font(.system(size: 9.5, weight: .semibold))
        }
        .foregroundStyle(tone.foreground)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(tone.background, in: Capsule())
    }
}

/// Progress bar drawn by hand because `ProgressView` takes a `tint`, not a
/// gradient, and the blue→teal ramp is the one place this app shows movement.
struct GradientBar: View {
    /// nil renders the indeterminate sweep — a real state here, since Ollama
    /// reports "pulling manifest" long before it knows a byte total.
    var value: Double?
    var height: CGFloat = 6

    @State private var sweep = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                if let value {
                    let clamped = min(1, max(0, value))
                    Capsule()
                        .fill(Theme.accentGradient)
                        // Floor the width at one dot so a single finished item is
                        // visible — but only once there *is* one. At zero the bar
                        // should read as empty, not as a stray blue mark.
                        .frame(width: clamped <= 0 ? 0 : max(height, geo.size.width * clamped))
                        .animation(.easeOut(duration: 0.25), value: value)
                } else {
                    Capsule()
                        .fill(Theme.accentGradient)
                        .frame(width: geo.size.width * 0.35)
                        .offset(x: sweep ? geo.size.width * 0.65 : 0)
                        .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true),
                                   value: sweep)
                        .onAppear { sweep = true }
                }
            }
        }
        .frame(height: height)
    }
}

/// Primary action. A gradient fill rather than `.borderedProminent` so the one
/// button that starts real work does not look like the three that do not.
struct HeroButtonStyle: ButtonStyle {
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background {
                Capsule().fill(enabled
                    ? AnyShapeStyle(Theme.accentGradient)
                    : AnyShapeStyle(Color.secondary.opacity(0.35)))
            }
            .opacity(configuration.isPressed ? 0.82 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
