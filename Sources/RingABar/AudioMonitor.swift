import AudioToolbox
import CoreAudio
import Foundation
import OSLog

final class AudioMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.willhsu.ring-a-bar.audio", qos: .userInitiated)
    private let onChange: @Sendable (AudioStatus) -> Void
    private let logger = Logger(subsystem: "com.willhsu.ring-a-bar", category: "Audio")
    private let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private let outputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private let nameAddress = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private let transportAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private let modelUIDAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyModelUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private let volumeAddresses = [
        AudioObjectPropertyAddress(output: kAudioDevicePropertyVolumeScalar),
        AudioObjectPropertyAddress(output: kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
    ]
    private let muteAddress = AudioObjectPropertyAddress(output: kAudioDevicePropertyMute)
    // Runtime-only CoreAudio selectors shared with Status Trio.
    private let listeningModeAddress = AudioObjectPropertyAddress(
        mSelector: 0x6C73_746D, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )
    private let listeningSupportAddress = AudioObjectPropertyAddress(
        mSelector: 0x6C73_6D73, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )
    private let appleAudioAddress = AudioObjectPropertyAddress(
        mSelector: 0x6961_6170, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )

    // All listeners and CoreAudio calls are confined to the serial audio queue.
    private var systemListener: AudioPropertyListener?
    private var observedDevice: AudioDeviceID?
    private var deviceListeners: [AudioPropertyListener] = []
    private var controlFailed = false

    init(onChange: @escaping @Sendable (AudioStatus) -> Void) {
        self.onChange = onChange
    }

    func start() {
        queue.async {
            self.systemListener = self.statusListener(self.outputAddress, on: self.systemObject)
            self.publish()
        }
    }

    func stop() {
        queue.async {
            self.observeDevice(nil)
            self.systemListener = nil
        }
    }

    func refresh() {
        queue.async { self.publish() }
    }

    /// Returns after the device accepted or rejected the level and the new state was published.
    func setVolume(_ value: Double, on device: AudioDeviceID) async {
        guard value.isFinite else { return }
        await withCheckedContinuation { continuation in
            queue.async {
                self.applyVolume(min(max(value, 0), 1), on: device)
                self.publish()
                continuation.resume()
            }
        }
    }

    private func applyVolume(_ level: Double, on device: AudioDeviceID) {
        guard defaultDevice() == device,
              let address = volumeControl(on: device).writableAddress,
              defaultDevice() == device else { return }
        guard write(Float32(level), to: address, on: device) else {
            controlFailed = true
            return
        }
        // Set the level first so unmuting never plays at the previous one.
        let unmutes = Self.unmutes(atLevel: level, muted: readMuted(on: device),
                                   canMute: isSettable(muteAddress, on: device))
        controlFailed = unmutes && !write(UInt32(0), to: muteAddress, on: device)
    }

    /// Like the system volume keys, choosing an audible level ends mute.
    static func unmutes(atLevel level: Double, muted: Bool?, canMute: Bool) -> Bool {
        level > 0 && muted == true && canMute
    }

    private func readMuted(on device: AudioDeviceID) -> Bool? {
        read(UInt32(0), at: muteAddress, on: device).map { $0 != 0 }
    }

    func setMuted(_ muted: Bool, on device: AudioDeviceID) {
        queue.async {
            defer { self.publish() }
            guard self.defaultDevice() == device,
                  self.isSettable(self.muteAddress, on: device) else { return }
            self.controlFailed = !self.write(UInt32(muted ? 1 : 0), to: self.muteAddress, on: device)
        }
    }

    func dismissErrors() {
        queue.async {
            guard self.controlFailed else { return }
            self.controlFailed = false
            self.publish()
        }
    }

    private func defaultDevice() -> AudioDeviceID? {
        defaultDevice(for: .output)
    }

    private func defaultAddress(for direction: AudioDirection) -> AudioObjectPropertyAddress {
        if direction == .output { return outputAddress }
        return AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func defaultDevice(for direction: AudioDirection) -> AudioDeviceID? {
        let device = read(AudioDeviceID(kAudioObjectUnknown), at: defaultAddress(for: direction), on: systemObject)
        return device == kAudioObjectUnknown ? nil : device
    }

    func routes() async -> AudioRoutes {
        await withCheckedContinuation { continuation in
            queue.async {
                let devices = self.audioDevices()
                let input = self.defaultDevice(for: .input)
                let output = self.defaultDevice(for: .output)
                continuation.resume(returning: AudioRoutes(
                    outputs: self.routes(from: devices, direction: .output),
                    inputs: self.routes(from: devices, direction: .input),
                    outputID: output,
                    inputID: input,
                    inputGain: self.readInputGain(on: input),
                    inputMute: self.readInputMute(on: input),
                    airPodsOutput: output.flatMap(self.readAirPodsOutput)
                ))
            }
        }
    }

    /// Announces that something `routes()` reports may have changed, until the caller stops listening.
    /// Read `routes()` after calling this, so a change in between is announced too.
    func routeChanges() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let watch = RouteWatch(continuation)
            continuation.onTermination = { _ in self.queue.async { self.stop(watch) } }
            queue.async { self.start(watch) }
        }
    }

    /// Confined to the audio queue.
    private final class RouteWatch: @unchecked Sendable {
        let changes: AsyncStream<Void>.Continuation
        var active = true
        var system: [AudioPropertyListener] = []
        var devices: (input: AudioDeviceID?, output: AudioDeviceID?) = (nil, nil)
        var observed: [AudioPropertyListener] = []
        var announcing = false
        var listeningMode: UInt32?
        var modeTimer: DispatchSourceTimer?

        init(_ changes: AsyncStream<Void>.Continuation) { self.changes = changes }
    }

    private func start(_ watch: RouteWatch) {
        let devices = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        watch.system = [devices, defaultAddress(for: .output), defaultAddress(for: .input)].compactMap {
            routeListener($0, on: systemObject, for: watch)
        }
        observeDefaultDevices(watch)
        // The earbuds can change the mode themselves, and CoreAudio does not document a
        // notification for it. Read that single value instead of every device.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self, weak watch] in
            guard let self, let watch, self.listeningMode(on: watch.devices.output) != watch.listeningMode else { return }
            self.announce(watch)
        }
        timer.activate()
        watch.modeTimer = timer
    }

    private func stop(_ watch: RouteWatch) {
        watch.active = false
        watch.modeTimer?.cancel()
        watch.modeTimer = nil
        watch.system = []
        watch.observed = []
    }

    /// Plugging in one device sends several notifications, and dragging the gain one per step.
    private func announce(_ watch: RouteWatch) {
        guard watch.active, !watch.announcing else { return }
        watch.announcing = true
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            watch.announcing = false
            guard let self, watch.active else { return }
            self.observeDefaultDevices(watch)
            watch.changes.yield()
        }
    }

    private func observeDefaultDevices(_ watch: RouteWatch) {
        let input = defaultDevice(for: .input), output = defaultDevice(for: .output)
        watch.listeningMode = listeningMode(on: output)
        guard watch.devices != (input, output) else { return }
        watch.devices = (input, output)
        var wanted: [(device: AudioDeviceID, address: AudioObjectPropertyAddress)] = []
        if let input {
            for selector in [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute] {
                for element in 0...AudioObjectPropertyElement(inputChannelCount(on: input)) {
                    wanted.append((input, .init(mSelector: selector, mScope: kAudioObjectPropertyScopeInput, mElement: element)))
                }
            }
        }
        if let output { wanted += [(output, listeningModeAddress), (output, listeningSupportAddress)] }
        watch.observed = wanted.compactMap { routeListener($0.address, on: $0.device, for: watch) }
    }

    private func routeListener(_ address: AudioObjectPropertyAddress, on object: AudioObjectID,
                               for watch: RouteWatch) -> AudioPropertyListener? {
        AudioPropertyListener(address, on: object, queue: queue) { [weak self, weak watch] in
            guard let self, let watch else { return }
            self.announce(watch)
        }
    }

    private func listeningMode(on device: AudioDeviceID?) -> UInt32? {
        device.flatMap { read(UInt32(0), at: listeningModeAddress, on: $0) }
    }

    private func readAirPodsOutput(_ device: AudioDeviceID) -> AirPodsOutput? {
        let transport = read(UInt32(0), at: transportAddress, on: device)
        guard transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
              read(UInt32(0), at: appleAudioAddress, on: device) == 1,
              let uid = deviceUID(device),
              let raw = read(UInt32(0), at: listeningModeAddress, on: device),
              let mask = read(UInt32(0), at: listeningSupportAddress, on: device),
              isSettable(listeningModeAddress, on: device) else { return nil }
        let modes = AirPodsListeningMode.allCases.filter { mask & $0.supportBit != 0 }
        guard modes.count >= 2 else { return nil }
        return AirPodsOutput(deviceID: device, uid: uid, currentMode: AirPodsListeningMode(rawValue: raw),
                             supportedModes: modes)
    }

    func setAirPodsListeningMode(_ mode: AirPodsListeningMode, on target: AirPodsOutput) async -> Bool {
        let accepted: Bool = await withCheckedContinuation { continuation in
            queue.async {
                guard self.defaultDevice() == target.deviceID,
                      let output = self.readAirPodsOutput(target.deviceID), output.uid == target.uid,
                      output.supportedModes.contains(mode), self.defaultDevice() == target.deviceID else {
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: self.write(mode.rawValue, to: self.listeningModeAddress, on: target.deviceID))
            }
        }
        guard accepted else { return false }
        for _ in 0..<16 {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return false }
            let observed: UInt32? = await withCheckedContinuation { continuation in
                queue.async {
                    let matches = self.defaultDevice() == target.deviceID && self.deviceUID(target.deviceID) == target.uid
                    continuation.resume(returning: matches
                        ? self.read(UInt32(0), at: self.listeningModeAddress, on: target.deviceID) : nil)
                }
            }
            guard let observed else { return false }
            if observed == mode.rawValue { return true }
        }
        return false
    }

    func setInputGain(_ value: Double, on target: AudioInputGain) async -> (accepted: Bool, gain: AudioInputGain?) {
        await withCheckedContinuation { continuation in
            queue.async {
                let device = target.deviceID
                let matchesTarget = {
                    self.defaultDevice(for: .input) == device && self.deviceUID(device) == target.uid
                }
                var accepted = false
                if value.isFinite, matchesTarget(), self.supports(device, direction: .input) {
                    let plan = self.inputGainControl(on: device)
                    let scalar = Float32(min(max(value, 0), 1))
                    var updated: [(AudioObjectPropertyAddress, Float32)] = []
                    for (address, old) in plan.writes {
                        guard matchesTarget(), self.write(scalar, to: address, on: device) else { break }
                        updated.append((address, old))
                    }
                    accepted = !plan.writes.isEmpty && updated.count == plan.writes.count
                    if !accepted {
                        for (address, old) in updated.reversed() {
                            guard matchesTarget() else { break }
                            if self.read(Float32(0), at: address, on: device) == scalar {
                                _ = self.write(old, to: address, on: device)
                            }
                        }
                    }
                }
                continuation.resume(returning: (accepted, self.readInputGain(on: self.defaultDevice(for: .input))))
            }
        }
    }

    private func readInputGain(on device: AudioDeviceID?) -> AudioInputGain? {
        guard let device, let uid = deviceUID(device) else { return nil }
        let control = inputGainControl(on: device)
        return AudioInputGain(deviceID: device, uid: uid, value: control.value, canSet: !control.writes.isEmpty)
    }

    func setInputMuted(_ muted: Bool, on target: AudioInputMute) async -> (accepted: Bool, mute: AudioInputMute?) {
        await withCheckedContinuation { continuation in
            queue.async {
                let accepted = self.applyInputMute(muted, on: target)
                continuation.resume(returning: (accepted, self.readInputMute(on: self.defaultDevice(for: .input))))
            }
        }
    }

    private func applyInputMute(_ muted: Bool, on target: AudioInputMute) -> Bool {
        let device = target.deviceID
        let sameDevice = { self.deviceUID(device) == target.uid }
        let isCurrent = { self.defaultDevice(for: .input) == device && sameDevice() }
        guard isCurrent(), supports(device, direction: .input) else { return false }

        let changes = inputMuteControl(on: device).writes
        let value: UInt32 = muted ? 1 : 0
        guard !changes.isEmpty else { return false }
        var updated: [(AudioObjectPropertyAddress, UInt32)] = []
        for (address, original) in changes {
            guard isCurrent(), original == value || write(value, to: address, on: device) else { break }
            updated.append((address, original))
        }
        if updated.count == changes.count,
           changes.allSatisfy({ read(UInt32(0), at: $0.0, on: device) == value }),
           isCurrent() { return true }

        // A failed mute must not reopen channels that were just silenced.
        // A failed unmute restores only the channels this request changed.
        guard !muted else { return false }
        for (address, original) in updated.reversed() where original != value {
            guard sameDevice() else { break }
            if read(UInt32(0), at: address, on: device) == value {
                _ = write(original, to: address, on: device)
            }
        }
        return false
    }

    private func readInputMute(on device: AudioDeviceID?) -> AudioInputMute? {
        guard let device, let uid = deviceUID(device) else { return nil }
        let control = inputMuteControl(on: device)
        return AudioInputMute(deviceID: device, uid: uid, state: control.state, canSet: !control.writes.isEmpty)
    }

    private func inputMuteControl(on device: AudioDeviceID)
        -> (state: AudioInputMuteState?, writes: [(AudioObjectPropertyAddress, UInt32)]) {
        func address(_ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
            .init(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeInput, mElement: element)
        }
        func readValue(_ address: AudioObjectPropertyAddress) -> UInt32? {
            guard let value = read(UInt32(0), at: address, on: device), value <= 1 else { return nil }
            return value
        }

        let main = address(kAudioObjectPropertyElementMain)
        let mainValue = readValue(main)
        let mainState: AudioInputMuteState? = mainValue.map { $0 == 1 ? .muted : .unmuted }
        if let mainValue, isSettable(main, on: device) { return (mainState, [(main, mainValue)]) }

        let count = inputChannelCount(on: device)
        guard count > 0 else { return (mainState, []) }
        let channels = (1...count).map { address(AudioObjectPropertyElement($0)) }
        let values = channels.compactMap(readValue)
        guard values.count == count else { return (mainState, []) }
        let mutedChannels = values.reduce(UInt32(0), +)
        let state: AudioInputMuteState = mutedChannels == 0 ? .unmuted : (mutedChannels == UInt32(count) ? .muted : .partial)
        if channels.allSatisfy({ isSettable($0, on: device) }) { return (state, Array(zip(channels, values))) }
        return (mainState ?? state, [])
    }

    private func inputGainControl(on device: AudioDeviceID)
        -> (value: Double?, writes: [(AudioObjectPropertyAddress, Float32)]) {
        func address(_ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
            .init(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeInput, mElement: element)
        }
        func scalar(at address: AudioObjectPropertyAddress) -> Float32? {
            guard let value = read(Float32(0), at: address, on: device), (0...1).contains(value) else { return nil }
            return value
        }
        let main = address(kAudioObjectPropertyElementMain)
        let mainScalar = scalar(at: main)
        if let mainScalar, isSettable(main, on: device) { return (Double(mainScalar), [(main, mainScalar)]) }

        let count = inputChannelCount(on: device)
        guard count > 0 else { return (mainScalar.map(Double.init), []) }
        let channels = (1...count).map { address(AudioObjectPropertyElement($0)) }
        let values = channels.compactMap { scalar(at: $0) }
        guard values.count == count else { return (mainScalar.map(Double.init), []) }
        let average = values.reduce(0.0) { $0 + Double($1) } / Double(count)
        if channels.allSatisfy({ isSettable($0, on: device) }) {
            return (average, Array(zip(channels, values)))
        }
        return (mainScalar.map(Double.init) ?? average, [])
    }

    private func inputChannelCount(on device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size, size < 65_536 else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let list = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        let maxBuffers = 1 + (Int(size) - MemoryLayout<AudioBufferList>.size) / MemoryLayout<AudioBuffer>.stride
        guard list.pointee.mNumberBuffers <= maxBuffers else { return 0 }
        let count = UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
        return count <= 128 ? count : 0
    }

    func select(_ route: AudioRoute, direction: AudioDirection) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.audioDevices().contains(route.id),
                      self.deviceUID(route.id) == route.uid,
                      self.supports(route.id, direction: direction) else {
                    continuation.resume(returning: false)
                    return
                }
                if self.defaultDevice(for: direction) == route.id {
                    continuation.resume(returning: true)
                    return
                }
                let address = self.defaultAddress(for: direction)
                let accepted = self.isSettable(address, on: self.systemObject)
                    && self.write(route.id, to: address, on: self.systemObject)
                if direction == .output { self.publish() }
                continuation.resume(returning: accepted)
            }
        }
    }

    private func audioDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr,
              size > 0, size.isMultiple(of: stride) else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size / stride))
        let result = devices.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, bytes.baseAddress!)
        }
        guard result == noErr, size.isMultiple(of: stride) else { return [] }
        return Array(devices.prefix(Int(size / stride)))
    }

    private func routes(from devices: [AudioDeviceID], direction: AudioDirection) -> [AudioRoute] {
        devices.compactMap { device in
            guard supports(device, direction: direction), let uid = deviceUID(device),
                  let name = deviceName(device) else { return nil }
            let transport = read(UInt32(0), at: transportAddress, on: device)
            return AudioRoute(id: device, uid: uid, name: name,
                              symbol: direction == .output ? deviceSymbol(for: device, transport: transport) : "mic")
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func supports(_ device: AudioDeviceID, direction: AudioDirection) -> Bool {
        let scope = direction == .output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput
        var streams = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain
        )
        let eligible = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceCanBeDefaultDevice, mScope: scope, mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size) == noErr && size > 0
            && read(UInt32(0), at: eligible, on: device) != 0
    }

    private func deviceUID(_ device: AudioDeviceID) -> String? {
        let address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return read(nil as Unmanaged<CFString>?, at: address, on: device)
            .flatMap { $0 }.map { $0.takeRetainedValue() as String }
    }

    private func deviceName(_ device: AudioDeviceID) -> String? {
        read(nil as Unmanaged<CFString>?, at: nameAddress, on: device)
            .flatMap { $0 }.map { $0.takeRetainedValue() as String }
    }

    private func volumeControl(on device: AudioDeviceID) -> (value: Double?, writableAddress: AudioObjectPropertyAddress?) {
        var readableValue: Double?
        var writableAddress: AudioObjectPropertyAddress?
        for address in volumeAddresses {
            let writable = isSettable(address, on: device)
            if writable && writableAddress == nil {
                writableAddress = address
            }
            guard let scalar = read(Float32(0), at: address, on: device),
                  scalar.isFinite, (0...1).contains(scalar) else { continue }
            if writable {
                return (Double(scalar), address)
            }
            if readableValue == nil {
                readableValue = Double(scalar)
            }
        }
        return (readableValue, writableAddress)
    }

    private func publish() {
        let device = defaultDevice()
        observeDevice(device)
        guard let device else {
            onChange(AudioStatus())
            return
        }

        let name = deviceName(device)
        let volume = volumeControl(on: device)
        let muted = readMuted(on: device)
        guard defaultDevice() == device else { return }

        let transport = read(UInt32(0), at: transportAddress, on: device)
        onChange(AudioStatus(
            deviceID: device,
            deviceName: name,
            volume: volume.value,
            muted: muted,
            canSetVolume: volume.writableAddress != nil,
            canMute: muted != nil && isSettable(muteAddress, on: device),
            controlFailed: controlFailed,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
            deviceSymbol: deviceSymbol(for: device, transport: transport)
        ))
    }

    private func deviceSymbol(for device: AudioDeviceID, transport: UInt32?) -> String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            let model = read(nil as Unmanaged<CFString>?, at: modelUIDAddress, on: device)
                .flatMap { $0 }.map { $0.takeRetainedValue() as String }
            return AirPodsOutput.symbol(forModelUID: model) ?? "headphones"
        case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
        default: return "speaker.wave.2.fill"
        }
    }

    private func observeDevice(_ device: AudioDeviceID?) {
        guard device != observedDevice else { return }
        deviceListeners = []
        observedDevice = device
        controlFailed = false
        if let device {
            deviceListeners = (volumeAddresses + [muteAddress, nameAddress]).compactMap {
                statusListener($0, on: device)
            }
        }
    }

    private func read<Value>(_ initial: Value, at address: AudioObjectPropertyAddress, on device: AudioObjectID) -> Value? {
        var address = address
        var value = initial
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0)
        }
        return status == noErr && size == MemoryLayout<Value>.size ? value : nil
    }

    private func isSettable(_ address: AudioObjectPropertyAddress, on device: AudioObjectID) -> Bool {
        var address = address
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    private func write<Value>(_ value: Value, to address: AudioObjectPropertyAddress, on device: AudioObjectID) -> Bool {
        var address = address
        var value = value
        let size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(device, &address, 0, nil, size, $0)
        }
        if status != noErr {
            logger.error("Audio control write failed (OSStatus \(status, privacy: .public))")
        }
        return status == noErr
    }

    private func statusListener(_ address: AudioObjectPropertyAddress, on object: AudioObjectID) -> AudioPropertyListener? {
        AudioPropertyListener(address, on: object, queue: queue) { [weak self] in self?.publish() }
    }
}

private extension AudioObjectPropertyAddress {
    init(output selector: AudioObjectPropertySelector) {
        self.init(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
