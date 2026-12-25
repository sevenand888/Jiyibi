import SwiftUI
import UIKit

// MARK: - Unified Liquid Glass Design System (Apple Official APIs Only)
//
// Design principles (iOS 26+ native glass with legible foreground content):
// - Bottom tab bar uses SwiftUI's native `TabView` so iOS 26 renders the authentic
//   system Liquid Glass floating capsule bar (matching v0.5.3).
// - Floating controls, buttons, pills, composers, and sliding thumbs use
//   `Glass.clear` (+ `.interactive(true)` where interactive),
//   grouped with `GlassEffectContainer` for real-time morphing & press deformation.
// - Overlay menus use `Glass.regular` to keep underlying text from competing
//   with menu labels. Each control has one system glass surface.
// - Avoid nested `.glassEffect` layers: top-level floating cards use `Glass.clear`,
//   while nested inner wells use whisper-light translucent tint fills (no `.regularMaterial`
//   or `.thinMaterial` grey slabs).
// - Standard buttons use `.buttonStyle(.glass(.clear))` / `.buttonStyle(.glassProminent)`
//   on iOS 26+ with clean `.bordered` / `.borderedProminent` fallbacks on iOS 17–25.

// MARK: - App Appearance

enum AppAppearance: String, CaseIterable, Identifiable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// MARK: - Native TabView + Inset Center "+" Layout Metrics

enum CenterPlusTabBarMetrics {
    /// Default height from safe area bottom to top edge of native `UITabBar`:
    /// - iOS 26 floating capsule on Face ID iPhone (~62pt capsule + ~21pt bottom margin - 34pt safe = 49pt)
    /// - Classic docked tab bar on iOS 17–25 / Home-button iPhone (49pt)
    /// Dynamically refined at runtime via `TabBarTopInsetPreferenceKey`.
    static let defaultBarTopAboveSafe: CGFloat = 49
    static let plusButtonSize: CGFloat = 46

    /// The system owns the tab bar shape; only the overlay aligns to its surface.
    static var nativeSurfaceHeight: CGFloat {
        if #available(iOS 26.0, *) { return 62 }
        return 49
    }

    static var menuSpacing: CGFloat {
        (nativeSurfaceHeight - plusButtonSize) / 2 + 12
    }

    /// In-tab clearances (relative to the top edge of the native `TabView` bar).
    static let toastBottomPadding: CGFloat = 30
    static let scrollClearance: CGFloat = 34
    static let composerClearance: CGFloat = 28

    /// Root-level (`ContentView`) overlay positions (relative to root bottom safe area).
    static func plusBottomPadding(barTop: CGFloat) -> CGFloat {
        barTop - (nativeSurfaceHeight + plusButtonSize) / 2
    }

    static func syncBannerBottomPadding(barTop: CGFloat) -> CGFloat {
        barTop + 28
    }
}

struct TabBarTopInsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > value { value = next }
    }
}

// MARK: - Unified Blue Palette & Luminous Ambient Canvas

enum AppGlassTheme {
    /// Shared foreground accent for navigation, controls, and selected states.
    static let centerAccent = Color("AccentColor")

    /// Shared brand tint; individual clear glass controls retain their own opacity.
    static let centerButtonTint = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x31 / 255.0, green: 0x5C / 255.0, blue: 0xC9 / 255.0, alpha: 1)
            : UIColor(red: 0x21 / 255.0, green: 0x52 / 255.0, blue: 0xC9 / 255.0, alpha: 1)
    })

    static let selectionBackground = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x22 / 255.0, green: 0x36 / 255.0, blue: 0x5D / 255.0, alpha: 1)
            : UIColor(red: 0xEA / 255.0, green: 0xF0 / 255.0, blue: 0xFF / 255.0, alpha: 1)
    })

    static let centerShadow = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x00 / 255.0, green: 0x00 / 255.0, blue: 0x00 / 255.0, alpha: 0.42)
            : UIColor(red: 0x17 / 255.0, green: 0x25 / 255.0, blue: 0x48 / 255.0, alpha: 0.14)
    })

    static let cardShadow = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x00 / 255.0, green: 0x00 / 255.0, blue: 0x00 / 255.0, alpha: 0.28)
            : UIColor(red: 0x1A / 255.0, green: 0x29 / 255.0, blue: 0x49 / 255.0, alpha: 0.06)
    })

    static let menuVoiceTint = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0xA8 / 255.0, green: 0x82 / 255.0, blue: 0x73 / 255.0, alpha: 1.0)
            : UIColor(red: 0x8A / 255.0, green: 0x65 / 255.0, blue: 0x58 / 255.0, alpha: 1.0)
    })

    static let menuChatTint = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x68 / 255.0, green: 0x88 / 255.0, blue: 0xA6 / 255.0, alpha: 1.0)
            : UIColor(red: 0x45 / 255.0, green: 0x62 / 255.0, blue: 0x7D / 255.0, alpha: 1.0)
    })

    static let menuManualTint = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x91 / 255.0, green: 0xA6 / 255.0, blue: 0xCF / 255.0, alpha: 1.0)
            : UIColor(red: 0x53 / 255.0, green: 0x6B / 255.0, blue: 0x98 / 255.0, alpha: 1.0)
    })

    static let menuAgentTint = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x88 / 255.0, green: 0x81 / 255.0, blue: 0xAC / 255.0, alpha: 1.0)
            : UIColor(red: 0x62 / 255.0, green: 0x5D / 255.0, blue: 0x82 / 255.0, alpha: 1.0)
    })

    /// Crisp luminous ambient canvas so clear Liquid Glass visibly reveals refraction
    /// and bright specular rim highlights without turning flat or muddy grey.
    static var canvasBackground: some View {
        AppGlassCanvasBackground()
    }
}

struct AppGlassCanvasBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [
                        Color(red: 0x10 / 255.0, green: 0x15 / 255.0, blue: 0x22 / 255.0),
                        Color(red: 0x17 / 255.0, green: 0x1E / 255.0, blue: 0x2D / 255.0),
                        Color(red: 0x12 / 255.0, green: 0x19 / 255.0, blue: 0x27 / 255.0)
                    ]
                    : [
                        Color(red: 0xF8 / 255.0, green: 0xFA / 255.0, blue: 0xFF / 255.0),
                        Color(red: 0xEF / 255.0, green: 0xF3 / 255.0, blue: 0xFA / 255.0),
                        Color(red: 0xF5 / 255.0, green: 0xF7 / 255.0, blue: 0xFC / 255.0)
                    ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [
                    AppGlassTheme.centerAccent.opacity(colorScheme == .dark ? 0.22 : 0.13),
                    Color.clear
                ],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 360
            )

            RadialGradient(
                colors: [
                    AppGlassTheme.menuManualTint.opacity(colorScheme == .dark ? 0.14 : 0.09),
                    Color.clear
                ],
                center: .bottomLeading,
                startRadius: 20,
                endRadius: 340
            )
        }
        .ignoresSafeArea()
    }
}

// MARK: - Subtle Edge Helper (iOS 17–25 fallback & non-glass nested wells only)

private struct GlassSubtleEdgeModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let lineWidth: CGFloat
    let tint: Color?
    let opacityMultiplier: Double
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let topColor = tint?.opacity(colorScheme == .dark ? 0.34 : 0.28)
            ?? Color.white.opacity((colorScheme == .dark ? 0.18 : 0.78) * opacityMultiplier)
        let bottomColor = tint?.opacity(colorScheme == .dark ? 0.14 : 0.10)
            ?? Color.primary.opacity((colorScheme == .dark ? 0.06 : 0.045) * opacityMultiplier)
        content.overlay {
            shape
                .strokeBorder(
                    LinearGradient(
                        colors: [topColor, bottomColor],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: lineWidth
                )
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Native Liquid Glass Control Material

enum AppGlassMaterial: Equatable {
    case clear
    case regular
}

struct AppGlassControlModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var material: AppGlassMaterial = .clear
    var tint: Color? = nil
    var tintOpacity: Double? = nil
    var interactive: Bool = false
    var withShadow: Bool = false
    var shadowRadius: CGFloat = 10
    var shadowY: CGFloat = 4
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let resolvedTint: Color? = tint.map { c in
            let alpha = tintOpacity ?? (colorScheme == .dark ? 0.16 : 0.08)
            return c.opacity(alpha)
        }

        if #available(iOS 26.0, *) {
            content
                .glassEffect(
                    makeGlass(tint: resolvedTint, interactive: interactive),
                    in: shape
                )
                .modifier(OptionalGlassShadowModifier(
                    enabled: withShadow,
                    radius: shadowRadius,
                    y: shadowY
                ))
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(material == .regular ? Material.regular : Material.ultraThin)
                        if let resolvedTint {
                            shape.fill(resolvedTint)
                        }
                    }
                }
                .modifier(GlassSubtleEdgeModifier(
                    shape: shape,
                    lineWidth: 0.75,
                    tint: tintOpacity != nil && (tintOpacity ?? 0) >= 0.45 ? tint : nil,
                    opacityMultiplier: 0.9
                ))
                .modifier(OptionalGlassShadowModifier(
                    enabled: withShadow,
                    radius: shadowRadius,
                    y: shadowY
                ))
        }
    }

    @available(iOS 26.0, *)
    private func makeGlass(tint: Color?, interactive: Bool) -> Glass {
        var g = material == .regular ? Glass.regular : Glass.clear
        if let tint { g = g.tint(tint) }
        if interactive { g = g.interactive(true) }
        return g
    }
}

private struct OptionalGlassShadowModifier: ViewModifier {
    let enabled: Bool
    let radius: CGFloat
    let y: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.shadow(color: AppGlassTheme.centerShadow, radius: radius, y: y)
        } else {
            content
        }
    }
}

// MARK: - Authentic Liquid Glass Selected Thumb (Replaces self-drawn fake lens)

struct AppGlassSelectedThumb<S: InsettableShape>: View {
    let shape: S
    var tint: Color = AppGlassTheme.centerAccent
    var isEmphasized: Bool = false
    var effectID: String? = nil
    var namespace: Namespace.ID? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tintAlpha = colorScheme == .dark
            ? (isEmphasized ? 0.30 : 0.22)
            : (isEmphasized ? 0.16 : 0.10)

        if #available(iOS 26.0, *) {
            let base = Color.clear
                .glassEffect(
                    Glass.clear.tint(tint.opacity(tintAlpha)).interactive(true),
                    in: shape
                )
            if let effectID, let namespace {
                base
                    .glassEffectID(effectID, in: namespace)
                    .allowsHitTesting(false)
            } else {
                base
                    .allowsHitTesting(false)
            }
        } else {
            shape
                .fill(.ultraThinMaterial)
                .overlay {
                    shape.fill(tint.opacity(tintAlpha))
                }
                .modifier(GlassSubtleEdgeModifier(
                    shape: shape,
                    lineWidth: 0.7,
                    tint: tint,
                    opacityMultiplier: 0.85
                ))
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Top-Level Clear Liquid Glass Card (NO .regularMaterial grey fog)

struct AppGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 20
    var padding: CGFloat? = 16
    var tint: Color? = nil
    var borderTint: Color? = nil
    var borderWidth: CGFloat = 0.7
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            content
                .padding(padding ?? 0)
                .glassEffect(
                    makeCardGlass(tint: tint, borderTint: borderTint),
                    in: shape
                )
                .overlay {
                    if let borderTint {
                        shape
                            .strokeBorder(
                                borderTint.opacity(colorScheme == .dark ? 0.34 : 0.26),
                                lineWidth: borderWidth
                            )
                            .allowsHitTesting(false)
                    }
                }
                .shadow(color: AppGlassTheme.cardShadow, radius: 8, y: 3)
        } else {
            content
                .padding(padding ?? 0)
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        if let tint {
                            shape.fill(tint.opacity(colorScheme == .dark ? 0.12 : 0.06))
                        }
                    }
                }
                .modifier(GlassSubtleEdgeModifier(
                    shape: shape,
                    lineWidth: borderWidth,
                    tint: borderTint,
                    opacityMultiplier: 0.85
                ))
                .shadow(color: AppGlassTheme.cardShadow, radius: 8, y: 3)
        }
    }

    @available(iOS 26.0, *)
    private func makeCardGlass(tint: Color?, borderTint: Color?) -> Glass {
        let baseTint = tint ?? borderTint
        if let baseTint, tint != nil {
            return Glass.clear.tint(baseTint.opacity(colorScheme == .dark ? 0.12 : 0.06))
        }
        return Glass.clear
    }
}

// MARK: - Lightweight Nested Inner Well (Prevents nested double-glass & grey material slabs)

struct AppGlassSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = 14
    var tint: Color? = nil
    var borderTint: Color? = nil
    var borderWidth: CGFloat = 0.55
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(
                        colorScheme == .dark
                            ? Color.white.opacity(0.055)
                            : Color.white.opacity(0.46)
                    )
                    if let tint {
                        shape.fill(tint.opacity(colorScheme == .dark ? 0.14 : 0.08))
                    }
                }
            }
            .modifier(GlassSubtleEdgeModifier(
                shape: shape,
                lineWidth: borderWidth,
                tint: borderTint,
                opacityMultiplier: 0.80
            ))
    }
}

// MARK: - Luminous Translucent List Row Background (NO .regularMaterial grey fog)

private struct AppGlassRowBackgroundView: View {
    var tint: Color? = nil
    var opacity: Double = 0.10
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(
                colorScheme == .dark
                    ? Color.white.opacity(0.055)
                    : Color.white.opacity(0.62)
            )
            .overlay {
                if let tint {
                    tint.opacity(opacity)
                }
            }
    }
}

// MARK: - GlassEffectContainer Compatibility Helpers

struct AppGlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 10, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

struct AppGlassMenuGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 10, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                VStack(spacing: spacing) {
                    content()
                }
            }
        } else {
            VStack(spacing: spacing) {
                content()
            }
        }
    }
}

// MARK: - Recessed Track Fill for Glass Sliders / Segment Bars (keeps thumb as sole glass lens)

struct AppGlassTrackWell: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Capsule()
            .fill(
                colorScheme == .dark
                    ? Color.white.opacity(0.07)
                    : Color.black.opacity(0.04)
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        colorScheme == .dark
                            ? Color.white.opacity(0.12)
                            : Color.black.opacity(0.05),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            }
            .allowsHitTesting(false)
    }
}

// MARK: - Convenience View Extensions

extension View {
    /// Native glass for controls; regular material keeps overlay menu labels legible.
    func appGlassControl<S: InsettableShape>(
        in shape: S,
        material: AppGlassMaterial = .clear,
        tint: Color? = nil,
        tintOpacity: Double? = nil,
        interactive: Bool = false,
        withShadow: Bool = false,
        shadowRadius: CGFloat = 10,
        shadowY: CGFloat = 4
    ) -> some View {
        modifier(AppGlassControlModifier(
            shape: shape,
            material: material,
            tint: tint,
            tintOpacity: tintOpacity,
            interactive: interactive,
            withShadow: withShadow,
            shadowRadius: shadowRadius,
            shadowY: shadowY
        ))
    }

    /// Regular glass keeps floating feedback legible over scrolling text.
    func appGlassToast(tint: Color) -> some View {
        self
            .foregroundStyle(.white)
            .appGlassControl(
                in: Capsule(),
                material: .regular,
                tint: tint,
                tintOpacity: 0.80,
                interactive: false,
                withShadow: true,
                shadowRadius: 10,
                shadowY: 4
            )
    }

    /// Top-level clear Liquid Glass content card.
    func appGlassCard(
        cornerRadius: CGFloat = 20,
        padding: CGFloat? = 16,
        tint: Color? = nil,
        borderTint: Color? = nil,
        borderWidth: CGFloat = 0.7
    ) -> some View {
        modifier(AppGlassCardModifier(
            cornerRadius: cornerRadius,
            padding: padding,
            tint: tint,
            borderTint: borderTint,
            borderWidth: borderWidth
        ))
    }

    /// Lightweight nested inner surface (no double-glass, no grey material fog).
    func appGlassSurface(
        cornerRadius: CGFloat = 14,
        tint: Color? = nil,
        borderTint: Color? = nil,
        borderWidth: CGFloat = 0.55
    ) -> some View {
        modifier(AppGlassSurfaceModifier(
            cornerRadius: cornerRadius,
            tint: tint,
            borderTint: borderTint,
            borderWidth: borderWidth
        ))
    }

    /// Assigns a Liquid Glass morphing identity inside a `GlassEffectContainer` (iOS 26+).
    @ViewBuilder
    func appGlassID<ID: Hashable & Sendable>(_ id: ID?, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }

    /// Assigns a Liquid Glass morphing identity when both id and namespace are provided (iOS 26+).
    @ViewBuilder
    func appGlassOptionalID<ID: Hashable & Sendable>(_ id: ID?, in namespace: Namespace.ID?) -> some View {
        if #available(iOS 26.0, *), let id, let namespace {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }

    /// Applies Apple's matched-geometry Liquid Glass transition inside a `GlassEffectContainer` (iOS 26+).
    @ViewBuilder
    func appGlassMatchedTransition() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffectTransition(.matchedGeometry)
        } else {
            self.transition(.scale(scale: 0.88, anchor: .bottom).combined(with: .opacity))
        }
    }

    /// Native clear Liquid Glass button style with built-in interactive press deformation (iOS 26+).
    @ViewBuilder
    func appGlassButton(shape: ButtonBorderShape = .capsule) -> some View {
        if #available(iOS 26.0, *) {
            self
                .buttonStyle(.glass(.clear))
                .buttonBorderShape(shape)
        } else {
            self
                .buttonStyle(.bordered)
                .buttonBorderShape(shape)
        }
    }

    /// Native prominent tinted Liquid Glass button style with built-in press deformation (iOS 26+).
    @ViewBuilder
    func appGlassProminentButton(
        tint: Color = AppGlassTheme.centerAccent,
        shape: ButtonBorderShape = .capsule
    ) -> some View {
        if #available(iOS 26.0, *) {
            self
                .buttonStyle(.glassProminent)
                .tint(tint)
                .buttonBorderShape(shape)
        } else {
            self
                .buttonStyle(.borderedProminent)
                .tint(tint)
                .buttonBorderShape(shape)
        }
    }

    /// Keeps native iOS 26 `TabView` capsule bar full-width so the inset center "+" aligns cleanly.
    @ViewBuilder
    func appGlassTabBarBehavior() -> some View {
        if #available(iOS 26.0, *) {
            self.tabBarMinimizeBehavior(.never)
        } else {
            self
        }
    }

    /// Reports the runtime bottom safe area inset inside a `TabView` tab (for exact "+" alignment).
    func reportTabBarInset() -> some View {
        self.background {
            GeometryReader { geo in
                Color.clear
                    .preference(key: TabBarTopInsetPreferenceKey.self, value: geo.safeAreaInsets.bottom)
            }
        }
    }

    /// Applies the crisp luminous ambient backdrop behind a `List`, `Form`, or `ScrollView`.
    func appGlassListCanvas() -> some View {
        self
            .scrollContentBackground(.hidden)
            .background { AppGlassTheme.canvasBackground }
    }

    /// Airy luminous row background for `List` / `Form` rows (zero grey `.regularMaterial` fog).
    func appGlassRowBackground(tint: Color? = nil, opacity: Double = 0.10) -> some View {
        self.listRowBackground(AppGlassRowBackgroundView(tint: tint, opacity: opacity))
    }

    /// Preserves existing scroll clearance above the native `TabView`.
    func floatingTabBarScrollClearance() -> some View {
        self.contentMargins(.bottom, CenterPlusTabBarMetrics.scrollClearance, for: .scrollContent)
    }
}
