import AppKit
import os
import PowerUIBridge
import ServiceManagement
import SwiftUI
import Testing
@testable import RingABar

/// Reads the real detail pages through their accessibility elements in a window off screen.
/// Nothing scans, joins or writes to a device.
/// Run: TRIORING_RENDER_UI=1 swift test --filter PanelDetailLayoutTests
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TRIORING_RENDER_UI"] == "1"))
struct PanelDetailLayoutTests {
    // MARK: Wi-Fi

    @Test func aJoinFromTheListShowsItsProgressOnlyInThatRow() async throws {
        let page = try await WiFiPage()
        defer { page.close() }
        page.scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
        page.scroll.reflectScrolledClipView(page.scroll.contentView)
        try await page.settle()
        let offset = page.scroll.contentView.bounds.minY
        #expect(offset > 100)

        try page.press("RingABar.network.nearby", label: "Network 12")
        await page.joiner.waitUntilStarted()
        try await page.settle()

        #expect(page.element("RingABar.network.connecting") == nil)
        let spinner = try #require(page.spinners.first)
        #expect(page.spinners.count == 1)
        let row = try #require(page.element("RingABar.network.nearby", label: "Network 12"))
        #expect(abs(page.frame(of: spinner).midY - row.frame.midY) < 2)
        #expect(abs(page.scroll.contentView.bounds.minY - offset) < 1, "The clicked row must stay in place")

        await page.joiner.finish(error: .passwordRequired)
        try await page.settle()
        #expect(page.spinners.isEmpty)
        #expect(page.scroll.contentView.bounds.minY < 1, "The password card is at the top")
        #expect(page.controller.phase == .passwordRequired(page.row(12), nil))
        #expect(page.views(NSSecureTextField.self).count == 1)
    }

    @Test func aJoinFromThePasswordCardShowsItsProgressOnlyInTheCard() async throws {
        let page = try await WiFiPage()
        defer { page.close() }
        page.controller.requestPassword(for: page.row(12))
        try await page.settle()
        let field = try #require(page.views(NSSecureTextField.self).first)
        page.window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("fixture", replacementRange: editor.selectedRange())
        try await page.settle()
        try page.press("RingABar.network.passwordPrompt", label: "Join")
        await page.joiner.waitUntilStarted()
        #expect(page.controller.phase == .connecting(page.row(12)))
        try await page.settle()

        let card = try #require(page.element("RingABar.network.connecting"))
        let spinner = try #require(page.spinners.first)
        #expect(page.spinners.count == 1)
        #expect(abs(page.frame(of: spinner).midY - card.frame.midY) < 2)
        await page.joiner.finish(error: .timedOut)
        try await page.settle()
    }

    @Test func theWiFiSwitchSitsInTheHeaderAndAtTheEdgeOfTheEthernetPage() async throws {
        let wifi = try await WiFiPage()
        let header = try #require(wifi.element("RingABar.management.back")).frame
        let inHeader = try #require(wifi.element("RingABar.network.wifiPower")).frame
        let settings = try #require(wifi.element("RingABar.network.appSettingsShortcut")).frame
        #expect(abs(inHeader.midY - header.midY) < 2)
        #expect(inHeader.maxX <= settings.minX)
        #expect(inHeader.width < 60)
        wifi.close()

        let ethernet = try await WiFiPage(path: .ethernet)
        defer { ethernet.close() }
        let control = try #require(ethernet.views(NSSwitch.self).first)
        #expect(abs(ethernet.frame(of: control).maxX - (ethernet.window.frame.maxX - 14)) < 2)
    }

    // MARK: Audio

    /// With more than five devices the list scrolls, and the AirPods can be far down.
    @Test(arguments: [4, 9]) func theListeningModesFollowTheAirPods(devices: Int) async throws {
        let page = try await OutputPage(devices: devices, airPodsAt: devices - 2)
        defer { page.close() }
        let airPods = try #require(page.element("RingABar.audio.output.\(devices - 2)")).frame
        let modes = try #require(page.element("RingABar.audio.airpods.mode.\(AirPodsListeningMode.adaptive.rawValue)")).frame
        #expect(abs(airPods.minY - modes.maxY) < 8, "The modes must be directly below the AirPods")
        #expect(page.visibleListFrame.insetBy(dx: 0, dy: -1).contains(airPods))
        #expect(page.visibleListFrame.insetBy(dx: 0, dy: -1).contains(modes))
    }

    @Test func theOutputPageLeavesRoomForTheVolumeLevel() async throws {
        let page = try await StatusPage { store in
            store.audio = .init(deviceID: 1, deviceName: "Fixture", volume: 0.63, muted: false, canSetVolume: true, canMute: true)
            store.navigate(to: .details(.audio))
        }
        defer { page.close() }
        let slider = try #require(page.element("RingABar.volume")).frame
        let trailing = page.window.frame.maxX - 14 - slider.maxX
        #expect(trailing >= 38, "The level needs 32 points and its distance from the slider")
    }

    /// A wider number would shorten the slider while it is dragged.
    @Test func theVolumeLevelIsAsWideFor100PercentAsForLess() {
        #expect(NSHostingView(rootView: AudioLevelText(level: 1)).fittingSize.width == AudioLevelText.width)
        #expect(NSHostingView(rootView: AudioLevelText(level: 0.05)).fittingSize.width == AudioLevelText.width)
    }

    @Test(arguments: AudioDirection.allCases) func muteIsRedForTheOutputAndTheMicrophone(direction: AudioDirection) async throws {
        let page: HostedPage = if direction == .input {
            try await OutputPage(devices: 1, airPodsAt: 0, direction: .input, muted: true)
        } else {
            try await StatusPage { store in
                store.audio = .init(deviceID: 1, deviceName: "Fixture", volume: 0.63, muted: true, canSetVolume: true, canMute: true)
                store.navigate(to: .details(.audio))
            }
        }
        defer { page.close() }
        let bitmap = try #require(page.hosting.bitmapImageRepForCachingDisplay(in: page.hosting.bounds))
        page.hosting.cacheDisplay(in: page.hosting.bounds, to: bitmap)
        var red = 0, blue = 0
        // Below the direction control, where the symbol is the first thing in its row.
        for y in Int(Double(bitmap.pixelsHigh) * 92 / 420)..<Int(Double(bitmap.pixelsHigh) * 124 / 420) {
            for x in 0..<Int(Double(bitmap.pixelsWide) * 0.13) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
                if color.redComponent > color.blueComponent * 1.4, color.redComponent > color.greenComponent * 1.6 { red += 1 }
                if color.blueComponent > color.redComponent * 1.4 { blue += 1 }
            }
        }
        #expect(red > 20)
        #expect(blue == 0)
    }

    // MARK: Colours

    enum Signal: CaseIterable { case vpn, charging, lowPower, critical }

    /// The darkest pixels of each coloured symbol, on the light background they are hardest to see on.
    @Test(arguments: Signal.allCases) func colouredSymbolsCanBeSeenInLightMode(signal: Signal) async throws {
        let page = try await StatusPage { store in
            store.battery = .battery(.init(percent: signal == .critical ? 5 : 60, pluggedIn: signal == .charging,
                                           charging: signal == .charging, lowPower: signal == .lowPower))
            if signal == .vpn { store.vpn = .init(tunnel: true, services: ["Fixture"]) }
        }
        defer { page.close() }
        let bitmap = try #require(page.hosting.bitmapImageRepForCachingDisplay(in: page.hosting.bounds))
        page.hosting.cacheDisplay(in: page.hosting.bounds, to: bitmap)
        var best = 0.0
        for y in 0..<bitmap.pixelsHigh {
            // The symbols are in the first column.
            for x in 0..<Int(Double(bitmap.pixelsWide) * 0.13) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let (red, green, blue) = (color.redComponent, color.greenComponent, color.blueComponent)
                let matches = switch signal {
                case .vpn, .charging: green > red * 1.3 && green > blue * 1.2
                case .lowPower: red > blue * 1.6 && green > blue * 1.4
                case .critical: red > green * 1.6 && red > blue * 1.4
                }
                guard matches else { continue }
                best = max(best, PanelGlassTint.contrast(PanelGlassTint.luminance(red, green, blue), PanelGlassTint.luminance(0.96, 0.96, 0.96)))
            }
        }
        #expect(best >= 3)
    }

    // MARK: Connection details

    @Test func theConnectionValuesEndInOneLineBesideTheCopySymbols() async throws {
        let page = try await WiFiPage(detailsExpanded: true)
        defer { page.close() }
        for _ in 0..<10 where page.element("RingABar.network.interface") == nil { try await page.settle() }
        let copied = try #require(page.element("RingABar.network.interface")).frame
        let plain = try #require(page.elements.first { $0.label == "-50 dBm" || $0.value == "-50 dBm" }).frame
        // The symbol and its distance from the value.
        #expect(abs(copied.maxX - 17 - plain.maxX) < 0.75)
        #expect(abs(copied.height - plain.height) < 0.25)
    }

    // MARK: Charging

    /// Where the text of a row begins, after its symbol.
    private func textStart<Row: View>(_ row: Row) throws -> CGFloat {
        let size = CGSize(width: 300, height: 34)
        let page = HostedPage(row.frame(width: size.width, height: size.height, alignment: .leading)
            .background(.white).environment(\.colorScheme, .light), size: size)
        page.window.appearance = NSAppearance(named: .aqua)
        defer { page.close() }
        page.hosting.layoutSubtreeIfNeeded()
        let bitmap = try #require(page.hosting.bitmapImageRepForCachingDisplay(in: page.hosting.bounds))
        page.hosting.cacheDisplay(in: page.hosting.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / size.width
        var lastDark: Int?
        for x in 0..<bitmap.pixelsWide {
            let dark = (0..<bitmap.pixelsHigh).contains { y in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.redComponent + color.greenComponent + color.blueComponent < 1.5
            }
            guard dark else { continue }
            if let lastDark, CGFloat(x - lastDark) > 4 * scale { return CGFloat(x) / scale }
            lastDark = x
        }
        Issue.record("No text after the symbol")
        return 0
    }

    @Test(arguments: [false, true]) func theChargingRowsLineUp(inSettings: Bool) throws {
        try withChargingActions { actions, reading in
            let calibration = try textStart(BatteryCalibrationRow(status: .inactive, inSettings: inSettings))
            let limit = try textStart(ChargeLimitControls(actions: actions, reading: reading, inSettings: inSettings))
            let button = try textStart(FullChargeRow(actions: actions, reading: reading, inSettings: inSettings, onSystemSettings: {}))
            // Letters begin up to a point after their frame.
            let expected: ClosedRange<CGFloat> = inSettings ? 38...39.5 : 34...35.5
            #expect(expected.contains(calibration))
            #expect(expected.contains(limit))
            #expect(expected.contains(button))
        }
    }

    @Test func theChargeButtonInTheSummaryLinesUpWithTheRowAbove() throws {
        try withChargingActions { actions, reading in
            let start = try textStart(FullChargeRow(actions: actions, reading: reading, compact: true, onSystemSettings: {}))
            // The symbol's 24 points and the distance of 10 from it.
            #expect((34...35.5).contains(start))
        }
    }

    private func withChargingActions(_ body: (BatteryActions, BatteryReading) throws -> Void) throws {
        let suite = try TemporaryDefaults.newSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { TemporaryDefaults.remove(suite) }
        let actions = BatteryActions(defaults: defaults, isExternalChargeManagerRunning: { false })
        actions.apply(.init(charge: TRChargeState(valid: true, mode: 1, limit: 80, canResume: false, allowedLimits: 1 | 1 << 20),
                            systemCalibration: .inactive, storedLimit: 80))
        try body(actions, .init(percent: 80, pluggedIn: true, chargeLimit: 80))
    }

    // MARK: Battery settings

    @Test func theChargeButtonKeepsItsDistanceFromTheEndOfTheCard() async throws {
        let suite = try TemporaryDefaults.newSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { TemporaryDefaults.remove(suite) }
        let store = StatusStore()
        store.battery = .battery(.init(percent: 80, pluggedIn: true, chargeLimit: 80))
        let page = HostedPage(BatterySettingsPane(preferences: Preferences(defaults: defaults), store: store,
                                                  actions: BatteryActions(defaults: defaults))
            .frame(width: 500), size: .init(width: 500, height: 800))
        defer { page.close() }
        try await page.settle()
        let button = try #require(page.element("RingABar.battery.chargeAction")).frame
        let nextCard = try #require(page.elements.first { $0.label == "Power Modes" }).frame
        // 18 points lie between the cards.
        #expect(button.minY - nextCard.maxY >= 18 + 10)
    }
}

/// A view in a window off screen, with its accessibility elements.
@MainActor
class HostedPage {
    let window: NSWindow
    let hosting: NSView

    init(window: NSWindow) throws {
        _ = NSApplication.shared
        self.window = window
        hosting = try #require(window.contentView)
        window.setFrameOrigin(.init(x: -20000, y: -20000))
        window.orderFront(nil)
        Self.readsAccessibility(true)
    }

    init<Content: View>(_ content: Content, size: CGSize) {
        _ = NSApplication.shared
        hosting = NSHostingView(rootView: content.environment(\.locale, Locale(identifier: "en")))
        window = NSWindow(contentRect: NSRect(origin: .init(x: -20000, y: -20000), size: size),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFront(nil)
        Self.readsAccessibility(true)
    }

    /// SwiftUI builds the elements only for a process that is being read.
    private static func readsAccessibility(_ enabled: Bool) {
        NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                      with: NSNumber(value: enabled), with: "AXEnhancedUserInterface")
    }

    func close() {
        Self.readsAccessibility(false)
        window.orderOut(nil)
        window.contentView = nil
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(450))
        hosting.layoutSubtreeIfNeeded()
    }

    struct Element {
        let object: AnyObject
        var identifier: String { object.accessibilityIdentifier?() ?? "" }
        var label: String { object.accessibilityLabel?() ?? "" }
        var value: String { (object as? NSObject)?.value(forKey: "accessibilityValue") as? String ?? "" }
        var frame: NSRect { object.accessibilityFrame?() ?? .null }
    }

    var elements: [Element] {
        func below(_ object: AnyObject) -> [Element] {
            (object.accessibilityChildren?() ?? []).flatMap { child in
                [Element(object: child as AnyObject)] + below(child as AnyObject)
            }
        }
        return below(hosting)
    }

    func element(_ identifier: String, label: String? = nil) -> Element? {
        elements.first { $0.identifier == identifier && (label == nil || $0.label == label) }
    }

    func press(_ identifier: String, label: String? = nil) throws {
        let target = try #require(element(identifier, label: label))
        #expect(target.object.accessibilityPerformPress?() == true)
    }

    func views<V: NSView>(_ type: V.Type) -> [V] {
        func below(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + below($0) } }
        return below(hosting).compactMap { $0 as? V }.filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    /// In screen coordinates, like the accessibility frames.
    func frame(of view: NSView) -> NSRect { window.convertToScreen(view.convert(view.bounds, to: nil)) }
    var spinners: [NSProgressIndicator] { views(NSProgressIndicator.self) }
}

@MainActor
private final class WiFiPage: HostedPage {
    let joiner = GatedWiFiJoiner()
    let controller: WiFiConnectionController
    private let suite: String

    init(path: NetworkPath = .wifi, detailsExpanded: Bool = false) async throws {
        suite = try TemporaryDefaults.newSuite()
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: suite)))
        controller = WiFiConnectionController(joiner: joiner)
        let store = StatusStore(wifiConnection: controller)
        store.network = .init(path: path, signalDBm: -50, wifiPowered: true, wifiName: "Network 0")
        store.connectionDetailsExpanded = detailsExpanded
        let access = WiFiLocationAccess(status: .authorizedAlways)
        let cache = NetworkPageCache()
        cache.prepare(identity: NetworkPageIdentity(status: store.network, locationAllowed: true))
        cache.nearby = NearbyWiFi(current: Self.row(0), known: [], other: (1...24).map(Self.row))
        // Recent enough that the page does not scan.
        cache.scannedAt = .now
        super.init(Fixture(store: store, preferences: preferences, access: access, cache: cache),
                   size: .init(width: AnchoredPanel.width, height: 420))
        try await settle()
    }

    override func close() {
        super.close()
        TemporaryDefaults.remove(suite)
    }

    static func row(_ index: Int) -> NearbyWiFi.Row { .init(name: "Network \(index)", signal: -50, security: .wpa2Personal) }
    func row(_ index: Int) -> NearbyWiFi.Row { Self.row(index) }
    var scroll: NSScrollView { views(NSScrollView.self)[0] }

    private struct Fixture: View {
        let store: StatusStore
        let preferences: Preferences
        let access: WiFiLocationAccess
        let cache: NetworkPageCache
        @FocusState private var focus: PanelNavigationFocus?

        var body: some View {
            NetworkPage(store: store, preferences: preferences, monitor: NetworkMonitor(onChange: { _ in }), access: access,
                        height: PanelHeightReporter(layout: store.panelLayout, presentation: 0, ready: true,
                                                    onHeight: { _, _, _, _ in }),
                        navigationFocus: $focus, onBack: {}, onOpenSettings: { _ in }, onOpenAppSettings: {},
                        onTogglePower: {}, cache: cache)
        }
    }
}

@MainActor
private final class StatusPage: HostedPage {
    private let suite: String

    init(prepare: (StatusStore) -> Void) async throws {
        suite = try TemporaryDefaults.newSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = StatusStore()
        prepare(store)
        let panel = StatusPanel(store: store, preferences: Preferences(defaults: defaults),
            network: NetworkMonitor(onChange: { _ in }), audio: AudioMonitor(onChange: { _ in }),
            batteryActions: BatteryActions(defaults: defaults), wifiAccess: WiFiLocationAccess(status: .denied),
            onVolume: { _, _ in }, onMute: { _, _ in }, onClose: {}, onSettings: {}, onBatterySettings: {},
            onNetworkSettings: {}, onAudioSettings: {}, onAbout: {}, onHeight: { _, _, _, _ in }, onQuit: {},
            onSystemSettings: { _ in })
        super.init(panel.frame(width: AnchoredPanel.width, height: 420).background(Color(white: 0.96))
            .environment(\.colorScheme, .light), size: .init(width: AnchoredPanel.width, height: 420))
        window.appearance = NSAppearance(named: .aqua)
        try await settle()
    }

    override func close() {
        super.close()
        TemporaryDefaults.remove(suite)
    }
}

@MainActor
private final class OutputPage: HostedPage {
    private let suite: String

    init(devices: Int, airPodsAt index: Int, direction: AudioDirection = .output, muted: Bool = false) async throws {
        suite = try TemporaryDefaults.newSuite()
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: suite)))
        let outputs = (0..<devices).map { AudioRoute(id: UInt32($0), uid: "fixture.\($0)", name: "Output \($0)", symbol: "display") }
        let airPods = AirPodsOutput(deviceID: UInt32(index), uid: "fixture.\(index)", currentMode: .transparency,
                                    supportedModes: [.noiseCancellation, .transparency, .adaptive])
        let microphone = AudioRoute(id: 100, uid: "fixture.input", name: "Input", symbol: "mic")
        let routes = AudioRoutes(outputs: outputs, inputs: [microphone], outputID: UInt32(index), inputID: microphone.id,
                                 inputGain: .init(deviceID: microphone.id, uid: microphone.uid, value: 0.6, canSet: true),
                                 inputMute: .init(deviceID: microphone.id, uid: microphone.uid, state: muted ? .muted : .unmuted, canSet: true),
                                 airPodsOutput: airPods)
        let picker = AudioDevicePicker()
        await picker.refresh(on: AsyncStream { $0.finish() }) { routes }
        let store = StatusStore()
        store.audio = .init(deviceID: UInt32(index), deviceName: "Output \(index)", volume: 0.63, muted: muted,
                            canSetVolume: true, canMute: true)
        store.audioDirection = direction
        super.init(Fixture(store: store, preferences: preferences, picker: picker)
            .background(Color(white: 0.96)).environment(\.colorScheme, .light),
                   size: .init(width: AnchoredPanel.width, height: 420))
        window.appearance = NSAppearance(named: .aqua)
        try await settle()
    }

    override func close() {
        super.close()
        TemporaryDefaults.remove(suite)
    }

    /// The device list when it scrolls, otherwise the whole page.
    var visibleListFrame: NSRect { frame(of: views(NSScrollView.self).last!.contentView) }

    private struct Fixture: View {
        let store: StatusStore
        let preferences: Preferences
        let picker: AudioDevicePicker
        @FocusState private var focus: PanelNavigationFocus?

        var body: some View {
            AudioPage(store: store, preferences: preferences, monitor: AudioMonitor(onChange: { _ in }), picker: picker,
                      outputControls: EmptyView(),
                      height: PanelHeightReporter(layout: store.panelLayout, presentation: 0, ready: true,
                                                  onHeight: { _, _, _, _ in }),
                      navigationFocus: $focus, onBack: {}, onOpenSettings: {}, onOpenAppSettings: {})
        }
    }
}
