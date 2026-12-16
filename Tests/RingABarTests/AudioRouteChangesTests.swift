import CoreAudio
import Foundation
import os
import Testing
@testable import RingABar

@MainActor @Suite(.serialized)
struct AudioRouteChangesTests {
    private func routes(_ names: String...) -> AudioRoutes {
        AudioRoutes(outputs: names.enumerated().map { AudioRoute(id: UInt32($0 + 1), uid: $1, name: $1, symbol: "speaker") },
                    inputs: [], outputID: 1, inputID: nil, inputGain: nil, inputMute: nil, airPodsOutput: nil)
    }

    /// Answers each read with the routes that are current at that moment.
    private actor Source {
        private(set) var reads = 0
        var current: AudioRoutes
        init(_ current: AudioRoutes) { self.current = current }
        func read() -> AudioRoutes { reads += 1; return current }
        func change(to routes: AudioRoutes) { current = routes }
    }

    private func eventually(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func theListIsReadAgainOnlyWhenAChangeIsAnnounced() async throws {
        let source = Source(routes("Speakers"))
        let (changes, announce) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let picker = AudioDevicePicker()
        let refreshing = Task { await picker.refresh(on: changes) { await source.read() } }
        try await eventually { picker.routes != nil }
        #expect(picker.routes?.outputs.map(\.name) == ["Speakers"])
        try await Task.sleep(for: .milliseconds(150))
        #expect(await source.reads == 1)

        await source.change(to: routes("Speakers", "Headphones"))
        announce.yield()
        try await eventually { picker.routes?.outputs.count == 2 }
        #expect(await source.reads == 2)

        refreshing.cancel()
        await refreshing.value
        await source.change(to: routes("Speakers"))
        announce.yield()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await source.reads == 2, "A closed panel must not keep reading devices")
    }

    /// Adds and removes a device that only this process can see. Nothing is played or selected.
    private func plugAndUnplug(while check: () async throws -> Void = {}) async throws {
        var device = AudioObjectID(kAudioObjectUnknown)
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "TrioRing Test Device",
            kAudioAggregateDeviceUIDKey: "com.willhsu.ring-a-bar.test." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: 1
        ]
        try #require(AudioHardwareCreateAggregateDevice(description as CFDictionary, &device) == noErr)
        defer { AudioHardwareDestroyAggregateDevice(device) }
        try await Task.sleep(for: .milliseconds(300))
        try await check()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRIORING_AUDIO_HARDWARE"] == "1"))
    func realDeviceChangesAreAnnounced() async throws {
        let monitor = AudioMonitor { _ in }
        var announcements = 0
        let counting = Task { for await _ in monitor.routeChanges() { announcements += 1 } }
        try await Task.sleep(for: .milliseconds(300))
        let idle = announcements
        try await plugAndUnplug { #expect(announcements == idle + 1, "One device is one change") }
        try await eventually { announcements == idle + 2 }
        counting.cancel()
        await counting.value
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRIORING_AUDIO_HARDWARE"] == "1"))
    func aReleasedListenerIsNotCalledAgain() async throws {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let devices = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var listener = AudioPropertyListener(devices, on: AudioObjectID(kAudioObjectSystemObject), queue: .main) {
            calls.withLock { $0 += 1 }
        }
        #expect(listener != nil)
        try await plugAndUnplug()
        try await Task.sleep(for: .milliseconds(300))
        let heard = calls.withLock { $0 }
        #expect(heard >= 2)
        listener = nil
        try await plugAndUnplug()
        try await Task.sleep(for: .milliseconds(300))
        #expect(calls.withLock { $0 } == heard)
    }

    @Test func aMissingPropertyHasNoListener() {
        let unknown = AudioObjectPropertyAddress(mSelector: 0x3F3F3F3F, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        #expect(AudioPropertyListener(unknown, on: AudioObjectID(kAudioObjectSystemObject), queue: .main) {} == nil)
    }
}
