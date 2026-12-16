import Foundation

/// The one character that stands for the current input source in the menu bar icon.
enum InputSourceMarker {
    static func text(id: String, name: String?) -> String? {
        // Apple's input methods have names such as "Pinyin – Simplified", whose first letter says little.
        if id.hasPrefix("com.apple.inputmethod.") {
            if id.contains("SCIM") || id.contains("TCIM") { return "中" }
            if id.contains("Japanese") { return "あ" }
            if id.contains("Korean") { return "한" }
        }
        return name?.first.map { String($0).uppercased() }
    }
}
