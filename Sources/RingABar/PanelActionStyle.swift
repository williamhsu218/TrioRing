import SwiftUI

struct PanelActionStyle: ButtonStyle {
    var cornerRadius: CGFloat = 9
    var highlightBleed = EdgeInsets()

    func makeBody(configuration: Configuration) -> some View {
        HoverLabel(configuration: configuration, cornerRadius: cornerRadius, highlightBleed: highlightBleed)
    }

    private struct HoverLabel: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        let highlightBleed: EdgeInsets
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorScheme) private var colorScheme
        @State private var hovered = false

        var body: some View {
            configuration.label
                .background {
                    let active = enabled && (hovered || configuration.isPressed)
                    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    shape
                        .fill(fillColor)
                        .overlay {
                            shape.strokeBorder(borderColor, lineWidth: 0.5)
                        }
                        .padding(EdgeInsets(
                            top: -highlightBleed.top,
                            leading: -highlightBleed.leading,
                            bottom: -highlightBleed.bottom,
                            trailing: -highlightBleed.trailing
                        ))
                        .opacity(active ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .shadow(color: Color.black.opacity(configuration.isPressed ? 0.2 : 0), radius: 2, x: 0, y: 1)
                .scaleEffect(configuration.isPressed && enabled && !reduceMotion ? 0.985 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: hovered ? 0.12 : 0.18), value: hovered)
                .animation(reduceMotion ? nil : .easeOut(duration: configuration.isPressed ? 0.06 : 0.14), value: configuration.isPressed)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
                .onChange(of: configuration.isPressed) { _, pressed in
                    if pressed && enabled && !reduceMotion {
                        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                    }
                }
        }

        private var fillColor: Color {
            guard enabled else { return .clear }
            if colorScheme == .dark {
                if configuration.isPressed { return Color.white.opacity(0.18) }
                return hovered ? Color.white.opacity(0.12) : .clear
            } else {
                if configuration.isPressed { return Color.black.opacity(0.10) }
                return hovered ? Color.black.opacity(0.06) : .clear
            }
        }

        private var borderColor: Color {
            guard enabled else { return .clear }
            if colorScheme == .dark {
                if configuration.isPressed { return Color.white.opacity(0.15) }
                return hovered ? Color.white.opacity(0.12) : .clear
            } else {
                if configuration.isPressed { return Color.white.opacity(0.35) }
                return hovered ? Color.white.opacity(0.60) : .clear
            }
        }
    }
}

/// The window colour between the clear glass and the panel's content. It keeps small text readable
/// and hides the glass to the same degree, so the user chooses how much of it there is.
struct PanelBacking: View {
    let transparency: Int
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    /// At the default of 50 percent, small text stays readable over any window. White text over a
    /// bright window needs a stronger backing for that than black text over a dark one.
    static func opacity(transparency: Int, dark: Bool) -> Double {
        1 - Double(transparency) / 100 * (dark ? 0.5 : 0.8)
    }

    var body: some View {
        Color(nsColor: .windowBackgroundColor)
            .opacity(reduceTransparency ? 1 : Self.opacity(transparency: transparency, dark: colorScheme == .dark))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct PanelGlassControl<Outline: Shape>: ViewModifier {
    let outline: Outline
    let tint: Color?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content.glassEffect(.regular.tint(tint).interactive(enabled && !reduceMotion), in: outline)
    }
}

private struct PanelSecondaryText: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.foregroundStyle(Color.primary.opacity(reduceTransparency || contrast == .increased ? 1 : 0.80))
    }
}

/// Moves a colour towards black or white only as far as it needs to be read, so that it stays
/// recognisable. An accent such as yellow has to move much further than blue.
enum PanelGlassTint {
    /// The grey of the panel at the default transparency where it is hardest to read: in light
    /// mode over a black window, in dark mode over a white one. Measured on screen.
    static func backdrop(dark: Bool) -> Double { dark ? 86.0 / 255 : 166.0 / 255 }
    static let readableContrast = 4.6
    /// Symbols are larger than small text and can keep more of their colour.
    static let symbolContrast = 3.1

    static func luminance(_ red: Double, _ green: Double, _ blue: Double) -> Double {
        func linear(_ value: Double) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    static func contrast(_ first: Double, _ second: Double) -> Double {
        (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    static func readable(_ color: NSColor, dark: Bool, contrast wanted: Double = readableContrast) -> NSColor {
        guard let color = color.usingColorSpace(.sRGB) else { return color }
        let grey = backdrop(dark: dark), behind = luminance(grey, grey, grey), target = dark ? 1.0 : 0
        for step in 0...50 {
            let share = Double(step) / 50
            let mixed = [color.redComponent, color.greenComponent, color.blueComponent]
                .map { Double($0) + (target - Double($0)) * share }
            if contrast(luminance(mixed[0], mixed[1], mixed[2]), behind) >= wanted {
                return NSColor(srgbRed: mixed[0], green: mixed[1], blue: mixed[2], alpha: color.alphaComponent)
            }
        }
        return dark ? .white : .black
    }
}

extension Color {
    /// For coloured text and control symbols in the panel. The glass takes on the brightness of
    /// whatever is behind it, which a plain accent or red can match too closely to be read.
    var onPanelGlass: Color { readableOnPanelGlass(PanelGlassTint.readableContrast) }

    /// For symbols whose colour says something, such as yellow for Low Power Mode.
    var symbolOnPanelGlass: Color { readableOnPanelGlass(PanelGlassTint.symbolContrast) }

    private func readableOnPanelGlass(_ contrast: Double) -> Color {
        let base = NSColor(self)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            var readable = base
            appearance.performAsCurrentDrawingAppearance { readable = PanelGlassTint.readable(base, dark: dark, contrast: contrast) }
            return readable
        })
    }
}

extension View {
    func panelGlassControl<Outline: Shape>(in outline: Outline, tint: Color? = nil) -> some View {
        modifier(PanelGlassControl(outline: outline, tint: tint))
    }

    /// For secondary text in the panel. Text in the window behind shows through the clear glass as
    /// light grey, which the system's secondary grey matches too closely.
    func panelSecondaryText() -> some View {
        modifier(PanelSecondaryText())
    }
}
