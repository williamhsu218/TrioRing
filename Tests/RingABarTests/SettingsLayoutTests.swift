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

    /// The line below the title was missing while a page opened and appeared a moment later.
    @Test func noLineAppearsBelowTheTitle() async throws {
        let settings = try await SettingsPage()
        defer { settings.close() }
        #expect(try settings.shades(from: 20, to: 35).count == 1)
        for category in SettingsCategory.allCases where category != .icon {
            settings.store.settingsCategory = category
            try await settings.settle()
            try await settings.settle()
            #expect(try settings.shades(from: 20, to: 35).count == 1, "\(category)")
        }
    }

    @Test func aScrolledPageEndsBelowTheTitle() async throws {
        let settings = try await SettingsPage()
        defer { settings.close() }
        settings.store.settingsCategory = .panel
        settings.window.setContentSize(.init(width: SettingsView.windowSize.width, height: 300))
        try await settings.settle()
        let scroll = try #require(settings.views(NSScrollView.self).max { $0.frame.width < $1.frame.width })
        scroll.contentView.scroll(to: .init(x: 0, y: 40))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settings.settle()
        try #require(scroll.contentView.bounds.minY == 40)
        #expect(try settings.shades(from: 4, to: 31).count == 1)
        #expect(try settings.shades(from: 33, to: 60).count > 1)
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

    /// Like the sections of the status panel, which can be hidden and moved as well.
    @Test func theAudioDevicesHaveSwitchesInOneColumn() async throws {
        let suite = try TemporaryDefaults.newSuite()
        defer { TemporaryDefaults.remove(suite) }
        let outputs = (1...3).map { AudioRoute(id: UInt32($0), uid: "fixture.\($0)", name: String(repeating: "Output ", count: $0 * $0), symbol: "hifispeaker") }
        let routes = AudioRoutes(outputs: outputs, inputs: [], outputID: 2, inputID: nil, inputGain: nil, inputMute: nil, airPodsOutput: nil)
        let pane = AudioSettingsPane(preferences: Preferences(defaults: try #require(UserDefaults(suiteName: suite))),
                                     monitor: AudioMonitor(onChange: { _ in }), isVisible: false, routes: routes)
        let page = HostedPage(pane, size: .init(width: 411, height: 520))
        defer { page.close() }
        try await page.settle()
        let toggles = outputs.compactMap { page.element("RingABar.settings.audio.visible.output.\($0.id)") }
        try #require(toggles.count == 3)
        let switches = page.views(NSSwitch.self).map(page.frame(of:))
        #expect(toggles.allSatisfy { toggle in switches.contains { $0.intersects(toggle.frame) } })
        #expect(Set(toggles.map { $0.frame.minX }).count == 1)
        let steps = zip(toggles, toggles.dropFirst()).map { abs($0.frame.midY - $1.frame.midY) }
        #expect(steps[0] == steps[1])
    }

    /// White cards on a white page could be told apart by a faint outline only.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func theCardsStandOutFromThePage(look: NSAppearance.Name) throws {
        let page = HostedPage(SettingsCard { Color.clear.frame(height: 60) }.padding(20)
            .frame(width: 200, height: 100).background(.background), size: .init(width: 200, height: 100))
        page.window.appearance = NSAppearance(named: look)
        defer { page.close() }
        page.hosting.layoutSubtreeIfNeeded()
        let bitmap = try #require(page.hosting.bitmapImageRepForCachingDisplay(in: page.hosting.bounds))
        page.hosting.cacheDisplay(in: page.hosting.bounds, to: bitmap)
        let card = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        let paper = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 20, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        // The system's own grouped forms differ by 7 or 8 of 255 levels.
        let levels = abs(card.redComponent - paper.redComponent) * 255
        #expect((6...10).contains(levels))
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

    /// The colours in a strip right of the title, between two distances from the top of the window.
    func shades(from top: CGFloat, to bottom: CGFloat) throws -> Set<Int> {
        let frame = try #require(hosting.superview)
        let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / frame.bounds.height
        return Set(try (Int(top * scale)..<Int(bottom * scale)).map { y in
            let colour = try #require(bitmap.colorAt(x: Int(430 * scale), y: y)?.usingColorSpace(.sRGB))
            return Int((colour.redComponent * 255).rounded())
        })
    }

    override func close() {
        store.settingsVisible = false
        super.close()
        TemporaryDefaults.remove(suite)
    }
}
