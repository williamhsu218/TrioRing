import AppKit
import SwiftUI
import Testing
@testable import RingABar

@MainActor
struct PanelGlassTintTests {
    private static let colors: [(name: String, color: Color)] = [
        ("blue", .blue), ("purple", .purple), ("pink", .pink), ("red", .red), ("orange", .orange),
        ("yellow", .yellow), ("green", .green), ("graphite", .gray), ("accent", .accentColor)
    ]

    private func resolved(_ color: Color, dark: Bool) throws -> NSColor {
        let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
        var result: NSColor?
        appearance.performAsCurrentDrawingAppearance { result = NSColor(color).usingColorSpace(.sRGB) }
        return try #require(result)
    }

    private func luminance(_ color: NSColor) -> Double {
        PanelGlassTint.luminance(color.redComponent, color.greenComponent, color.blueComponent)
    }

    @Test(arguments: [false, true])
    func everyAccentIsReadableWhereThePanelIsHardestToRead(dark: Bool) throws {
        let grey = PanelGlassTint.backdrop(dark: dark)
        let behind = PanelGlassTint.luminance(grey, grey, grey)
        for (name, color) in Self.colors {
            let text = luminance(try resolved(color.onPanelGlass, dark: dark))
            #expect(PanelGlassTint.contrast(text, behind) >= 4.5, "\(name)")
            #expect(dark ? text > behind : text < behind, "\(name)")
        }
    }

    @Test(arguments: [false, true])
    func symbolsCanBeSeenAndKeepMoreOfTheirColourThanText(dark: Bool) throws {
        let grey = PanelGlassTint.backdrop(dark: dark)
        let behind = PanelGlassTint.luminance(grey, grey, grey)
        for (name, color) in Self.colors {
            let symbol = luminance(try resolved(color.symbolOnPanelGlass, dark: dark))
            let text = luminance(try resolved(color.onPanelGlass, dark: dark))
            #expect(PanelGlassTint.contrast(symbol, behind) >= 3, "\(name)")
            #expect(dark ? symbol <= text : symbol >= text, "\(name)")
        }
        let green = try resolved(Color.green.symbolOnPanelGlass, dark: dark)
        #expect(green.greenComponent > green.redComponent * 1.5)
    }

    @Test(arguments: [false, true])
    func coloursStayRecognisable(dark: Bool) throws {
        let blue = try resolved(Color.blue.onPanelGlass, dark: dark)
        #expect(blue.blueComponent - blue.redComponent > 0.2)
        let red = try resolved(Color.red.onPanelGlass, dark: dark)
        #expect(red.redComponent - red.blueComponent > 0.2)
        // A colour that can already be read is left alone.
        let readable = try resolved(dark ? .white : Color(red: 0.1, green: 0, blue: 0.3), dark: dark)
        let kept = PanelGlassTint.readable(readable, dark: dark)
        #expect(abs(kept.redComponent - readable.redComponent) < 0.001 && abs(kept.blueComponent - readable.blueComponent) < 0.001)
    }
}
