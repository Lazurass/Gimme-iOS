import SwiftUI

// MARK: - Appearance
//
// Neutral black/white/gray base; purple is accent-only (Download button,
// progress, selected tab, small highlights) except in Purple mode, where it
// gets stronger. Persisted with @AppStorage("gimmeAppearance") and applied
// app-wide from GimmeApp.

enum GimmeAppearance: String, CaseIterable, Identifiable {
    case dark
    case light
    case purple
    case minimalist
    case void
    case terminal
    case paper
    case graphite
    case lavenderHaze
    case blueprint
    case obsidian
    case signal
    case mono
    case tidal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .dark: return "Dark"
        case .light: return "Light"
        case .purple: return "Purple"
        case .minimalist: return "Minimalist"
        case .void: return "Void"
        case .terminal: return "Terminal"
        case .paper: return "Paper"
        case .graphite: return "Graphite"
        case .lavenderHaze: return "Lavender Haze"
        case .blueprint: return "Blueprint"
        case .obsidian: return "Obsidian"
        case .signal: return "Signal"
        case .mono: return "Mono"
        case .tidal: return "Tidal"
        }
    }

    var colorScheme: ColorScheme {
        (self == .light || self == .paper || self == .tidal) ? .light : .dark
    }

    /// Real/frosted glass surfaces only in Liquid Glass mode; the other
    /// modes use solid surfaces.
    var glassEnabled: Bool { false }
}


struct GimmeThemeStyle { let background,backgroundSecondary,accent,card,border: Color; let radius: CGFloat }
extension Color { init(hex: UInt) { self.init(red: Double((hex>>16)&255)/255, green: Double((hex>>8)&255)/255, blue: Double(hex&255)/255) } }
extension GimmeAppearance {
    var theme: GimmeThemeStyle? { switch self {
    case .void: return .init(background: Color(hex: 0x08080B), backgroundSecondary: Color(hex: 0x130D1B), accent: Color(hex: 0xA970FF), card: Color(hex: 0x111116), border: Color(hex: 0x25232C), radius: 14)
    case .terminal: return .init(background: Color(hex: 0x090D0F), backgroundSecondary: Color(hex: 0x101918), accent: Color(hex: 0x8CE6C3), card: Color(hex: 0x11191B), border: Color(hex: 0x243432), radius: 8)
    case .paper: return .init(background: Color(hex: 0xF3F0EA), backgroundSecondary: Color(hex: 0xEAE5DC), accent: Color(hex: 0x7050B8), card: Color(hex: 0xFFFFFF), border: Color(hex: 0xE5E0D7), radius: 16)
    case .graphite: return .init(background: Color(hex: 0x17181B), backgroundSecondary: Color(hex: 0x1C1D21), accent: Color(hex: 0xFFAD66), card: Color(hex: 0x222429), border: Color(hex: 0x34363C), radius: 12)
    case .lavenderHaze: return .init(background: Color(hex: 0x100E17), backgroundSecondary: Color(hex: 0x1C1427), accent: Color(hex: 0xC5A4FF), card: Color(hex: 0x1A1722), border: Color(hex: 0x30263C), radius: 18)
    case .blueprint: return .init(background: Color(hex: 0x091321), backgroundSecondary: Color(hex: 0x101F32), accent: Color(hex: 0x65C9FF), card: Color(hex: 0x101E30), border: Color(hex: 0x203A54), radius: 10)
    case .obsidian: return .init(background: Color(hex: 0x0C0B0D), backgroundSecondary: Color(hex: 0x151116), accent: Color(hex: 0xC49BDA), card: Color(hex: 0x161417), border: Color(hex: 0x2A252C), radius: 20)
    case .signal: return .init(background: Color(hex: 0x0A0D0B), backgroundSecondary: Color(hex: 0x111A12), accent: Color(hex: 0xB6F36B), card: Color(hex: 0x121813), border: Color(hex: 0x27342A), radius: 12)
    case .mono: return .init(background: Color(hex: 0x101010), backgroundSecondary: Color(hex: 0x181818), accent: Color(hex: 0xF1F1F1), card: Color(hex: 0x191919), border: Color(hex: 0x303030), radius: 6)
    case .tidal: return .init(background: Color(hex: 0xEDF2F6), backgroundSecondary: Color(hex: 0xE3EBF2), accent: Color(hex: 0x547CE8), card: Color(hex: 0xFFFFFF), border: Color(hex: 0xDCE4ED), radius: 22)
    default: return nil } }
}

// MARK: - App color (accent)
//
// User-picked accent (Settings → App Color, default Purple), persisted with
// @AppStorage("gimmeAppColor") and injected as \.gimmeAccent from GimmeApp.
// Buttons, progress, selected states, stat icons, and glass tints use it.

enum GimmeAppColor: String, CaseIterable, Identifiable {
    case blue
    case purple
    case green
    case orange
    case pink

    var id: String { rawValue }

    var label: String {
        switch self {
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .green: return "Green"
        case .orange: return "Orange"
        case .pink: return "Pink"
        }
    }

    var color: Color {
        switch self {
        case .blue: return Color(red: 0.04, green: 0.52, blue: 1.0)
        case .purple: return Color(red: 0x7C / 255.0, green: 0x3A / 255.0, blue: 0xED / 255.0)
        case .green: return Color(red: 0.20, green: 0.78, blue: 0.35)
        case .orange: return Color(red: 1.0, green: 0.58, blue: 0.0)
        case .pink: return Color(red: 1.0, green: 0.18, blue: 0.57)
        }
    }
}


private struct GimmeAccentKey: EnvironmentKey {
    static let defaultValue: Color = GimmeAppColor.purple.color
}

extension EnvironmentValues {
    var gimmeAccent: Color {
        get { self[GimmeAccentKey.self] }
        set { self[GimmeAccentKey.self] = newValue }
    }
}

private struct GimmeAppearanceKey: EnvironmentKey {
    static let defaultValue: GimmeAppearance = .void
}

extension EnvironmentValues {
    var gimmeAppearance: GimmeAppearance {
        get { self[GimmeAppearanceKey.self] }
        set { self[GimmeAppearanceKey.self] = newValue }
    }
}

// MARK: - Liquid Glass styling
//
// On iOS 26+ in Liquid Glass mode these modifiers use real Liquid Glass
// (`.glassEffect`); on iOS 17–25 they fall back to a frosted material with
// a subtle edge, so the deployment target can stay at iOS 17.0. In Dark /
// Light / Purple modes they render solid surfaces instead.

private struct GimmeGlassModifier<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    var interactive: Bool = false

    @Environment(\.gimmeAppearance) private var appearance
    @ViewBuilder
    func body(content: Content) -> some View {
        if appearance.glassEnabled {
            if #available(iOS 26.0, *) {
                content
                    .glassEffect(
                        gimmeGlassMaterial(tint: tint, interactive: interactive),
                        in: shape
                    )
                    .overlay {
                        shape.stroke(
                            LinearGradient(
                                colors: [.white.opacity(0.55),
                                         .white.opacity(0.08),
                                         .white.opacity(0.28)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                            lineWidth: 1)
                        .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.28), radius: 18, x: 0, y: 8)
            } else {
                content
                    .background(solidStyle, in: shape)
                    .overlay {
                        shape.stroke(Color.primary.opacity(0.14), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
            }
        } else {
            content
                .background(solidStyle, in: shape)
                .overlay {
                    shape.stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }

    private var solidStyle: AnyShapeStyle {
        if let tint {
            return AnyShapeStyle(tint)
        }
        if appearance.glassEnabled {
            // Pre-iOS 26 frosted fallback for Liquid Glass mode.
            return AnyShapeStyle(.ultraThinMaterial)
        }
        if appearance == .purple {
            return AnyShapeStyle(Color.gimmePurple.opacity(0.18))
        }
        return AnyShapeStyle(Color(.secondarySystemBackground))
    }
}

/// Cheap solid card for repeated rows/cells/chips. Real Liquid Glass
/// (`.glassEffect`) and frosted materials are per-element blur/refraction
/// passes: one per list row made scrolling and resume visibly lag,
/// especially with every visited tab kept alive. Glass stays on the tab
/// bar, toolbars, and the few big header cards only.
private struct GimmeCardModifier<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    @Environment(\.gimmeAppearance) private var appearance

    func body(content: Content) -> some View {
        content
            .background(fill, in: shape)
            .overlay {
                // Specular top edge: the highlight that makes a surface
                // read as glass, without a per-row blur pass.
                shape.stroke(
                    appearance.theme.map { AnyShapeStyle($0.border) } ?? AnyShapeStyle(LinearGradient(
                        colors: [.white.opacity(appearance.glassEnabled ? 0.42 : 0.14),
                                 .white.opacity(0.05),
                                 .white.opacity(appearance.glassEnabled ? 0.18 : 0.06)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing)),
                    lineWidth: 1)
                .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(appearance.glassEnabled ? 0.22 : 0.10),
                    radius: 12, x: 0, y: 6)
    }

    private var fill: AnyShapeStyle {
        if let tint {
            return AnyShapeStyle(LinearGradient(
                colors: [tint.opacity(0.92), tint.opacity(0.72)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        if let t = appearance.theme { return AnyShapeStyle(t.card) }
        if appearance == .purple {
            return AnyShapeStyle(Color.gimmePurple.opacity(0.16))
        }
        if appearance.glassEnabled {
            // Translucent: the coloured backdrop glows through, like
            // real Liquid Glass, but it is a plain gradient fill.
            return AnyShapeStyle(Color(red: 0.07, green: 0.06, blue: 0.11).opacity(0.92))
        }
        return AnyShapeStyle(Color(.secondarySystemBackground).opacity(0.72))
    }
}

extension View {
    /// Solid card surface for list rows / grid cells (no blur pass).
    func gimmeCard(cornerRadius: CGFloat = 20, tint: Color? = nil) -> some View {
        modifier(GimmeCardModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            tint: tint
        ))
    }

    /// Solid capsule for chips / small pill buttons in lists.
    func gimmeCardCapsule(tint: Color? = nil) -> some View {
        modifier(GimmeCardModifier(shape: Capsule(), tint: tint))
    }

    /// Rounded-rectangle glass surface (cards, fields).
    func gimmeGlass(cornerRadius: CGFloat = 20,
                    tint: Color? = nil,
                    interactive: Bool = false) -> some View {
        modifier(GimmeGlassModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            tint: tint,
            interactive: interactive
        ))
    }

    /// Capsule glass surface (pill buttons, floating toolbars).
    func gimmeGlassCapsule(tint: Color? = nil,
                           interactive: Bool = false) -> some View {
        modifier(GimmeGlassModifier(shape: Capsule(), tint: tint, interactive: interactive))
    }

    /// Circular glass surface (icon buttons).
    func gimmeGlassCircle(tint: Color? = nil,
                          interactive: Bool = true) -> some View {
        modifier(GimmeGlassModifier(shape: Circle(), tint: tint, interactive: interactive))
    }
}

@available(iOS 26.0, *)
private func gimmeGlassMaterial(tint: Color?, interactive: Bool) -> SwiftUI.Glass {
    var glass = SwiftUI.Glass.regular
    if let tint {
        glass = glass.tint(tint)
    }
    if interactive {
        glass = glass.interactive()
    }
    return glass
}

/// Groups nearby glass elements so they blend/morph like native Liquid
/// Glass clusters on iOS 26; a plain container otherwise.
struct GimmeGlassContainer<Content: View>: View {
    @Environment(\.gimmeAppearance) private var appearance
    @ViewBuilder var content: Content

    var body: some View {
        if appearance.glassEnabled, #available(iOS 26.0, *) {
            GlassEffectContainer {
                content
            }
        } else {
            content
        }
    }
}

/// Backdrop for glass to refract, per appearance. Liquid Glass: black to
/// dark gray with a faint purple glow at the top (not a purple wash).
/// Purple: stronger purple gradient. Light: white to light gray.
struct GimmeBackground: View {
    @Environment(\.gimmeAppearance) private var appearance
    @Environment(\.gimmeAccent) private var accent

    var body: some View {
        ZStack {
            LinearGradient(colors: baseColors, startPoint: .top, endPoint: .bottom)
            if appearance.glassEnabled || appearance == .purple {
                // Colour fields behind the glass: without something
                // colourful to refract, Liquid Glass reads as flat gray.
                RadialGradient(
                    colors: [accent.opacity(0.38), .clear],
                    center: UnitPoint(x: 0.85, y: -0.05),
                    startRadius: 0, endRadius: 460)
            }
        }
        .ignoresSafeArea()
    }

    private var baseColors: [Color] {
        switch appearance {
        case .light:
            return [Color.white, Color(red: 0.94, green: 0.95, blue: 0.98)]
        case .purple:
            return [Color(red: 0.10, green: 0.04, blue: 0.20),
                    Color(red: 0.05, green: 0.02, blue: 0.10)]
        case .dark, .minimalist:
            return [Color.black, Color.black]
        default:
            if let t = appearance.theme { return [t.background, t.backgroundSecondary] }
            return [Color.black, Color.black]
        }
    }
}

enum GimmeTabPosition: String, CaseIterable, Identifiable {
    case bottom, top, left, right
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

struct GimmeThemedProgress: View {
    let value: Double
    @Environment(\.gimmeAppearance) private var appearance
    @Environment(\.gimmeAccent) private var accent
    var body: some View {
        let v = min(1, max(0, value))
        switch appearance {
        case .terminal:
            HStack(spacing: 2) { ForEach(0..<20, id: \.self) { i in RoundedRectangle(cornerRadius: 1).fill(Double(i)/20 < v ? accent : accent.opacity(0.18)).frame(height: 8) } }
        case .lavenderHaze:
            HStack(spacing: 8) { ZStack { Circle().stroke(accent.opacity(0.2), lineWidth: 4); Circle().trim(from: 0, to: v).stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round)).rotationEffect(.degrees(-90)) }.frame(width: 26, height: 26); Text("\(Int(v*100))%").font(.caption.monospacedDigit()) }
        case .blueprint:
            VStack(spacing: 2) { bar(h: 6); HStack { ForEach([0,25,50,75,100], id: \.self) { Text("\($0)").font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary); if $0 < 100 { Spacer() } } } }
        case .paper, .tidal, .graphite, .signal:
            bar(h: 10)
        case .obsidian, .mono, .void:
            bar(h: 3)
        default:
            bar(h: 6)
        }
    }
    private func bar(h: CGFloat) -> some View {
        GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(accent.opacity(0.18)); Capsule().fill(accent).frame(width: g.size.width * min(1,max(0,value))) } }.frame(height: h)
    }
}
