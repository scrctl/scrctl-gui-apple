#if SCRCTL_XDB
import SwiftUI

struct XdbSetupView: View {
    let devices: [XdbDevice]
    let discoveryError: String?
    @Environment(\.dismiss) private var dismiss
    @State private var request: XdbSetupRequest?
    @State private var pin: String?
    @State private var status: String?
    @State private var finished = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set Up iPhone or iPad").font(.headline)
            Text("Unlock your device and open the Developer Mode pairing screen. Select Scrctl and enter the code shown here.")
            if let discoveryError { Text(discoveryError).foregroundStyle(.secondary) }
            if !finished {
                Button("Pair over Wi-Fi") { start(nil) }.disabled(request != nil)
                if !devices.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(devices) { device in
                                HStack {
                                    Text(device.name).lineLimit(1)
                                    Spacer()
                                    if device.isReady {
                                        Button("Prepare Developer Disk Image") { start(device) }
                                    } else if device.hasUSB {
                                        Button("Pair over USB") { start(device) }
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                    .disabled(request != nil)
                    Text("Preparation may download and mount a developer image on the selected device.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if let pin { Text(pin).font(.title.monospacedDigit()).privacySensitive() }
            if let status { Text(status).textSelection(.enabled) }
            HStack {
                if request != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(request == nil ? "Done" : "Cancel") { stop(); dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24).frame(width: 460)
        .onDisappear { stop() }
    }

    private func stop() {
        request?.cancel()
        request = nil
        pin = nil
    }

    private func start(_ device: XdbDevice?) {
        guard request == nil else { return }
        let prepare = device?.isReady == true
        var params: [String: Any] = [:]
        if let device { params["udid"] = device.id }
        if prepare {
            params["wifi"] = device?.hasUSB == true ? "" : "auto"
        } else {
            params["display_brand"] = "Scrctl"
            params["transport"] = device == nil ? "wifi" : "usb"
        }
        guard let data = try? JSONSerialization.data(withJSONObject: params) else { return }
        let parameters = String(decoding: data, as: UTF8.self)
        let operation = XdbSetupRequest { code in
            Task { @MainActor in if request != nil { pin = code } }
        }
        request = operation
        status = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try operation.run(method: prepare ? "ddi.prepare" : "pair", parameters: parameters)
                }.value
                guard request === operation else { return }
                status = String(localized: "Done. Close this window to refresh nearby devices.")
                finished = true
            } catch {
                guard request === operation else { return }
                status = error.localizedDescription
            }
            stop()
        }
    }
}
#endif
