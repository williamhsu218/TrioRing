import AppKit
import SwiftUI

private struct AudioDirectionControl: NSViewRepresentable {
    @Binding var selection: AudioDirection
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: AudioDirection.allCases.map(\.title),
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.select(_:))
        )
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(String(localized: "Audio direction"))
        control.setAccessibilityIdentifier("RingABar.audio.direction")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegment = selection == .output ? 0 : 1
        control.isEnabled = isEnabled
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<AudioDirection>

        init(selection: Binding<AudioDirection>) {
            self.selection = selection
        }

        @objc func select(_ sender: NSSegmentedControl) {
            let segment = sender.selectedSegment
            guard AudioDirection.allCases.indices.contains(segment) else { return }
            selection.wrappedValue = AudioDirection.allCases[segment]
        }
    }
}

/// The level next to a volume or gain slider. The slider itself reports it to VoiceOver.
struct AudioLevelText: View {
    /// Fits 100%, so that the slider keeps its length.
    static let width: CGFloat = 34
    let level: Double

    var body: some View {
        Text(level, format: .percent.precision(.fractionLength(0)))
            .font(.subheadline.monospacedDigit())
            .panelSecondaryText()
            .frame(minWidth: Self.width, alignment: .trailing)
            .accessibilityHidden(true)
    }
}

struct AudioPage<OutputControls: View>: View {
    let store: StatusStore
    let preferences: Preferences
    let monitor: AudioMonitor
    let picker: AudioDevicePicker
    let outputControls: OutputControls
    let height: PanelHeightReporter
    let navigationFocus: FocusState<PanelNavigationFocus?>.Binding
    let onBack: () -> Void
    let onOpenSettings: () -> Void
    let onOpenAppSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var direction: AudioDirection { store.audioDirection }

    var body: some View {
        @Bindable var store = store
        let spacing: CGFloat = 10
        let selectorHeight: CGFloat = 24
        return DetailPanel(height: height, headerHeight: PageHeader<EmptyView>.height + spacing + selectorHeight,
                           spacing: spacing, scrollContentID: direction.rawValue) {
            VStack(alignment: .leading, spacing: spacing) {
                PageHeader(title: "Audio", navigationFocus: navigationFocus, onBack: onBack) {
                    Button(action: onOpenAppSettings) {
                        DetailHeaderAction(symbol: "gearshape")
                    }
                    .buttonStyle(PanelActionStyle(cornerRadius: StatusPanel.summaryActionWidth / 2))
                    .help("TrioRing Audio Settings…")
                    .accessibilityLabel("TrioRing Audio Settings…")
                    .accessibilityIdentifier("RingABar.audio.appSettings")
                }
                AudioDirectionControl(selection: $store.audioDirection)
                    .frame(maxWidth: .infinity)
                    .frame(height: selectorHeight)
                    .disabled(picker.pendingID != nil || picker.inputMutePending)
            }
        } content: {
            audioContent
                .animation(PanelMotion.animation(reduceMotion: reduceMotion), value: direction)
        }
        .preference(key: PanelReadyLayoutKey.self, value: picker.routes != nil ? store.panelLayout : nil)
    }

    private var audioContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if direction == .output {
                if !store.audio.canSetVolume, store.audio.deviceID != nil {
                    Text("Volume controlled by device").font(.callout).panelSecondaryText()
                }
                outputControls
            } else if let mute = picker.inputMute {
                inputControls(mute)
                    .id(mute.uid)
            }

            if let routes = picker.routes {
                let devices = preferences.audioDevices(in: routes, for: direction)
                if direction == .input {
                    inputDeviceList(devices, current: routes.inputs.first { $0.id == routes.inputID }?.name)
                } else {
                    deviceList(devices, airPods: picker.airPodsOutput.flatMap { $0.deviceID == store.audio.deviceID ? $0 : nil })
                }
            } else {
                ProgressView("Reading audio devices…").controlSize(.small)
            }

            if picker.failedDirection == direction {
                Text("Could not switch audio device.").font(.subheadline).foregroundStyle(Color.red.onPanelGlass)
            }
            Divider()
            DetailSettingsLink("System Sound Settings…", id: "RingABar.audio.systemSettings", action: onOpenSettings)
        }
    }

    private func inputDeviceList(_ devices: [AudioRoute], current: String?) -> some View {
        let expanded = store.inputDevicesExpanded
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                store.inputDevicesExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Text("Input devices")
                    Spacer(minLength: 0)
                    if !expanded, let current {
                        Text(current)
                            .lineLimit(1)
                            .panelSecondaryText()
                    }
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                        .animation(PanelMotion.animation(reduceMotion: reduceMotion), value: expanded)
                        .accessibilityHidden(true)
                }
                .font(.callout)
                .padding(.horizontal, 7)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PanelActionStyle())
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            .accessibilityIdentifier("RingABar.audio.inputDisclosure")
            if expanded {
                deviceList(devices)
                    .transition(PanelMotion.disclosureTransition(reduceMotion: reduceMotion))
            }
        }
        .clipped()
        .animation(PanelMotion.animation(reduceMotion: reduceMotion), value: expanded)
    }

    @ViewBuilder private func deviceList(_ devices: [AudioRoute], airPods: AirPodsOutput? = nil) -> some View {
        if devices.isEmpty {
            Text("No available devices").font(.callout).panelSecondaryText()
        } else if devices.count <= 5 {
            deviceRows(devices, airPods: airPods)
        } else {
            ScrollViewReader { proxy in
                ScrollView { deviceRows(devices, airPods: airPods) }
                    .frame(height: 5 * AudioDeviceRows.rowHeight)
                    .background(StableScrollViewport())
                    // The listening modes belong to a row that can be further down the list.
                    .onChange(of: airPods?.deviceID, initial: true) { _, device in
                        if let device { proxy.scrollTo(device, anchor: .top) }
                    }
            }
        }
    }

    private func deviceRows(_ devices: [AudioRoute], airPods: AirPodsOutput?) -> some View {
        AudioDeviceRows(devices: devices, direction: direction, picker: picker, monitor: monitor,
                        inlineAirPods: airPods, isPanelVisible: store.panelVisible)
    }

    private func inputControls(_ mute: AudioInputMute) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                inputMuteButton(mute)
                if let gain = picker.inputGain, gain.uid == mute.uid, gain.canSet {
                    Slider(value: Binding(
                        get: { picker.displayedInputGain(gain) },
                        set: { picker.setInputGain($0, on: gain, using: monitor) }
                    ), in: 0...1) {
                        Text("Microphone gain")
                    }
                    .labelsHidden()
                    .tint(mute.state == .muted ? .secondary : .accentColor)
                    .disabled(picker.pendingID != nil)
                    .accessibilityIdentifier("RingABar.audio.inputGain")
                    AudioLevelText(level: picker.displayedInputGain(gain))
                } else {
                    Text("Microphone gain controlled by device")
                        .font(.subheadline)
                        .panelSecondaryText()
                        .accessibilityIdentifier("RingABar.audio.inputGainUnavailable")
                }
            }
            .foregroundStyle(.secondary)
            if picker.failedInputGain {
                Text("Could not change microphone gain.").font(.subheadline).foregroundStyle(Color.red.onPanelGlass)
            }
            if picker.failedInputMute {
                Text("Could not change microphone mute.").font(.subheadline).foregroundStyle(Color.red.onPanelGlass)
            }
        }
    }

    private func inputMuteButton(_ mute: AudioInputMute) -> some View {
        let action: LocalizedStringKey = mute.state == .muted ? "Unmute microphone" : "Mute microphone"
        let state: LocalizedStringKey = switch mute.state {
        case .muted: "Muted"
        case .unmuted: "Not muted"
        case .partial: "Partially muted"
        case nil: "Unavailable"
        }
        return Button { picker.toggleInputMute(using: monitor) } label: {
            ZStack {
                if picker.inputMutePending {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: mute.state == .muted ? "mic.slash.fill" : "mic.fill")
                        .foregroundStyle(mute.state == .muted ? Color.red.onPanelGlass : .secondary)
                    if mute.state == .partial {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 8, weight: .bold))
                            .offset(x: 7, y: -6)
                    }
                }
            }
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
            .accessibilityHidden(true)
        }
        .buttonStyle(PanelActionStyle())
        .disabled(!mute.canSet || picker.inputMutePending || picker.pendingID != nil)
        .help(mute.canSet ? Text(action) : Text("Microphone mute unavailable"))
        .accessibilityLabel(mute.canSet ? Text(action) : Text("Microphone mute unavailable"))
        .accessibilityValue(Text(state))
        .accessibilityIdentifier("RingABar.audio.inputMute")
    }
}
