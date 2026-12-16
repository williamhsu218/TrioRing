import AppKit
import Testing
@testable import RingABar

/// Decisions the app controller makes about keys, the menu bar icon and VoiceOver.
@MainActor
struct AppControllerLogicTests {
    private let comma: UInt16 = 43, bracket: UInt16 = 33, escape: UInt16 = 53, letter: UInt16 = 0

    @Test func panelShortcutsNeedExactlyTheCommandKey() {
        #expect(PanelKeyCommand(keyCode: comma, characters: ",", modifiers: .command, page: .summary) == .openSettings)
        #expect(PanelKeyCommand(keyCode: comma, characters: ",", modifiers: [.command, .capsLock], page: .summary) == .openSettings)
        for modifiers in [[], .shift, [.command, .shift], [.command, .option], [.command, .control]] as [NSEvent.ModifierFlags] {
            #expect(PanelKeyCommand(keyCode: comma, characters: ",", modifiers: modifiers, page: .summary) == nil)
        }
    }

    @Test func backOnlyWorksOnADetailPage() {
        #expect(PanelKeyCommand(keyCode: bracket, characters: "[", modifiers: .command, page: .details(.audio)) == .back)
        #expect(PanelKeyCommand(keyCode: bracket, characters: "[", modifiers: .command, page: .summary) == nil)
        #expect(PanelKeyCommand(keyCode: bracket, characters: "[", modifiers: [], page: .details(.audio)) == nil)
    }

    @Test func escapeIsHandledOnEveryPageAndTypingIsNot() {
        #expect(PanelKeyCommand(keyCode: escape, characters: "\u{1b}", modifiers: [], page: .summary) == .escape)
        #expect(PanelKeyCommand(keyCode: escape, characters: "\u{1b}", modifiers: [], page: .details(.network)) == .escape)
        #expect(PanelKeyCommand(keyCode: letter, characters: "a", modifiers: [], page: .details(.network)) == nil)
        #expect(PanelKeyCommand(keyCode: letter, characters: nil, modifiers: .command, page: .summary) == nil)
    }

    @Test(arguments: [
        ("com.apple.inputmethod.SCIM.ITABC", "Pinyin – Simplified", "中"),
        ("com.apple.inputmethod.TCIM.Zhuyin", "Zhuyin – Traditional", "中"),
        ("com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese", "Hiragana", "あ"),
        ("com.apple.inputmethod.Korean.2SetKorean", "2-Set Korean", "한"),
        ("com.apple.inputmethod.VietnameseIM.VietnameseTelex", "Telex", "T"),
        ("com.apple.keylayout.ABC", "ABC", "A"),
        ("com.example.inputmethod.SCIM", "élan", "É")
    ])
    func inputSourcesHaveARecognizableMarker(id: String, name: String, marker: String) {
        #expect(InputSourceMarker.text(id: id, name: name) == marker)
    }

    @Test func anUnnamedInputSourceHasNoMarker() {
        #expect(InputSourceMarker.text(id: "com.apple.keylayout.Unknown", name: nil) == nil)
        #expect(InputSourceMarker.text(id: "com.apple.keylayout.Unknown", name: "") == nil)
    }

    @Test func voiceOverReadsEveryPartOfTheIcon() {
        let store = StatusStore()
        store.battery = .battery(.init(percent: 80, pluggedIn: false))
        store.network = .init(path: .wifi, wifiPowered: true)
        store.audio = .init(deviceID: 1, volume: 0.29, muted: false)
        let parts = [String(localized: "Battery \(80) percent"), store.battery.detail, store.network.effectivePath.title,
                     String(localized: "Volume \(29) percent")]
        #expect(store.menuBarDescription == (["TrioRing"] + parts).joined(separator: ", "))

        store.audio.muted = true
        #expect(store.menuBarDescription.hasSuffix(String(localized: "Muted")))
        store.audio = .init()
        #expect(store.menuBarDescription.hasSuffix(String(localized: "Volume unavailable")))
        store.battery = .unavailable
        #expect(store.menuBarDescription.hasPrefix("TrioRing, " + store.battery.detail + ", "))
    }
}
