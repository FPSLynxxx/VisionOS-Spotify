import SwiftUI

/// Native visionOS Spatial Audio Mode & Spotify Connect Device Picker popover.
struct DevicePickerView: View {
    @ObservedObject var model: SpotifyWebViewModel
    @State private var scanTimedOut = false
    @State private var scanEpoch = 0

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Section 1: visionOS Spatial Audio Output Mode
            VStack(alignment: .leading, spacing: 10) {
                Label("visionOS Audio Mode", systemImage: "waveform.and.person.filled")
                    .font(.headline.weight(.bold))

                HStack(spacing: 8) {
                    ForEach(SpotifyWebViewModel.AudioSpatialMode.allCases, id: \.self) { mode in
                        let selected = model.audioSpatialMode == mode
                        Button {
                            model.setAudioSpatialMode(mode)
                        } label: {
                            VStack(spacing: 5) {
                                Image(systemName: mode.icon)
                                    .font(.headline)
                                Text(mode.label)
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(selected ? Color.black : Color.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(selected ? spotifyGreen : Color.white.opacity(0.12))
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                }
            }

            Divider().overlay(Color.white.opacity(0.12))

            // Section 2: Spotify Connect Devices
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Spotify Connect", systemImage: "hifispeaker.2.fill")
                        .font(.headline.weight(.bold))
                    Spacer()
                    Button {
                        scanTimedOut = false
                        scanEpoch &+= 1
                        model.scanConnectDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }

                if model.playback.connectDevices.isEmpty {
                    VStack(spacing: 8) {
                        if scanTimedOut {
                            Image(systemName: "hifispeaker.2")
                                .font(.title3)
                                .foregroundStyle(Color.white.opacity(0.45))
                            Text("No Connect devices found")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.white.opacity(0.68))
                            Button("Scan Again") {
                                scanTimedOut = false
                                scanEpoch &+= 1
                                model.scanConnectDevices()
                            }
                            .buttonStyle(.bordered)
                        } else {
                            ProgressView().tint(.white)
                            Text("Scanning Connect devices…")
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.62))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 90)
                } else {
                    VStack(spacing: 6) {
                        ForEach(model.playback.connectDevices) { device in
                            Button {
                                model.selectConnectDevice(device.name)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: device.isActive ? "speaker.wave.2.fill" : "hifispeaker")
                                        .foregroundStyle(device.isActive ? spotifyGreen : Color.white.opacity(0.75))
                                        .frame(width: 24)
                                    Text(device.name)
                                        .font(.subheadline.weight(device.isActive ? .bold : .medium))
                                        .foregroundStyle(device.isActive ? spotifyGreen : Color.white)
                                        .lineLimit(1)
                                    Spacer()
                                    if device.isActive {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(spotifyGreen)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(device.isActive ? spotifyGreen.opacity(0.14) : Color.white.opacity(0.06))
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear {
            scanTimedOut = false
            scanEpoch &+= 1
            model.scanConnectDevices()
        }
        .task(id: scanEpoch) {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            if model.playback.connectDevices.isEmpty {
                scanTimedOut = true
            }
        }
    }
}
