// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import TrigITProtocols

/// Edit a draft. The old input keeps running until the operator explicitly
/// chooses a multicast flow and the LTC channel within it.
struct DanteRoutePicker: View {
    @EnvironmentObject private var model: ShowModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = DanteBrowser()
    @State private var advertised: DanteRoute?
    @State private var group: String
    @State private var interface: String?
    @State private var channels: Int
    @State private var channel: Int
    @State private var sampleRate: Int
    @State private var bits: Int
    let select: (DanteRoute) -> Void

    init(current: DanteRoute?, select: @escaping (DanteRoute) -> Void) {
        var bundle = current
        bundle?.channel = 0
        _advertised = State(initialValue: bundle?.name == nil ? nil : bundle)
        _group = State(initialValue: current?.flow.group ?? "")
        _interface = State(initialValue: current?.interface)
        _channels = State(initialValue: current?.flow.channels ?? 1)
        _channel = State(initialValue: current?.channel ?? 0)
        _sampleRate = State(initialValue: current?.flow.sampleRate ?? 48_000)
        _bits = State(initialValue: current?.flow.bits ?? 24)
        self.select = select
    }

    private var draft: DanteRoute? {
        guard let flow = advertised?.flow ?? DanteFlow(group: group.trimmingCharacters(in: .whitespacesAndNewlines),
                                                       channels: channels, sampleRate: sampleRate, bits: bits),
              (0..<flow.channels).contains(channel) else { return nil }
        return DanteRoute(flow: flow, interface: advertised?.interface ?? interface, channel: channel, name: advertised?.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Dante audio input").font(TrigType.sectionTitle)
            Footnote("Choose an existing Dante multicast flow. Create one on the transmitter in Dante Controller if needed.")
            GroupedBox {
                FormRow(label: "Flow") {
                    Picker("Flow", selection: $advertised) {
                        Text("Enter manually").tag(DanteRoute?.none)
                        if let advertised, !browser.routes.contains(advertised) {
                            Text("\(advertised.label) (saved)").tag(Optional(advertised))
                        }
                        ForEach(browser.routes, id: \.self) { route in
                            Text(route.label).tag(Optional(route))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 350)
                    .onChange(of: advertised) { _ in channel = 0 }
                }
                RowDivider()
                if let advertised {
                    FormRow(label: "Audio") {
                        Text("\(advertised.flow.channels) ch · \(String(advertised.flow.sampleRate)) Hz · \(advertised.flow.bits)-bit")
                    }
                } else {
                    manualSettings
                }
                RowDivider()
                FormRow(label: "LTC channel in flow") {
                    Picker("LTC channel in flow", selection: $channel) {
                        ForEach(0..<(advertised?.flow.channels ?? channels), id: \.self) {
                            Text("\($0 + 1)").tag($0)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 100)
                }
            }
            if let problem = browser.problem {
                Footnote(problem)
            } else if browser.routes.isEmpty {
                Footnote("No compatible flows discovered yet. Check the Ethernet connection or enter the flow manually.")
            } else if advertised == nil {
                Footnote("Dante multicast audio found. Open Flow to choose a transmitter and fill in its settings.")
            }
            HStack {
                if advertised == nil && draft == nil {
                    Footnote("Enter an address in 239.255.x.x.")
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use Input") {
                    if let draft { select(draft); dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft == nil || model.isShowLocked)
            }
        }
        .padding(24)
        .frame(width: 540)
    }

    @ViewBuilder private var manualSettings: some View {
        FormRow(label: "Network") {
            Picker("Network", selection: $interface) {
                Text("System default").tag(String?.none)
                if let interface, !model.networkInterfaces.contains(where: { $0.name == interface }) {
                    Text("\(interface) (not available)").tag(Optional(interface))
                }
                ForEach(model.networkInterfaces) { Text($0.label).tag(Optional($0.name)) }
            }
            .labelsHidden()
            .frame(width: 230)
        }
        RowDivider()
        FormRow(label: "Multicast address") {
            TextField("239.255.x.x", text: $group).font(TrigType.code).frame(width: 190)
        }
        RowDivider()
        FormRow(label: "Channels in flow") {
            Stepper("\(channels)", value: $channels, in: DanteFlow.channelCounts)
                .fixedSize()
                .onChange(of: channels) { channel = min(channel, $0 - 1) }
        }
        RowDivider()
        FormRow(label: "Audio") {
            Picker("Sample rate", selection: $sampleRate) {
                ForEach(DanteFlow.sampleRates, id: \.self) { Text("\(String($0)) Hz").tag($0) }
            }
            .labelsHidden()
            .frame(width: 144)
            Picker("Bit depth", selection: $bits) {
                ForEach(DanteFlow.bitDepths, id: \.self) { Text("\($0)-bit").tag($0) }
            }
            .labelsHidden()
            .frame(width: 100)
        }
    }
}
