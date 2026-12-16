import AppKit

/// Keys the open panel handles itself, before SwiftUI sees them.
enum PanelKeyCommand: Equatable {
    case openSettings, back, escape

    init?(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags, page: PanelPage) {
        if modifiers.intersection([.command, .shift, .option, .control]) == .command {
            if characters == "," { self = .openSettings; return }
            if characters == "[", page != .summary { self = .back; return }
        }
        guard keyCode == 53 else { return nil }
        self = .escape
    }
}
