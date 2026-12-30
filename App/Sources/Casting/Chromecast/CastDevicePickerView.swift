import GoogleCast
import SwiftUI
import UIKit

/// SwiftUI wrapper around `GCKUICastButton` for standard Google Cast button rendering.
public struct CastButtonRepresentable: UIViewRepresentable {
    public var tintColor: UIColor?

    public init(tintColor: UIColor? = nil) {
        self.tintColor = tintColor
    }

    public func makeUIView(context: Context) -> GCKUICastButton {
        let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
        if let tintColor {
            button.tintColor = tintColor
        }
        return button
    }

    public func updateUIView(_ uiView: GCKUICastButton, context: Context) {
        if let tintColor {
            uiView.tintColor = tintColor
        }
    }
}

/// Custom SwiftUI Chromecast device picker sheet backed by `CastSessionCoordinator`.
public struct CastDevicePickerView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable public var coordinator: CastSessionCoordinator

    public init(coordinator: CastSessionCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        NavigationStack {
            List {
                if coordinator.isConnected {
                    activeSessionSection
                }

                availableDevicesSection

                if let lastError = coordinator.lastError, !lastError.isEmpty {
                    Section("Diagnostics") {
                        Text(lastError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Cast to Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        coordinator.startDiscovery()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh Cast Devices")
                }
            }
            .onAppear {
                coordinator.startDiscovery()
            }
            .onDisappear {
                coordinator.stopDiscovery()
            }
        }
    }

    @ViewBuilder
    private var activeSessionSection: some View {
        Section("Connected Receiver") {
            HStack {
                Image(systemName: "tv.and.hifispeaker.fill")
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(coordinator.connectedDeviceName ?? "Chromecast")
                        .font(.headline)
                    Text(coordinator.isProxyRunning ? "Local HTTP Proxy Active" : "Connected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Disconnect", role: .destructive) {
                    coordinator.disconnect(stopCasting: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(coordinator.deviceVolume) },
                            set: { coordinator.setVolume(Float($0)) }
                        ),
                        in: 0...1
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var availableDevicesSection: some View {
        Section("Available Cast Devices") {
            if coordinator.discoveredDevices.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Searching local Wi-Fi for Chromecast & Google TV devices...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else {
                ForEach(coordinator.discoveredDevices) { device in
                    Button {
                        coordinator.selectDevice(device)
                        dismiss()
                    } label: {
                        HStack {
                            Image(systemName: "hifispeaker.fill")
                                .foregroundStyle(.primary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.friendlyName)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                if let model = device.modelName, !model.isEmpty {
                                    Text(model)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if coordinator.isConnecting {
                                ProgressView()
                            } else if coordinator.connectedDeviceName == device.friendlyName && coordinator.isConnected {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }
        }
    }
}
