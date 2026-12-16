import AppKit
import Foundation
import Testing
@testable import RingABar

@MainActor
struct IconSettingsTests {
    @Test func legacyPreferencesKeepTheirAppearanceAndNewSettingsRoundTrip() throws {
        let suite = "TrioRingTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(false, forKey: "icon.showsBatteryValue")
        defaults.set("bold", forKey: "icon.ringWeight")
        defaults.set("arc", forKey: "icon.volumeIndicator")
        defaults.set(true, forKey: "icon.showsWiFiForWired")
        let old = IconPreferences(defaults: defaults)
        #expect(old.onBatteryMarker == .hidden)
        #expect(old.chargingMarker == .bolt)
        #expect(old.connectedMarker == .plug)
        #expect(old.ringWeight == .bold)
        #expect(old.volumeIndicator == .arc)
        #expect(old.showsWiFiForWired)
        #expect(old.showsWiFiForHotspot)
        #expect(old.menuBarSize == 24)
        #expect(old.middleSize == 160)

        var updated = old
        updated.onBatteryMarker = .percentage
        updated.connectedMarker = .percentage
        updated.menuBarSize = 36
        updated.middleSource = .power
        updated.middleSize = 100
        updated.splitsProgress = true
        updated.usesBlueForBluetoothVolume = true
        updated.save(to: defaults)
        #expect(IconPreferences(defaults: defaults) == updated)
        #expect(defaults.bool(forKey: "icon.showsBatteryValue"))
    }

    @Test func accentLayerTracksChargingAndBluetoothIndependently() {
        var preferences = IconPreferences()
        let battery = BatteryReading(percent: 80, pluggedIn: true, chargeLimit: 80)
        let audio = AudioStatus(volume: 0.5, isBluetooth: true)
        func icon(_ reading: BatteryReading) -> StatusIcon {
            StatusIcon(battery: .battery(reading), network: .init(), audio: audio, preferences: preferences)
        }

        #expect(icon(battery).image(layer: .accent) == nil)
        var charging = battery
        charging.charging = true
        #expect(icon(charging).image(layer: .accent) != nil)
        preferences.monochromeCharging = true
        #expect(icon(charging).image(layer: .accent) == nil)
        preferences.usesBlueForBluetoothVolume = true
        #expect(icon(battery).image(layer: .accent) != nil)
    }

    @Test(arguments: [0, 10, 20, 30])
    func iconAndPanelTurnRedAtTheSameLevel(criticalLevel: Int) {
        var preferences = IconPreferences()
        preferences.criticalLevel = criticalLevel
        for percent in [0, 5, 9, 10, 15, 19, 20, 25, 29, 30, 80] {
            let battery = BatteryStatus.battery(.init(percent: percent, pluggedIn: false))
            let critical = percent < criticalLevel
            #expect((battery.accent(criticalLevel: criticalLevel) == .critical) == critical)
            let icon = StatusIcon(battery: battery, network: .init(), audio: .init(), preferences: preferences)
            #expect((icon.image(layer: .accent) != nil) == critical)
        }
    }

    @Test func previewDrawsTheChargingBoltInTheMenuBarColor() throws {
        var preferences = IconPreferences()
        preferences.criticalLevel = 0
        func greenPixels(percent: Int, layer: StatusIcon.Layer) throws -> Int {
            let icon = StatusIcon(battery: .battery(.init(percent: percent, pluggedIn: true, charging: true)),
                                  network: .init(), audio: .init(), preferences: preferences)
            let image = try #require(icon.image(size: 120, layer: layer, previewForeground: .white))
            let bitmap = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 120, pixelsHigh: 120, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            image.draw(in: NSRect(x: 0, y: 0, width: 120, height: 120))
            NSGraphicsContext.restoreGraphicsState()
            var count = 0
            for y in 0..<120 {
                for x in 0..<120 {
                    guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.5 else { continue }
                    if color.greenComponent > color.redComponent + 0.2 { count += 1 }
                }
            }
            return count
        }
        // An empty ring leaves the bolt as the only thing that could be tinted.
        #expect(try greenPixels(percent: 0, layer: .preview) == 0)
        #expect(try greenPixels(percent: 60, layer: .preview) > 0)
        #expect(try greenPixels(percent: 60, layer: .accent) > 0)
    }

    @Test func splitProgressDoesNotSpendChargeInTheMarkerGap() {
        let gap = StatusIconGeometry.batteryValueTopGapWidth
        #expect(StatusIconGeometry.splitFillProgress(0, topGapWidth: gap) == 0)
        #expect(StatusIconGeometry.splitFillProgress(1, topGapWidth: gap) == 1)
        #expect(StatusIconGeometry.splitFillProgress(0.49, topGapWidth: gap) < 0.49)
        #expect(StatusIconGeometry.splitFillProgress(0.51, topGapWidth: gap) > 0.51)
        #expect(StatusIconGeometry.splitFillProgress(0.8, topGapWidth: 0) == 0.8)
    }

    @Test func inkOffsetCacheScalesAcrossSizesWithoutGrowingPerSize() {
        StatusIcon.resetInkOffsetCache()
        let battery = BatteryStatus.battery(.init(percent: 75, pluggedIn: false))
        let network = NetworkStatus(path: .wifi, signalDBm: -60)
        let audio = AudioStatus(volume: 0.5)

        for middleSize in [100, 120, 140, 160, 180] {
            var preferences = IconPreferences()
            preferences.middleSource = .network
            preferences.middleSize = middleSize
            let icon = StatusIcon(battery: battery, network: network, audio: audio, preferences: preferences)
            #expect(icon.image(layer: .template) != nil)
        }

        #expect(StatusIcon.cachedInkOffsetCount == 1)
    }
}
