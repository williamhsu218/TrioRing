import AppKit
import Foundation
import Testing
@testable import RingABar

@MainActor
struct ControlWriteTests {
    /// Holds each pause or write open until the test releases it.
    @MainActor
    private final class Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { waiting.append($0) }
        }

        func release() async throws {
            try await eventually { !waiting.isEmpty }
            waiting.removeFirst().resume()
        }

        func settle() async throws {
            try await eventually { !waiting.isEmpty }
        }
    }

    private static func eventually(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for the writer")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func continuousDragWritesDuringTheDragAndEndsOnTheFinalValue() async throws {
        let pauses = Gate()
        var written: [Int] = []
        let writer = LatestValueWriter<Int>(interval: .milliseconds(30), pause: { _ in await pauses.wait() }) {
            written.append($0)
        }

        writer.submit(1)
        try await pauses.settle()
        #expect(written == [1], "The first value must not wait for the drag to stop")
        for value in 2...5 { writer.submit(value) }
        #expect(written == [1])
        try await pauses.release()
        try await Self.eventually { written.count == 2 }
        #expect(written == [1, 5], "Only the newest waiting value is worth sending")
        writer.submit(6)
        try await pauses.release()
        try await Self.eventually { written.count == 3 }
        #expect(written == [1, 5, 6])
        try await pauses.release()
    }

    @Test func realPauseStillDeliversTheFinalValue() async throws {
        var written: [Int] = []
        let writer = LatestValueWriter<Int>(interval: .milliseconds(30)) { written.append($0) }
        writer.submit(1)
        try await Self.eventually { written == [1] }
        writer.submit(2)
        writer.submit(3)
        try await Self.eventually { written.last == 3 }
    }

    @Test func slowWritesDoNotBuildABacklog() async throws {
        let writes = Gate()
        var started: [Int] = []
        let writer = LatestValueWriter<Int>(interval: .zero, pause: { _ in }) {
            started.append($0)
            await writes.wait()
        }
        writer.submit(1)
        try await writes.settle()
        for value in 2...50 { writer.submit(value) }
        try await writes.release()
        try await Self.eventually { started.count == 2 }
        #expect(started == [1, 50])
        try await writes.release()
    }

    @Test func cancellingDropsTheWaitingValueWithoutBlockingTheNextOne() async throws {
        let pauses = Gate()
        var written: [Int] = []
        var idleCount = 0
        let writer = LatestValueWriter<Int>(interval: .milliseconds(30), pause: { _ in await pauses.wait() }) {
            written.append($0)
        }
        writer.onIdle = { idleCount += 1 }
        writer.submit(1)
        try await pauses.settle()
        writer.submit(2)
        writer.cancel()
        writer.submit(3)
        try await Self.eventually { written.count == 2 }
        #expect(written == [1, 3])
        // Finish the cancelled worker first: it must not touch its successor's state.
        try await pauses.release()
        try await pauses.settle()
        writer.submit(4)
        #expect(idleCount == 0)
        try await pauses.release()
        try await Self.eventually { written.count == 3 }
        #expect(written == [1, 3, 4])
        try await pauses.release()
        try await Self.eventually { idleCount == 1 }
    }

    private func volumeController(
        store: StatusStore, pauses: Gate,
        setVolume: @escaping @MainActor (Double, UInt32) async -> Void = { _, _ in },
        setMuted: @escaping @MainActor (Bool, UInt32) -> Void = { _, _ in }
    ) throws -> VolumeScrollController {
        _ = NSApplication.shared
        // These tests only read the preferences.
        let suite = try TemporaryDefaults.newSuite()
        defer { TemporaryDefaults.remove(suite) }
        let defaults = try #require(UserDefaults(suiteName: suite))
        return VolumeScrollController(store: store, preferences: Preferences(defaults: defaults), panel: AnchoredPanel(),
                                      pause: { _ in await pauses.wait() }, setVolume: setVolume, setMuted: setMuted)
    }

    @Test func sliderShowsTheChosenLevelUntilTheDeviceHasReportedBack() async throws {
        let store = StatusStore()
        store.audio = AudioStatus(deviceID: 7, volume: 0.2, canSetVolume: true)
        let pauses = Gate()
        var written: [Double] = []
        let controller = try volumeController(store: store, pauses: pauses, setVolume: { value, device in
            #expect(device == 7)
            written.append(value)
        })

        controller.scheduleVolume(0.5, on: 7)
        controller.scheduleVolume(0.6, on: 7)
        #expect(store.displayedAudio.percent == 60)
        #expect(store.audio.percent == 20, "The menu bar icon keeps reporting the real device level")
        try await pauses.settle()
        store.audio.volume = 0.5
        #expect(store.displayedAudio.percent == 60, "An older report must not pull the slider back")
        controller.scheduleVolume(0.7, on: 7)
        try await pauses.release()
        try await Self.eventually { written.last == 0.7 }
        store.audio.volume = 0.69
        try await pauses.release() // The writer is idle; the settling pause starts.
        try await pauses.settle()
        #expect(store.displayedAudio.percent == 70)
        try await pauses.release()
        try await Self.eventually { store.volumeDraft == nil }
        #expect(store.displayedAudio.percent == 69)
    }

    @Test func mutingDropsAWaitingLevelSoItCannotUnmuteAgain() async throws {
        let store = StatusStore()
        store.audio = AudioStatus(deviceID: 7, volume: 0.2, muted: false, canSetVolume: true, canMute: true)
        let pauses = Gate()
        var actions: [String] = []
        let controller = try volumeController(store: store, pauses: pauses,
                                              setVolume: { value, _ in actions.append("volume \(value)") },
                                              setMuted: { muted, _ in actions.append("muted \(muted)") })
        controller.scheduleVolume(0.5, on: 7)
        try await pauses.settle()
        controller.scheduleVolume(0.6, on: 7)
        controller.setMuted(true, on: 7)
        #expect(store.volumeDraft == nil)
        try await pauses.release()
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(actions == ["volume 0.5", "muted true"])
    }

    @Test func changingTheOutputDeviceDropsTheLevelMeantForTheOldOne() async throws {
        let store = StatusStore()
        store.audio = AudioStatus(deviceID: 7, volume: 0.2, canSetVolume: true)
        let pauses = Gate()
        var written: [Double] = []
        let controller = try volumeController(store: store, pauses: pauses, setVolume: { value, _ in written.append(value) })
        controller.scheduleVolume(0.5, on: 7)
        try await pauses.settle()
        controller.scheduleVolume(0.6, on: 7)
        controller.resetIfDeviceChanged(from: 7, to: 7)
        #expect(store.volumeDraft != nil)
        controller.resetIfDeviceChanged(from: 7, to: 8)
        store.audio = AudioStatus(deviceID: 8, volume: 0.9, canSetVolume: true)
        #expect(store.displayedAudio.percent == 90)
        try await pauses.release()
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(written == [0.5])
    }

    @Test func choosingAnAudibleLevelEndsMute() {
        #expect(AudioMonitor.unmutes(atLevel: 0.4, muted: true, canMute: true))
        #expect(!AudioMonitor.unmutes(atLevel: 0, muted: true, canMute: true))
        #expect(!AudioMonitor.unmutes(atLevel: 0.4, muted: false, canMute: true))
        #expect(!AudioMonitor.unmutes(atLevel: 0.4, muted: nil, canMute: true))
        #expect(!AudioMonitor.unmutes(atLevel: 0.4, muted: true, canMute: false))
    }

    @Test func inputGainIsWrittenDuringADragAndOnlyTheFinalAnswerIsShown() async throws {
        let gain = AudioInputGain(deviceID: 3, uid: "microphone", value: 0.1, canSet: true)
        let picker = AudioDevicePicker()
        picker.updateInputGain(gain)
        let writes = Gate()
        var started: [Double] = []
        let write: AudioDevicePicker.InputGainWrite = { value, target in
            await MainActor.run { started.append(value) }
            await writes.wait()
            return (value < 0.8, AudioInputGain(deviceID: target.deviceID, uid: target.uid, value: value, canSet: true))
        }

        picker.setInputGain(0.2, on: gain, write: write)
        try await Self.eventually { started == [0.2] }
        picker.setInputGain(0.3, on: gain, write: write)
        picker.setInputGain(0.4, on: gain, write: write)
        #expect(picker.displayedInputGain(gain) == 0.4)
        try await writes.release()
        try await Self.eventually { started == [0.2, 0.4] }
        #expect(picker.displayedInputGain(gain) == 0.4, "The answer to 0.2 must not move the slider back")
        #expect(picker.inputGain?.value == 0.1)
        try await writes.release()
        try await Self.eventually { picker.inputGain?.value == 0.4 }
        #expect(!picker.failedInputGain)

        picker.setInputGain(0.9, on: gain, write: write)
        try await writes.release()
        try await Self.eventually { picker.failedInputGain }
    }
}
