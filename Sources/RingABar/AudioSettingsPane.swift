import SwiftUI

struct AudioSettingsPane: View {
    @Bindable var preferences: Preferences
    let monitor: AudioMonitor
    let isVisible: Bool
    @State var routes: AudioRoutes?
    @State private var direction: AudioDirection = .output

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsCard("Volume scrolling") {
                SettingsToggle(title: "Scroll to adjust output volume",
                               symbol: "speaker.wave.2.fill", tint: .cyan,
                               isOn: $preferences.scrollToAdjustVolume, id: "RingABar.settings.audio.scrollEnabled")
                SettingsRule()
                SettingsRow(title: "Scroll area", symbol: "rectangle.and.hand.point.up.left", tint: .cyan) {
                    Picker("Scroll area", selection: $preferences.scrollOnVolumeSliderOnly) {
                        Text("Entire panel").tag(false)
                        Text("Volume slider only").tag(true)
                    }
                    .labelsHidden()
                    .disabled(!preferences.scrollToAdjustVolume)
                    .accessibilityIdentifier("RingABar.settings.audio.scrollScope")
                }
                if preferences.scrollToAdjustVolume && !preferences.scrollOnVolumeSliderOnly {
                    SettingsNote(title: "Panel-wide scrolling can change volume outside the slider. Overflowing content still scrolls normally.")
                }
                SettingsRule()
                SettingsToggle(title: "Follow natural scroll direction",
                               symbol: "arrow.up.arrow.down", tint: .cyan,
                               isOn: $preferences.naturalVolumeScroll, id: "RingABar.settings.audio.naturalScroll")
                    .disabled(!preferences.scrollToAdjustVolume)
            }

            SettingsCard("Device order and visibility") {
                Picker("Audio direction", selection: $direction) {
                    ForEach(AudioDirection.allCases) { direction in Text(direction.title).tag(direction) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .buttonSizing(.flexible)
                .accessibilityIdentifier("RingABar.settings.audio.direction")
                .padding(.horizontal, 13)
                .padding(.vertical, 10)

                if let routes {
                    let devices = preferences.audioDevices(in: routes, for: direction, includeHidden: true)
                    if devices.isEmpty {
                        Text("No available devices").foregroundStyle(.secondary)
                            .padding(.horizontal, 13).padding(.bottom, 13)
                    }
                    ForEach(devices) { device in
                        if device.uid != devices.first?.uid { SettingsRule() }
                        deviceRow(device, routes: routes, first: devices.first?.uid, last: devices.last?.uid)
                    }
                    SettingsNote(title: "The current device remains visible.")
                } else {
                    ProgressView("Reading audio devices…").controlSize(.small)
                        .padding(.horizontal, 13).padding(.bottom, 13)
                }
            }
        }
        .task(id: isVisible) {
            guard isVisible else { return }
            let changes = monitor.routeChanges()
            routes = await monitor.routes()
            for await _ in changes { routes = await monitor.routes() }
        }
    }

    private func deviceRow(_ device: AudioRoute, routes: AudioRoutes, first: String?, last: String?) -> some View {
        SettingsRow(title: "\(device.name)", symbol: device.symbol, tint: .cyan) {
            if routes.selectedID(for: direction) == device.id {
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Current device")
            }
            Toggle(device.name, isOn: Binding(
                get: { !(preferences.hiddenAudio[direction]?.contains(device.uid) ?? false) },
                set: { preferences.setAudioDeviceVisible($0, uid: device.uid, direction: direction) }
            ))
            .toggleStyle(.switch).labelsHidden()
            .controlSize(.small)
            .accessibilityIdentifier("RingABar.settings.audio.visible.\(direction.rawValue).\(device.id)")
            moveButton(device, up: true, enabled: device.uid != first, routes: routes)
            moveButton(device, up: false, enabled: device.uid != last, routes: routes)
        }
        .lineLimit(1)
    }

    private func moveButton(_ device: AudioRoute, up: Bool, enabled: Bool, routes: AudioRoutes) -> some View {
        let title = up ? Text("Move \(device.name) up") : Text("Move \(device.name) down")
        return SettingsMoveButton(title: title, up: up, enabled: enabled,
                                  id: "RingABar.settings.audio.move.\(direction.rawValue).\(device.id).\(up ? "up" : "down")") {
            preferences.moveAudioDevice(device, by: up ? -1 : 1, in: routes, direction: direction)
        }
    }
}
