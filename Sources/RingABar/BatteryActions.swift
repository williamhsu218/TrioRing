import AppKit
import Foundation
import Observation
import os
import OSLog
import PowerUIBridge
import SwiftUI

enum PowerMode: Int, CaseIterable {
    case automatic, low, high

    var symbol: String {
        switch self {
        case .automatic: "gauge"
        case .low: "leaf.fill"
        case .high: "bolt.batteryblock.fill"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .automatic: "Automatic"
        case .low: "Low Power"
        case .high: "High Power"
        }
    }
}

struct PowerModeState: Equatable, Sendable {
    var current: PowerMode?
    var supportsLow: Bool
    var supportsHigh: Bool

    private static let capabilitiesCache = OSAllocatedUnfairLock<[Bool?: String]>(initialState: [:])

    static func read(pluggedIn: Bool? = nil) async -> Self? {
        guard let live = await pmset("-g", "live") else { return nil }
        let cap: String
        if let cached = capabilitiesCache.withLock({ $0[pluggedIn] }) {
            cap = cached
        } else {
            guard let measured = await pmset("-g", "cap") else { return nil }
            capabilitiesCache.withLock { $0[pluggedIn] = measured }
            cap = measured
        }
        return parse(live: live, cap: cap)
    }

    static func parse(live: String, cap: String) -> Self {
        let keys = Set(cap.split(whereSeparator: \.isWhitespace))
        var values: [Substring: Int] = [:]
        for line in live.split(whereSeparator: \.isNewline) {
            let columns = line.split(whereSeparator: \.isWhitespace)
            if columns.count == 2, let value = Int(columns[1]) { values[columns[0]] = value }
        }
        let mode: PowerMode?
        if let unified = values["powermode"] { mode = PowerMode(rawValue: unified) }
        else if values["highpowermode"] == 1 { mode = .high }
        else if let low = values["lowpowermode"], (0...1).contains(low) { mode = low == 1 ? .low : .automatic }
        else { mode = nil }
        return Self(current: mode, supportsLow: keys.contains("lowpowermode") || keys.contains("powermode"),
                    supportsHigh: keys.contains("highpowermode"))
    }

    private static func pmset(_ arguments: String...) async -> String? {
        await SystemCommand.output(of: "/usr/bin/pmset", arguments, limit: 64 * 1024)
            .flatMap { String(data: $0, encoding: .utf8) }
    }
}

@MainActor @Observable
final class BatteryActions {
    let powerAuthorization: PowerModeAuthorization
    private var chargingSnapshot: NativeChargingSnapshot?
    private var charge: TRChargeState? { chargingSnapshot?.charge }
    private(set) var modes: PowerModeState?
    private(set) var chargeBusy = false
    private(set) var modeBusy = false
    /// A failed change is shown until it no longer holds, or until the user has closed what showed it.
    private struct Failure {
        let message: LocalizedStringKey
        let isResolved: @MainActor (BatteryActions) -> Bool
    }
    private var chargeFailure: Failure?
    private var modeFailure: Failure?
    var chargeError: LocalizedStringKey? { chargeFailure?.message }
    var modeError: LocalizedStringKey? { modeFailure?.message }
    private var optimizedChargeRequestedAt: Date?
    private var chargeWriteRevision = 0
    private var chargeReadRevision = 0
    private var appliedChargeReadRevision = 0
    @ObservationIgnored private var calibrationObservationToken: Int32 = -1
    private let defaults: UserDefaults
    private static let pauseKey = "battery.nativeChargePause"
    private static let calibrationKey = "battery.systemCalibration"
    private static let manualFullChargeKey = "battery.manualFullCharge"

    private(set) var calibration: BatteryCalibration {
        didSet {
            guard calibration.session != oldValue.session else { return }
            defaults.set(calibration.session.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.calibrationKey)
        }
    }

    private var manualFullCharge: ManualFullCharge? {
        didSet {
            guard manualFullCharge != oldValue else { return }
            defaults.set(manualFullCharge.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.manualFullChargeKey)
        }
    }

    struct ChargePause: Codable, Equatable {
        let originalLimit: Int
        let pausedLimit: Int
    }

    private(set) var chargePause: ChargePause? {
        didSet { defaults.set(chargePause.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.pauseKey) }
    }

    private(set) var externalChargeManagerRunning = false

    typealias PowerModeReader = @Sendable (_ pluggedIn: Bool?) async -> PowerModeState?
    @ObservationIgnored private let powerModeReader: PowerModeReader
    @ObservationIgnored private let pause: (Duration) async -> Void
    @ObservationIgnored private let isExternalChargeManagerRunning: @MainActor () -> Bool

    init(defaults: UserDefaults = .standard,
         powerAuthorization: PowerModeAuthorization = PowerModeAuthorization(),
         readPowerModes: @escaping PowerModeReader = { await PowerModeState.read(pluggedIn: $0) },
         pause: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         isExternalChargeManagerRunning: @escaping @MainActor () -> Bool = BatteryActions.findExternalChargeManager) {
        self.defaults = defaults
        self.powerAuthorization = powerAuthorization
        powerModeReader = readPowerModes
        self.pause = pause
        self.isExternalChargeManagerRunning = isExternalChargeManagerRunning
        let session = defaults.data(forKey: Self.calibrationKey)
            .flatMap { try? JSONDecoder().decode(BatteryCalibration.Session.self, from: $0) }
        calibration = BatteryCalibration(session: session)
        manualFullCharge = defaults.data(forKey: Self.manualFullChargeKey)
            .flatMap { try? JSONDecoder().decode(ManualFullCharge.self, from: $0) }
            .flatMap { (80..<100).contains($0.limit) ? $0 : nil }
        chargePause = defaults.data(forKey: Self.pauseKey)
            .flatMap { try? JSONDecoder().decode(ChargePause.self, from: $0) }
        externalChargeManagerRunning = isExternalChargeManagerRunning()
    }

    /// Called when the panel or the settings window closes: whoever opens it again has seen the failure.
    func dismissErrors() {
        chargeFailure = nil
        modeFailure = nil
    }

    private func clearResolvedErrors() {
        if chargeFailure?.isResolved(self) == true { chargeFailure = nil }
        if modeFailure?.isResolved(self) == true { modeFailure = nil }
    }

    private static let externalChargeManagerBundleIDs = [
        "com.apphousekitchen.aldente-pro",
        "com.apphousekitchen.aldente-free"
    ]

    static func findExternalChargeManager() -> Bool {
        externalChargeManagerBundleIDs.contains {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        }
    }

    var availableChargeLimits: [Int] {
        guard let charge, charge.valid.boolValue else { return [] }
        return (80...100).filter { charge.allowedLimits & (1 << ($0 - 80)) != 0 }
    }

    var currentChargeLimit: Int? {
        guard let snapshot = chargingSnapshot, snapshot.charge.valid.boolValue, snapshot.charge.mode != 3 else { return nil }
        return snapshot.configuredLimit
    }

    var showsCalibrationStatus: Bool {
        charge?.valid.boolValue == true || calibration.session != nil ||
            (calibration.status != .inactive && calibration.status != .unavailable)
    }

    var chargingControlsDisabled: Bool {
        chargeBusy || externalChargeManagerRunning || calibration.blocksChargingChanges
    }

    func limitForPause(_ reading: BatteryReading) -> Int? {
        guard !calibration.blocksChargingChanges, reading.pluggedIn, reading.charging, let currentChargeLimit,
              availableChargeLimits.contains(currentChargeLimit) else { return nil }
        return availableChargeLimits.last { $0 <= reading.percent && $0 < currentChargeLimit }
    }

    func updateChargeLimit(_ limit: Int) {
        changeChargeLimit(limit, pause: nil)
    }

    func pauseCharging(_ reading: BatteryReading) {
        guard let target = limitForPause(reading), let original = currentChargeLimit else { return }
        changeChargeLimit(target, pause: ChargePause(originalLimit: original, pausedLimit: target))
    }

    func restorePausedChargeLimit() {
        guard let pause = chargePause, currentChargeLimit == pause.pausedLimit else { return }
        changeChargeLimit(pause.originalLimit, pause: nil)
    }

    private func changeChargeLimit(_ limit: Int, pause: ChargePause?) {
        guard !chargeBusy, let current = currentChargeLimit, limit != current,
              availableChargeLimits.contains(limit), canWriteChargingSettings() else { return }
        chargeFailure = nil
        chargeBusy = true
        chargeWriteRevision += 1
        let previousPause = chargePause
        if let pause { chargePause = pause }
        log.notice("Charge limit change: \(current) to \(limit), temporary pause=\(pause != nil)")

        Task {
            let accepted = await Task.detached(priority: .userInitiated) {
                if pause != nil {
                    guard let reading = BatteryMonitor.read().reading, reading.pluggedIn,
                          reading.charging, reading.percent >= limit else { return false }
                }
                return TRSetChargeLimit(limit, current)
            }.value
            var snapshot = await Task.detached(priority: .utility) { NativeChargingSnapshot.read() }.value
            var latest = snapshot.charge
            var verified = latest.valid.boolValue && latest.mode != 3 && latest.limit == limit
            if accepted && !verified {
                for _ in 0..<6 {
                    try? await Task.sleep(for: .milliseconds(450))
                    snapshot = await Task.detached(priority: .utility) { NativeChargingSnapshot.read() }.value
                    latest = snapshot.charge
                    verified = latest.valid.boolValue && latest.mode != 3 && latest.limit == limit
                    if verified { break }
                }
            }
            if verified { chargePause = pause }
            else if !accepted || (latest.valid.boolValue && latest.mode != 3 && latest.limit == current) {
                chargePause = previousPause
            }
            chargeBusy = false
            apply(snapshot)
            if !verified {
                chargeFailure = Failure(message: accepted
                    ? "macOS did not confirm the new charge limit."
                    : "The charge limit could not be changed. Check the current limit and try again.") {
                    $0.currentChargeLimit == limit
                }
            }
        }
    }

    private func canWriteChargingSettings() -> Bool {
        guard !calibration.blocksChargingChanges else {
            chargeFailure = Failure(message: "Charging controls are paused during macOS battery calibration.") {
                !$0.calibration.blocksChargingChanges
            }
            return false
        }
        externalChargeManagerRunning = isExternalChargeManagerRunning()
        if externalChargeManagerRunning {
            chargeFailure = Failure(message: "Quit AlDente before changing charging settings in TrioRing.") {
                !$0.externalChargeManagerRunning
            }
        }
        return !externalChargeManagerRunning
    }
    private let log = Logger(subsystem: "com.willhsu.ring-a-bar", category: "BatteryActions")

    var temporarilyOverriddenLimit: Int? {
        guard let request = manualFullCharge, request.confirmed,
              chargingSnapshot?.hasManualOverride(for: request.limit) == true else { return nil }
        return request.limit
    }

    enum Offer: Equatable { case unavailable, none, charge(Int?), waiting, cancel(Int), systemOverride }

    func offer(for reading: BatteryReading?) -> Offer {
        guard !calibration.blocksChargingChanges, chargePause == nil, let charge else { return .none }
        if let limit = temporarilyOverriddenLimit { return .cancel(limit) }
        guard let reading, reading.pluggedIn, reading.percent < 100 else { return .none }
        guard charge.valid.boolValue else { return .unavailable }
        if charge.mode == 3 { return .systemOverride }
        if manualFullCharge?.isWaiting(at: .now) == true ||
            (optimizedChargeRequestedAt.map { Date.now.timeIntervalSince($0) < 25 } == true && !reading.charging) {
            return .waiting
        }
        if charge.mode == 1, (80..<100).contains(charge.limit) { return .charge(charge.limit) }
        if charge.canResume.boolValue && !reading.charging { return .charge(nil) }
        return .none
    }

    func startCalibrationObservation() {
        guard calibrationObservationToken < 0 else { return }
        calibrationObservationToken = TRObserveSystemCalibration { [weak self] in
            MainActor.assumeIsolated { self?.refreshChargingInBackground(force: true) }
        }
        refreshChargingInBackground(force: true)
    }

    func stopCalibrationObservation() {
        TRStopObservingSystemCalibration(calibrationObservationToken)
        calibrationObservationToken = -1
    }

    func refreshChargingInBackground(force: Bool = false) {
        guard force || calibration.session != nil || manualFullCharge != nil ||
                TRReadSystemCalibration() == .active else { return }
        Task { await refreshCharging() }
    }

    private func refreshCharging() async {
        guard !chargeBusy else { return }
        let revision = chargeWriteRevision
        chargeReadRevision += 1
        let readRevision = chargeReadRevision
        let snapshot = await Task.detached(priority: .utility) { NativeChargingSnapshot.read() }.value
        guard !Task.isCancelled, revision == chargeWriteRevision, readRevision > appliedChargeReadRevision else { return }
        appliedChargeReadRevision = readRevision
        apply(snapshot)
    }

    func refresh(includePowerModes: Bool = true, pluggedIn: Bool? = nil) async {
        async let charging: Void = refreshCharging()
        let updatedModes: PowerModeState??
        // After a failed change the mode can still arrive late, or be changed elsewhere.
        if includePowerModes || modes == nil || modeFailure != nil {
            updatedModes = await readPowerModes(pluggedIn: pluggedIn)
        } else {
            updatedModes = nil
        }
        await charging
        guard !Task.isCancelled else { return }
        externalChargeManagerRunning = isExternalChargeManagerRunning()
        if let updatedModes, !modeBusy { self.modes = updatedModes }
        clearResolvedErrors()
        if modes?.supportsLow == true || modes?.supportsHigh == true {
            await powerAuthorization.refresh()
        }
    }

    func refreshPowerModes(pluggedIn: Bool? = nil) {
        guard !modeBusy else { return }
        Task {
            let latest = await readPowerModes(pluggedIn: pluggedIn)
            guard !Task.isCancelled, !modeBusy else { return }
            self.modes = latest
            clearResolvedErrors()
        }
    }

    private func readPowerModes(pluggedIn: Bool?) async -> PowerModeState? {
        let read = powerModeReader
        return await Task.detached(priority: .utility) { await read(pluggedIn) }.value
    }

    func apply(_ snapshot: NativeChargingSnapshot) {
        guard !chargeBusy else { return }
        chargingSnapshot = snapshot
        calibration.update(with: snapshot)
        defer { clearResolvedErrors() }
        guard !calibration.blocksChargingChanges else { return }
        manualFullCharge = manualFullCharge?.reconciled(with: snapshot, at: .now)
        let state = snapshot.charge
        if let chargePause, state.valid.boolValue, state.mode != 3, (80...100).contains(state.limit),
           state.limit != chargePause.pausedLimit {
            self.chargePause = nil
        }
    }

    func runCharge(for reading: BatteryReading?) {
        guard !chargeBusy else { return }
        let action = offer(for: reading)
        let limit: Int
        let restore: Bool
        switch action {
        case let .charge(expected): limit = expected ?? 0; restore = false
        case let .cancel(expected): limit = expected; restore = true
        default: return
        }
        guard canWriteChargingSettings() else { return }
        chargeFailure = nil
        chargeBusy = true
        chargeWriteRevision += 1
        // Save ownership before sending the native request so a relaunch can
        // reconcile it with the live override, even if the callback was lost.
        if !restore && limit > 0 { manualFullCharge = ManualFullCharge(limit: limit, requestedAt: .now) }
        log.notice("Charging action selected: restore=\(restore)")
        Task {
            let accepted = await Task.detached(priority: .userInitiated) {
                if restore {
                    guard NativeChargingSnapshot.read().hasManualOverride(for: limit) else { return false }
                    return TRRestoreChargeLimit(limit)
                }
                guard let live = BatteryMonitor.read().reading, live.pluggedIn, live.percent < 100 else { return false }
                return TRRequestFullCharge(limit, !live.charging)
            }.value
            log.notice("Charging request accepted: \(accepted)")
            if !restore {
                if !accepted && limit > 0 { manualFullCharge = nil }
                if accepted && limit == 0 { optimizedChargeRequestedAt = .now }
            }
            var snapshot: NativeChargingSnapshot?
            var verified = false
            for attempt in 0..<(accepted ? 20 : 1) {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                let (latest, live) = await Task.detached(priority: .utility) {
                    (NativeChargingSnapshot.read(), limit == 0 ? BatteryMonitor.read().reading : nil)
                }.value
                snapshot = latest
                if accepted {
                    if restore { verified = latest.confirmsRestoredLimit(limit) }
                    else if limit > 0 { verified = latest.systemCalibration != .active && latest.hasManualOverride(for: limit) }
                    else { verified = live?.charging == true }
                    if verified { break }
                }
            }
            chargeBusy = false
            log.notice("Charging state confirmed: \(verified)")
            if restore && verified { manualFullCharge = nil }
            if let snapshot { apply(snapshot) }
            if !accepted || !verified {
                chargeFailure = Failure(message: accepted
                    ? "macOS accepted the request; the new charging state is not confirmed yet."
                    : "macOS did not accept the charging request.") {
                    guard let snapshot = $0.chargingSnapshot else { return false }
                    return restore ? snapshot.confirmsRestoredLimit(limit) : limit > 0 && snapshot.hasManualOverride(for: limit)
                }
            }
        }
    }

    func setMode(_ mode: PowerMode, pluggedIn: Bool) {
        guard powerAuthorization.state == .ready, !modeBusy, let modes, modes.current != nil, modes.current != mode,
              mode != .high || modes.supportsHigh, mode != .low || modes.supportsLow else { return }
        modeFailure = nil
        modeBusy = true
        Task {
            let accepted = await powerAuthorization.changeMode(mode.rawValue, onAC: pluggedIn)
            var latest = await readPowerModes(pluggedIn: pluggedIn)
            // macOS can report the previous mode for a moment after it accepted a new one.
            for _ in 0..<6 where accepted && latest?.current != mode {
                await pause(.milliseconds(450))
                latest = await readPowerModes(pluggedIn: pluggedIn)
            }
            self.modes = latest
            modeBusy = false
            if !accepted || latest?.current != mode {
                modeFailure = Failure(message: accepted
                    ? "The active power profile has not confirmed this mode."
                    : "Power mode could not be changed. Check Power Mode Access in Battery settings.") {
                    $0.modes?.current == mode
                }
            }
        }
    }
}
