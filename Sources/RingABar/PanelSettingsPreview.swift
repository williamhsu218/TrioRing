import SwiftUI

/// An intentionally non-interactive preview of the panel over an app window. It shares the
/// summary's visibility/order source and the panel's glass and backing, without starting
/// device monitors or writing hardware.
struct PanelSettingsPreview: View {
    let preferences: Preferences
    private let panelShape = RoundedRectangle(cornerRadius: 11)
    private let windowShape = RoundedRectangle(cornerRadius: 8)

    var body: some View {
        summary
            .font(.caption)
            .padding(9)
            .frame(width: 232)
            .background { PanelBacking(transparency: preferences.panelTransparency).clipShape(panelShape) }
            .glassEffect(.clear, in: panelShape)
            .overlay { panelShape.strokeBorder(.primary.opacity(0.15), lineWidth: 1) }
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background { PreviewWindow() }
            .clipShape(windowShape)
            .overlay { windowShape.strokeBorder(.primary.opacity(0.09), lineWidth: 1) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Panel preview")
            .accessibilityIdentifier("RingABar.settings.panelPreview")
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if preferences.visibleSections.isEmpty {
                Text("No summary sections selected")
                    .panelSecondaryText()
            }
            ForEach(preferences.visibleSections) { section in
                HStack(spacing: 7) {
                    Label {
                        Text(LocalizedStringKey(section.title)).fontWeight(.medium)
                    } icon: {
                        Image(systemName: section.symbol)
                            .frame(width: 16)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 16)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("RingABar.settings.panelPreview.\(section.rawValue)")
            }
            Divider()
            HStack(spacing: 7) {
                Label {
                    Text("Settings…")
                } icon: {
                    Image(systemName: "gearshape")
                        .frame(width: 16)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                Image(systemName: "ellipsis").accessibilityHidden(true)
            }
            .frame(minHeight: 16)
            .panelSecondaryText()
        }
    }
}

/// What the panel usually covers: a plain window with text and a little colour.
private struct PreviewWindow: View {
    var body: some View {
        Color(nsColor: .textBackgroundColor)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(0..<3, id: \.self) { _ in line }
                    HStack(spacing: 8) {
                        ForEach([Color.orange, .blue, .green], id: \.self) { color in
                            RoundedRectangle(cornerRadius: 5).fill(color.gradient).frame(height: 26)
                        }
                    }
                    ForEach(0..<8, id: \.self) { _ in line }
                }
                .padding(10)
            }
            .accessibilityHidden(true)
    }

    private var line: some View {
        HStack(spacing: 12) {
            ForEach(0..<3, id: \.self) { _ in Text("The quick brown fox jumps over the lazy dog.") }
        }
        .font(.caption)
        .fixedSize()
    }
}
