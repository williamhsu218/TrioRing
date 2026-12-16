import AppKit

@MainActor
final class VolumeScrollController {
    static let writeInterval = Duration.milliseconds(30)
    /// Some devices report a new level a moment after accepting it.
    static let settleInterval = Duration.milliseconds(200)

    private let store: StatusStore
    private let preferences: Preferences
    private let panel: AnchoredPanel
    private let applyMute: @MainActor (Bool, UInt32) -> Void
    private let pause: LatestValueWriter<AudioVolumeDraft>.Pause
    private let writer: LatestValueWriter<AudioVolumeDraft>
    private var settling: Task<Void, Never>?

    init(store: StatusStore, preferences: Preferences, panel: AnchoredPanel,
         pause: LatestValueWriter<AudioVolumeDraft>.Pause? = nil,
         setVolume: @escaping @MainActor (Double, UInt32) async -> Void,
         setMuted: @escaping @MainActor (Bool, UInt32) -> Void) {
        self.store = store
        self.preferences = preferences
        self.panel = panel
        self.pause = pause ?? { try await Task.sleep(for: $0) }
        applyMute = setMuted
        writer = LatestValueWriter(interval: Self.writeInterval, pause: pause) { draft in
            await setVolume(draft.value, draft.deviceID)
        }
        writer.onIdle = { [weak self] in self?.settle() }
    }

    func scheduleVolume(_ value: Double, on device: UInt32) {
        let draft = AudioVolumeDraft(deviceID: device, value: value)
        settling?.cancel()
        store.volumeDraft = draft
        writer.submit(draft)
    }

    /// Muting wins over a level that is still waiting, which would otherwise unmute again.
    func setMuted(_ muted: Bool, on device: UInt32) {
        if muted { cancel() }
        applyMute(muted, device)
    }

    private func settle() {
        settling = Task { [weak self, pause] in
            try? await pause(Self.settleInterval)
            guard !Task.isCancelled else { return }
            self?.store.volumeDraft = nil
        }
    }

    func handleScroll(_ event: NSEvent) -> Bool {
        let pointer = NSEvent.mouseLocation
        let overScrollableSummary = store.page == .summary && store.summaryCanScroll
            && pointer.y >= panel.frame.minY + StatusPanel.summaryFooterHeight
        let sliderOnly = preferences.scrollOnVolumeSliderOnly || store.page != .summary || overScrollableSummary
        let showsOutput = store.page == .summary || (store.page == .details(.audio) && store.audioDirection == .output)
        guard showsOutput, !sliderOnly || store.pointerOverOutputSlider,
              preferences.scrollToAdjustVolume, !preferences.hiddenSections.contains(.audio),
              panel.frame.contains(pointer),
              store.audio.canSetVolume, let device = store.audio.deviceID, let current = store.displayedAudio.volume,
              abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return false }
        if !event.momentumPhase.isEmpty { return true }

        let scroll = preferences.naturalVolumeScroll && event.isDirectionInvertedFromDevice
            ? -event.scrollingDeltaY : event.scrollingDeltaY
        let delta = event.hasPreciseScrollingDeltas ? scroll / 240 : (scroll > 0 ? 1.0 / 16 : -1.0 / 16)
        let next = min(1, max(0, current + delta))
        VolumeHaptics.performIfStepChanged(
            from: VolumeHaptics.step(for: current),
            to: next,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        scheduleVolume(next, on: device)
        return true
    }

    func resetIfDeviceChanged(from oldDevice: UInt32?, to newDevice: UInt32?) {
        guard oldDevice != newDevice else { return }
        cancel()
    }

    func cancel() {
        settling?.cancel()
        writer.cancel()
        store.volumeDraft = nil
    }
}
