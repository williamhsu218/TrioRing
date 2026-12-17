import Foundation
import os
import PowerUIBridge
import ServiceManagement
import SwiftUI
import Testing
@testable import RingABar

/// A red message has to go once it is no longer true. Nothing here changes a setting on this Mac.
@MainActor
struct FailureMessageTests {
    /// Reports these modes one after another, then keeps reporting the last one.
    private final class ModeReports: Sendable {
        private let state: OSAllocatedUnfairLock<(modes: [PowerMode], reads: Int)>
        init(_ modes: PowerMode...) { state = OSAllocatedUnfairLock(initialState: (modes, 0)) }
        var reads: Int { state.withLock { $0.reads } }
        func next() -> PowerModeState {
            state.withLock {
                $0.reads += 1
                let mode = $0.modes.count > 1 ? $0.modes.removeFirst() : $0.modes[0]
                return PowerModeState(current: mode, supportsLow: true, supportsHigh: true)
            }
        }
        func report(_ mode: PowerMode) { state.withLock { $0.modes = [mode] } }
    }

    private func withActions(_ reports: ModeReports = ModeReports(.automatic), helperAccepts: Bool = true,
                             externalManager: @escaping @MainActor () -> Bool = { false },
                             _ body: (BatteryActions) async throws -> Void) async throws {
        let suite = "TrioRingTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let helper = PowerModeHelperService(
            status: { .enabled }, register: {}, unregister: {}, ping: { .done },
            setMode: { _, _ in helperAccepts }, openSystemSettings: {}
        )
        try await body(BatteryActions(defaults: defaults, powerAuthorization: PowerModeAuthorization(service: helper),
                                      readPowerModes: { _ in reports.next() }, pause: { _ in },
                                      isExternalChargeManagerRunning: externalManager))
    }

    private func change(_ actions: BatteryActions, to mode: PowerMode) async throws {
        actions.setMode(mode, pluggedIn: true)
        try #require(actions.modeBusy)
        let deadline = ContinuousClock.now + .seconds(5)
        while actions.modeBusy {
            try #require(ContinuousClock.now < deadline, "Timed out")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func snapshot(_ calibration: TRSystemCalibration = .inactive, limit: Int = 85) -> NativeChargingSnapshot {
        .init(charge: TRChargeState(valid: true, mode: 1, limit: limit, canResume: false, allowedLimits: 1 << 5 | 1 << 10),
              systemCalibration: calibration, storedLimit: 85)
    }

    @Test func aModeThatArrivesLateIsNotAFailure() async throws {
        let reports = ModeReports(.automatic, .automatic, .automatic, .low)
        try await withActions(reports) { actions in
            await actions.refresh()
            try await change(actions, to: .low)
            #expect(actions.modes?.current == .low)
            #expect(actions.modeError == nil)
            #expect(reports.reads == 4, "One read before the change, then until the mode arrived")
        }
    }

    @Test func anUnconfirmedModeIsReportedUntilItArrives() async throws {
        let reports = ModeReports(.automatic)
        try await withActions(reports) { actions in
            await actions.refresh()
            try await change(actions, to: .low)
            #expect(reports.reads == 8)
            #expect(actions.modeError == "The active power profile has not confirmed this mode.")

            await actions.refresh(includePowerModes: false)
            #expect(actions.modeError != nil)
            reports.report(.low)
            await actions.refresh(includePowerModes: false)
            #expect(actions.modeError == nil)
            #expect(actions.modes?.current == .low)
        }
    }

    @Test func aRefusedModeIsReportedAtOnceAndGoesWhenThePanelCloses() async throws {
        let reports = ModeReports(.automatic)
        try await withActions(reports, helperAccepts: false) { actions in
            await actions.refresh()
            try await change(actions, to: .high)
            #expect(reports.reads == 2, "Nothing will arrive after a refusal")
            #expect(actions.modeError == "Power mode could not be changed. Check Power Mode Access in Battery settings.")
            actions.dismissErrors()
            #expect(actions.modeError == nil)
        }
    }

    @Test func theAlDenteMessageGoesWhenAlDenteQuits() async throws {
        var running = true
        try await withActions(externalManager: { running }) { actions in
            actions.apply(snapshot())
            actions.updateChargeLimit(90)
            #expect(actions.chargeBusy == false)
            #expect(actions.chargeError == "Quit AlDente before changing charging settings in TrioRing.")

            await actions.refresh()
            #expect(actions.chargeError != nil)
            running = false
            await actions.refresh()
            #expect(actions.chargeError == nil)
        }
    }

    @Test func theCalibrationMessageGoesWhenCalibrationEnds() async throws {
        try await withActions { actions in
            actions.apply(snapshot(.active))
            actions.updateChargeLimit(90)
            #expect(actions.chargeError == "Charging controls are paused during macOS battery calibration.")
            actions.apply(snapshot(.active))
            #expect(actions.chargeError != nil)
            actions.apply(snapshot(.inactive))
            #expect(actions.chargeError == nil)
        }
    }

    @Test(arguments: [true, false])
    func aWiFiPowerFailureEndsWhenWiFiGetsThereAnotherWay(wanted: Bool) {
        #expect(NetworkMonitor.unresolvedPowerFailure(wanted, powered: !wanted) == wanted)
        #expect(NetworkMonitor.unresolvedPowerFailure(wanted, powered: nil) == wanted)
        #expect(NetworkMonitor.unresolvedPowerFailure(wanted, powered: wanted) == nil)
        #expect(NetworkMonitor.unresolvedPowerFailure(nil, powered: wanted) == nil)
    }

    /// The device does not exist, so selecting it is refused before anything is changed.
    @Test func aFailedDeviceSwitchEndsWhenTheDeviceIsSelectedAnotherWay() async throws {
        let missing = AudioRoute(id: .max - 1, uid: "com.willhsu.ring-a-bar.test.missing", name: "Missing", symbol: "speaker")
        func routes(selected: UInt32?) -> AudioRoutes {
            AudioRoutes(outputs: [missing], inputs: [], outputID: selected, inputID: nil,
                        inputGain: nil, inputMute: nil, airPodsOutput: nil)
        }
        let picker = AudioDevicePicker()
        func fail() async throws {
            picker.select(missing, direction: .output, using: AudioMonitor(onChange: { _ in }))
            let deadline = ContinuousClock.now + .seconds(10)
            while picker.pendingID != nil {
                try #require(ContinuousClock.now < deadline, "Timed out")
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(picker.failedDirection == .output)
        }
        func refresh(selected: UInt32?) async {
            let (changes, announce) = AsyncStream<Void>.makeStream()
            announce.finish()
            let current = routes(selected: selected)
            await picker.refresh(on: changes) { current }
        }

        try await fail()
        await refresh(selected: 1)
        #expect(picker.failedDirection == .output)
        await refresh(selected: missing.id)
        #expect(picker.failedDirection == nil)

        await refresh(selected: 1)
        try await fail()
        picker.dismissErrors()
        #expect(picker.failedDirection == nil)
    }
}
