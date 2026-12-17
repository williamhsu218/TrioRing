import SwiftUI

@MainActor
@Observable
final class AudioDevicePicker {
    private(set) var routes: AudioRoutes?
    private(set) var pendingID: AudioRoute.ID?
    private var failedSelection: (direction: AudioDirection, id: AudioRoute.ID)?
    var failedDirection: AudioDirection? { failedSelection?.direction }
    private(set) var inputGain: AudioInputGain?
    private(set) var failedInputGain = false
    private(set) var inputMute: AudioInputMute?
    private(set) var inputMutePending = false
    private(set) var failedInputMute = false
    private(set) var airPodsOutput: AirPodsOutput?
    private(set) var pendingAirPodsMode: AirPodsListeningMode?
    private(set) var failedAirPodsMode = false
    private var gainDraft: (uid: String, value: Double)?
    @ObservationIgnored private lazy var gainWriter = LatestValueWriter<InputGainRequest>(
        interval: .milliseconds(35)
    ) { [weak self] request in await self?.writeInputGain(request) }
    private var gainRevision = 0
    private var muteRevision = 0
    private var airPodsRevision = 0
    private var selectionGeneration = 0

    typealias InputGainWrite = @Sendable (Double, AudioInputGain) async -> (accepted: Bool, gain: AudioInputGain?)

    private struct InputGainRequest {
        let value: Double
        let target: AudioInputGain
        let revision: Int
        let write: InputGainWrite
    }

    private struct AirPodsBatteryEntry {
        let battery: AirPodsBattery?
        let fetchedAt: Date
    }

    private var airPodsBatteryCache: [String: AirPodsBatteryEntry] = [:]
    @ObservationIgnored private var airPodsBatteryInFlight: Set<String> = []

    func cachedAirPodsBattery(for uid: String) -> (known: Bool, battery: AirPodsBattery?) {
        guard let entry = airPodsBatteryCache[uid] else { return (false, nil) }
        return (true, entry.battery)
    }

    func refreshAirPodsBattery(
        for uid: String,
        force: Bool = false,
        read: @Sendable (String) async -> AirPodsBattery? = { uid in
            await Task.detached(priority: .utility) { await AirPodsBattery.read(outputUID: uid) }.value
        }
    ) async {
        if !force, let entry = airPodsBatteryCache[uid],
           (0..<30).contains(Date.now.timeIntervalSince(entry.fetchedAt)) {
            return
        }
        guard airPodsBatteryInFlight.insert(uid).inserted else { return }
        defer { airPodsBatteryInFlight.remove(uid) }
        let result = await read(uid)
        // A detail page can take over displaying this UID while the summary's task is cancelled.
        // The completed read belongs to their shared device cache.
        airPodsBatteryCache[uid] = AirPodsBatteryEntry(battery: result, fetchedAt: .now)
    }

    func refreshWhileVisible(using monitor: AudioMonitor) async {
        await refresh(on: monitor.routeChanges()) { await monitor.routes() }
    }

    /// Reads once, then again after every announced change.
    func refresh(on changes: AsyncStream<Void>, read: @Sendable () async -> AudioRoutes) async {
        await refresh(read: read)
        for await _ in changes {
            // A refresh during a selection is dropped, and this change may not be announced again.
            while pendingID != nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            await refresh(read: read)
        }
    }

    func refresh(using monitor: AudioMonitor) async {
        await refresh { await monitor.routes() }
    }

    private func refresh(read: @Sendable () async -> AudioRoutes) async {
        guard pendingID == nil else { return }
        let generation = selectionGeneration
        let gainRevision = self.gainRevision
        let muteRevision = self.muteRevision
        let airPodsRevision = self.airPodsRevision
        let snapshot = await read()
        guard !Task.isCancelled, generation == selectionGeneration else { return }
        routes = snapshot
        // The device was selected some other way after all.
        if let failed = failedSelection, snapshot.selectedID(for: failed.direction) == failed.id { failedSelection = nil }
        if gainRevision == self.gainRevision { updateInputGain(snapshot.inputGain) }
        if muteRevision == self.muteRevision, !inputMutePending { updateInputMute(snapshot.inputMute) }
        if airPodsRevision == self.airPodsRevision, pendingAirPodsMode == nil {
            updateAirPodsOutput(snapshot.airPodsOutput)
        }
    }

    func dismissErrors() {
        failedSelection = nil
        failedInputGain = false
        failedInputMute = false
        failedAirPodsMode = false
    }

    func select(_ route: AudioRoute, direction: AudioDirection, using monitor: AudioMonitor) {
        guard pendingID == nil, !inputMutePending, pendingAirPodsMode == nil,
              routes?.selectedID(for: direction) != route.id else { return }
        selectionGeneration += 1
        if direction == .input {
            gainRevision += 1
            gainWriter.cancel()
            gainDraft = nil
            failedInputGain = false
            failedInputMute = false
        }
        pendingID = route.id
        failedSelection = nil
        Task {
            let accepted = await monitor.select(route, direction: direction)
            var snapshot = await monitor.routes()
            for _ in 0..<5 where accepted && snapshot.selectedID(for: direction) != route.id {
                try? await Task.sleep(for: .milliseconds(150))
                snapshot = await monitor.routes()
            }
            routes = snapshot
            updateInputGain(snapshot.inputGain)
            updateInputMute(snapshot.inputMute)
            updateAirPodsOutput(snapshot.airPodsOutput)
            if !accepted || snapshot.selectedID(for: direction) != route.id {
                failedSelection = (direction, route.id)
            }
            pendingID = nil
        }
    }

    func displayedInputGain(_ gain: AudioInputGain) -> Double {
        if gainDraft?.uid == gain.uid, let draft = gainDraft { return draft.value }
        return inputGain?.uid == gain.uid ? inputGain?.value ?? gain.value ?? 0 : gain.value ?? 0
    }

    func setInputGain(_ value: Double, on gain: AudioInputGain, using monitor: AudioMonitor) {
        setInputGain(value, on: gain) { await monitor.setInputGain($0, on: $1) }
    }

    func setInputGain(_ value: Double, on gain: AudioInputGain, write: @escaping InputGainWrite) {
        guard gain.canSet, pendingID == nil, inputGain?.uid == gain.uid else { return }
        failedInputGain = false
        gainRevision += 1
        gainDraft = (gain.uid, value)
        gainWriter.submit(InputGainRequest(value: value, target: gain, revision: gainRevision, write: write))
    }

    private func writeInputGain(_ request: InputGainRequest) async {
        let result = await request.write(request.value, request.target)
        // Keep showing the draft until the newest value has been answered.
        guard request.revision == gainRevision, !Task.isCancelled else { return }
        gainDraft = nil
        updateInputGain(result.gain)
        failedInputGain = !result.accepted && result.gain?.uid == request.target.uid
    }

    func updateInputGain(_ gain: AudioInputGain?) {
        if gain?.uid != inputGain?.uid {
            failedInputGain = false
        }
        inputGain = gain
    }

    func toggleInputMute(using monitor: AudioMonitor) {
        guard pendingID == nil, !inputMutePending, let inputMute, inputMute.canSet else { return }
        inputMutePending = true
        failedInputMute = false
        muteRevision += 1
        Task {
            let result = await monitor.setInputMuted(inputMute.state != .muted, on: inputMute)
            // Drop any refresh that began while the write was pending.
            muteRevision += 1
            updateInputMute(result.mute)
            failedInputMute = !result.accepted && result.mute?.uid == inputMute.uid
            inputMutePending = false
        }
    }

    private func updateInputMute(_ mute: AudioInputMute?) {
        if mute?.uid != inputMute?.uid { failedInputMute = false }
        inputMute = mute
    }

    func selectAirPodsMode(_ mode: AirPodsListeningMode, using monitor: AudioMonitor) {
        guard pendingID == nil, pendingAirPodsMode == nil, let target = airPodsOutput,
              target.currentMode != mode, target.supportedModes.contains(mode) else { return }
        pendingAirPodsMode = mode
        failedAirPodsMode = false
        airPodsRevision += 1
        Task {
            let accepted = await monitor.setAirPodsListeningMode(mode, on: target)
            let snapshot = await monitor.routes()
            airPodsRevision += 1
            updateAirPodsOutput(snapshot.airPodsOutput)
            failedAirPodsMode = airPodsOutput?.uid == target.uid && (!accepted || airPodsOutput?.currentMode != mode)
            pendingAirPodsMode = nil
        }
    }

    private func updateAirPodsOutput(_ output: AirPodsOutput?) {
        if output?.uid != airPodsOutput?.uid { failedAirPodsMode = false }
        airPodsOutput = output
    }
}

struct AudioDeviceRows: View {
    static let rowHeight: CGFloat = 28
    let devices: [AudioRoute]
    let direction: AudioDirection
    let picker: AudioDevicePicker
    let monitor: AudioMonitor
    var showsSummaryChips = false
    var inlineAirPods: AirPodsOutput? = nil
    var isPanelVisible = false

    var body: some View {
        VStack(spacing: 0) {
            ForEach(devices) { route in
                let selected = picker.routes?.selectedID(for: direction) == route.id
                let airPods = direction == .output && selected && picker.airPodsOutput?.deviceID == route.id
                    ? picker.airPodsOutput : nil
                Button {
                    picker.select(route, direction: direction, using: monitor)
                } label: {
                    AudioDeviceRowLabel(route: route, selected: selected, showsSummaryChips: showsSummaryChips) {
                        if picker.pendingID == route.id {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        } else if let airPods {
                            AirPodsBatteryStatus(output: airPods, deviceSymbol: route.symbol,
                                                 isVisible: isPanelVisible, picker: picker)
                                .id(airPods.uid)
                        } else if selected && !showsSummaryChips {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor.onPanelGlass)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .buttonStyle(PanelActionStyle(highlightBleed: showsSummaryChips
                    ? EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6)
                    : EdgeInsets()))
                .disabled(picker.pendingID != nil || picker.inputMutePending || picker.pendingAirPodsMode != nil)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("RingABar.audio.\(direction.rawValue).\(route.id)")
                if let inlineAirPods, inlineAirPods.deviceID == route.id {
                    AirPodsControls(output: inlineAirPods, picker: picker, monitor: monitor)
                        .id(inlineAirPods.uid)
                        .padding(.vertical, 2)
                }
            }
        }
    }
}
