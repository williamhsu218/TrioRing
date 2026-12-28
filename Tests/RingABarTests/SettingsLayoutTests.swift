import AppKit
import SwiftUI
import Testing
@testable import RingABar

/// Reads the settings window off screen through its accessibility elements. No setting is changed.
/// Run: TRIORING_RENDER_UI=1 swift test --filter SettingsLayoutTests
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TRIORING_RENDER_UI"] == "1"))
struct SettingsLayoutTests {
    @Test func theFirstPageAlreadyHasItsTitle() async throws {
        let settings = try await SettingsPage()
        defer { settings.close() }
        #expect(settings.window.title == "Menu Bar Icon")
        #expect(settings.window.titleVisibility == .visible)
        settings.store.settingsCategory = .battery
        try await settings.settle()
        #expect(settings.window.title == "Battery")
        #expect(settings.window.titleVisibility == .visible)
    }

    /// The scroll bar takes up space when the user chose to see it always, or uses a mouse.
    @Test func theCardsStayInPlaceOnAPageThatScrolls() async throws {
        let settings = try await SettingsPage()
        defer { settings.close() }
        settings.store.settingsIconLeaf = .top
        try await settings.settle()
        let scrolling = try #require(settings.element("RingABar.settings.icon.splitProgress")).frame
        settings.window.setContentSize(.init(width: SettingsView.windowSize.width, height: 1000))
        try await settings.settle()
        let whole = try #require(settings.element("RingABar.settings.icon.splitProgress")).frame
        #expect(abs(scrolling.maxX - whole.maxX) < 0.5)
    }

    @Test func theSidebarKeepsItsRowsInPlace() async throws {
        let settings = try await SettingsPage()
        defer { settings.close() }
        let table = try #require(settings.views(NSTableView.self).first)
        func rows() -> [NSRect] { (0..<table.numberOfRows).map { table.rect(ofRow: $0) } }
        let before = rows()
        #expect(before.count >= SettingsCategory.allCases.count + AppIconLeaf.allCases.count)
        for category in SettingsCategory.allCases {
            settings.store.settingsCategory = category
            try await settings.settle()
            #expect(rows() == before)
        }
        // All of them fit into the smallest window.
        #expect(try #require(before.last).maxY <= table.visibleRect.maxY)
    }
}

/// The window the app opens, without bringing it to the front.
@MainActor
private final class SettingsPage: HostedPage {
    let store = StatusStore()
    private let suite: String

    init() async throws {
        suite = try TemporaryDefaults.newSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        let preferences = Preferences(defaults: defaults)
        store.battery = .battery(.init(percent: 80, pluggedIn: true, chargeLimit: 80))
        store.settingsVisible = true
        let view = SettingsView(preferences: preferences, store: store, audio: AudioMonitor(onChange: { _ in }),
            batteryActions: BatteryActions(defaults: defaults), wifiAccess: WiFiLocationAccess(status: .denied),
            globalShortcut: GlobalShortcutController(preferences: preferences, backend: CarbonShortcutBackend(), action: {}),
            onRecordShortcut: {}, onCancelShortcut: {})
        try super.init(window: SettingsWindowCoordinator.makeWindow(NSHostingController(rootView: view), page: .icon))
        try await settle()
    }

    override func close() {
        store.settingsVisible = false
        super.close()
        TemporaryDefaults.remove(suite)
    }
}
