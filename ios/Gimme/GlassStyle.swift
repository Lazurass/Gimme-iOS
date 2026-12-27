import SwiftUI

// MARK: - Appearance
//
// Neutral black/white/gray base; purple is accent-only (Download button,
// progress, selected tab, small highlights) except in Purple mode, where it
// gets stronger. Persisted with @AppStorage("gimmeAppearance") and applied
// app-wide from GimmeApp.

enum GimmeAppearance: String, CaseIterable, Identifiable {
    case liquidGlass
    case dark
    case light
    case purple

    var id: String { rawValue }

    var label: String {
        switch self {
        case .liquidGlass: return "Liquid Glass"
        case .dark: return "Dark"
        case .light: return "Light"
        case .purple: return "Purple"
        }
    }

    var colorScheme: ColorScheme {
        self == .light ? .light : .dark
    }

    /// Real/frosted glass surfaces only in Liquid Glass mode; the other
    /// modes use solid surfaces.
    var glassEnabled: Bool { self == .liquidGlass }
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


// MARK: - Game themes
// Pick a game in Settings -> Themes: its icon tile + colors take over the
// accent/glow app-wide. Tiles are code-drawn (symbol + gradient), no assets.
enum GimmeTheme: String, CaseIterable, Identifiable {
    case none, gta5, bloodborne, undertale, minecraft, cyberpunk
    case eldenRing, zelda, mario, sonic, pokemon, doom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "Gimme"
        case .gta5: return "GTA V"
        case .bloodborne: return "Bloodborne"
        case .undertale: return "Undertale"
        case .minecraft: return "Minecraft"
        case .cyberpunk: return "Cyberpunk"
        case .eldenRing: return "Elden Ring"
        case .zelda: return "Zelda"
        case .mario: return "Mario"
        case .sonic: return "Sonic"
        case .pokemon: return "Pokémon"
        case .doom: return "DOOM"
        }
    }
    var symbol: String {
        switch self {
        case .none: return "arrow.down.circle.fill"
        case .gta5: return "dollarsign.circle.fill"
        case .bloodborne: return "moon.fill"
        case .undertale: return "heart.fill"
        case .minecraft: return "cube.fill"
        case .cyberpunk: return "bolt.fill"
        case .eldenRing: return "circle.dotted.circle"
        case .zelda: return "triangle.fill"
        case .mario: return "star.fill"
        case .sonic: return "hare.fill"
        case .pokemon: return "circle.circle.fill"
        case .doom: return "flame.fill"
        }
    }
    var accent: Color? {
        switch self {
        case .none: return nil
        case .gta5: return Color(red: 0.35, green: 0.75, blue: 0.35)
        case .bloodborne: return Color(red: 0.72, green: 0.12, blue: 0.16)
        case .undertale: return Color(red: 1.0, green: 0.15, blue: 0.2)
        case .minecraft: return Color(red: 0.45, green: 0.75, blue: 0.25)
        case .cyberpunk: return Color(red: 1.0, green: 0.18, blue: 0.47)
        case .eldenRing: return Color(red: 0.83, green: 0.65, blue: 0.28)
        case .zelda: return Color(red: 0.25, green: 0.85, blue: 0.75)
        case .mario: return Color(red: 0.9, green: 0.15, blue: 0.15)
        case .sonic: return Color(red: 0.1, green: 0.4, blue: 1.0)
        case .pokemon: return Color(red: 0.92, green: 0.12, blue: 0.18)
        case .doom: return Color(red: 0.95, green: 0.35, blue: 0.05)
        }
    }
    var fontDesign: Font.Design {
        switch self {
        case .undertale, .minecraft, .cyberpunk: return .monospaced
        case .bloodborne, .eldenRing, .zelda: return .serif
        case .mario, .sonic, .pokemon: return .rounded
        default: return .default
        }
    }
    var tabRadius: CGFloat {
        switch self {
        case .undertale, .minecraft, .cyberpunk, .doom: return 6
        case .bloodborne, .eldenRing: return 12
        default: return 25
        }
    }
    var imageName: String? { self == .none ? nil : "Theme-\(rawValue)" }
    var tileColors: [Color] {
        switch self {
        case .none: return [Color(red: 0.49, green: 0.23, blue: 0.93), .black]
        case .gta5: return [Color(red: 0.1, green: 0.45, blue: 0.15), .black]
        case .bloodborne: return [Color(red: 0.35, green: 0.05, blue: 0.08), .black]
        case .undertale: return [.black, Color(red: 0.15, green: 0.15, blue: 0.15)]
        case .minecraft: return [Color(red: 0.35, green: 0.65, blue: 0.2), Color(red: 0.4, green: 0.25, blue: 0.1)]
        case .cyberpunk: return [Color(red: 0.98, green: 0.85, blue: 0.05), Color(red: 0.9, green: 0.1, blue: 0.5)]
        case .eldenRing: return [Color(red: 0.55, green: 0.42, blue: 0.15), .black]
        case .zelda: return [Color(red: 0.05, green: 0.5, blue: 0.45), Color(red: 0.83, green: 0.65, blue: 0.28)]
        case .mario: return [Color(red: 0.9, green: 0.15, blue: 0.15), Color(red: 0.1, green: 0.4, blue: 0.9)]
        case .sonic: return [Color(red: 0.1, green: 0.4, blue: 1.0), Color(red: 0.9, green: 0.15, blue: 0.15)]
        case .pokemon: return [Color(red: 1.0, green: 0.8, blue: 0.1), Color(red: 0.9, green: 0.15, blue: 0.15)]
        case .doom: return [Color(red: 0.6, green: 0.1, blue: 0.02), .black]
        }
    }
}

private struct GimmeThemeKey: EnvironmentKey {
    static let defaultValue: GimmeTheme = .none
}
extension EnvironmentValues {
    var gimmeTheme: GimmeTheme {
        get { self[GimmeThemeKey.self] }
        set { self[GimmeThemeKey.self] = newValue }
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
    static let defaultValue: GimmeAppearance = .liquidGlass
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
    @Environment(\.gimmeTheme) private var theme
    @Environment(\.gimmeAccent) private var themeAccent

    @ViewBuilder
    func body(content: Content) -> some View {
        if theme == .gta5 || theme == .cyberpunk || theme == .undertale
            || theme == .minecraft || theme == .doom {
            // Game HUD bars: flat black, square/angular, accent edge. No glass.
            content
                .background(Color.black.opacity(0.88),
                            in: RoundedRectangle(cornerRadius: theme == .gta5 ? 4 : 2))
                .overlay {
                    RoundedRectangle(cornerRadius: theme == .gta5 ? 4 : 2)
                        .stroke(theme == .undertale ? Color.white : themeAccent,
                                lineWidth: theme == .gta5 ? 1 : 1.8)
                        .allowsHitTesting(false)
                }
        } else if appearance.glassEnabled {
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
struct AngularShape: Shape {
    var cut: CGFloat = 14
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + cut, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - cut))
        p.addLine(to: CGPoint(x: rect.maxX - cut, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + cut))
        p.closeSubpath()
        return p
    }
}
private struct GimmeCardModifier<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    @Environment(\.gimmeTheme) private var theme
    @Environment(\.gimmeAccent) private var themeAccent

    @Environment(\.gimmeAppearance) private var appearance

    @ViewBuilder
    func body(content: Content) -> some View {
        if theme == .cyberpunk || theme == .doom {
            content
                .background(Color.black.opacity(0.82), in: AngularShape())
                .overlay {
                    AngularShape().stroke(themeAccent, lineWidth: 1.8)
                        .allowsHitTesting(false)
                }
                .shadow(color: themeAccent.opacity(0.4), radius: 10, y: 4)
        } else if theme == .minecraft || theme == .undertale {
            // Pixel games: hard square boxes, thick border, flat black.
            content
                .background(Color.black.opacity(0.88), in: Rectangle())
                .overlay {
                    Rectangle().stroke(theme == .undertale ? Color.white : themeAccent,
                                       lineWidth: 3)
                        .allowsHitTesting(false)
                }
        } else if theme == .bloodborne || theme == .eldenRing || theme == .zelda {
            // Souls/Zelda: dark panel, thin double ornate frame.
            content
                .background(Color.black.opacity(0.78),
                            in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(themeAccent.opacity(0.9), lineWidth: 1.2)
                        .allowsHitTesting(false)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(themeAccent.opacity(0.45), lineWidth: 0.8)
                        .padding(4)
                        .allowsHitTesting(false)
                }
                .shadow(color: themeAccent.opacity(0.3), radius: 12, y: 5)
        } else if theme == .mario || theme == .sonic || theme == .pokemon {
            // Nintendo/Sega: chunky rounded, thick bright outline.
            content
                .background(Color.black.opacity(0.55),
                            in: RoundedRectangle(cornerRadius: 28))
                .overlay {
                    RoundedRectangle(cornerRadius: 28)
                        .stroke(themeAccent, lineWidth: 3.5)
                        .allowsHitTesting(false)
                }
                .shadow(color: themeAccent.opacity(0.45), radius: 14, y: 6)
        } else if theme == .gta5 {
            // GTA: flat black panel, money-green edge.
            content
                .background(Color.black.opacity(0.82),
                            in: RoundedRectangle(cornerRadius: 4))
                .overlay {
                    // GTA pause-menu: hairline white, green only when selected.
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.white.opacity(0.22), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .leading) {
                    Rectangle().fill(themeAccent).frame(width: 4)
                        .allowsHitTesting(false)
                }
        } else {
            content
            .background(fill, in: shape)
            .overlay {
                // Specular top edge: the highlight that makes a surface
                // read as glass, without a per-row blur pass.
                shape.stroke(
                    LinearGradient(
                        colors: theme == .none ? [.white.opacity(appearance.glassEnabled ? 0.42 : 0.14),
                                 .white.opacity(0.05),
                                 .white.opacity(appearance.glassEnabled ? 0.18 : 0.06)]
                        : [themeAccent.opacity(0.85), themeAccent.opacity(0.25), themeAccent.opacity(0.55)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: theme == .none ? 1 : 1.6)
                .allowsHitTesting(false)
            }
            .shadow(color: theme == .none ? .black.opacity(appearance.glassEnabled ? 0.22 : 0.10) : themeAccent.opacity(0.35),
                    radius: 12, x: 0, y: 6)
        }
    }

    private var fill: AnyShapeStyle {
        if let tint {
            return AnyShapeStyle(LinearGradient(
                colors: [tint.opacity(0.92), tint.opacity(0.72)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        if appearance == .purple {
            return AnyShapeStyle(Color.gimmePurple.opacity(0.16))
        }
        if appearance.glassEnabled {
            // Translucent: the coloured backdrop glows through, like
            // real Liquid Glass, but it is a plain gradient fill.
            return AnyShapeStyle(LinearGradient(
                colors: [Color.white.opacity(0.14), Color.white.opacity(0.05)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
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
private func gimmeGlassMaterial(tint: Color?, interactive: Bool) -> Glass {
    var glass = Glass.regular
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
    @Environment(\.gimmeTheme) private var theme

    var body: some View {
        ZStack {
            LinearGradient(colors: baseColors, startPoint: .top, endPoint: .bottom)
            if let imageName = theme.imageName {
                GeometryReader { geo in
                    Image(imageName)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .opacity(0.30)
                        .overlay(Color.black.opacity(0.45))
                }
            }
            if theme == .cyberpunk || theme == .undertale {
                Canvas { ctx, size in
                    var y: CGFloat = 0
                    while y < size.height {
                        ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                                 with: .color(.black.opacity(0.22)))
                        y += 4
                    }
                }
                .allowsHitTesting(false)
            }
            if appearance.glassEnabled || appearance == .purple {
                // Colour fields behind the glass: without something
                // colourful to refract, Liquid Glass reads as flat gray.
                RadialGradient(
                    colors: [accent.opacity(appearance == .purple ? 0.55 : 0.42), .clear],
                    center: UnitPoint(x: 0.85, y: -0.05),
                    startRadius: 0, endRadius: 460)
                RadialGradient(
                    colors: [Color(red: 0.15, green: 0.35, blue: 1.0).opacity(0.30), .clear],
                    center: UnitPoint(x: 0.05, y: 0.45),
                    startRadius: 0, endRadius: 420)
                RadialGradient(
                    colors: [Color(red: 0.85, green: 0.25, blue: 0.95).opacity(0.22), .clear],
                    center: UnitPoint(x: 0.95, y: 1.05),
                    startRadius: 0, endRadius: 460)
            }
        }
        .ignoresSafeArea()
    }

    private var baseColors: [Color] {
        switch appearance {
        case .light:
            return [Color.white, Color(red: 0.92, green: 0.92, blue: 0.95)]
        case .purple:
            return [Color(red: 0.10, green: 0.04, blue: 0.20),
                    Color(red: 0.05, green: 0.02, blue: 0.10)]
        case .liquidGlass:
            return [Color(red: 0.05, green: 0.04, blue: 0.12),
                    Color(red: 0.02, green: 0.02, blue: 0.06)]
        case .dark:
            return [Color.black, Color(red: 0.07, green: 0.07, blue: 0.09)]
        }
    }
}
