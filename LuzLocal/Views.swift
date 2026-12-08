import SwiftUI

@main
struct LuzLocalApp: App {
    @StateObject private var store = LampStore()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(store)
                .tint(.orange)
        }
    }
}

// MARK: - Início

struct HomeView: View {
    @EnvironmentObject private var store: LampStore
    @State private var adding: DiscoveredDevice?

    var body: some View {
        NavigationStack {
            List {
                if !store.lamps.isEmpty {
                    Section("Minhas lâmpadas") {
                        ForEach(store.lamps) { lamp in
                            NavigationLink(value: lamp.id) {
                                LampRow(lamp: lamp)
                            }
                        }
                    }
                }

                Section {
                    if store.discovered.isEmpty {
                        Text(store.scanning ? "Procurando…" : "Nenhum aparelho novo encontrado.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.discovered) { device in
                        Button { adding = device } label: {
                            DiscoveredRow(device: device)
                        }
                        .foregroundStyle(.primary)
                    }
                } header: {
                    HStack {
                        Text("Encontrados na rede")
                        Spacer()
                        if store.scanning { ProgressView() }
                    }
                } footer: {
                    if let info = store.scanInfo { Text(info) }
                }
            }
            .navigationTitle("Luz Local")
            .navigationDestination(for: String.self) { id in
                LampDetailView(lampID: id)
            }
            .toolbar {
                Button {
                    Task { await store.scan() }
                } label: {
                    Label("Procurar", systemImage: "arrow.clockwise")
                }
                .disabled(store.scanning)
            }
            .refreshable { await store.scan() }
            .sheet(item: $adding) { device in
                AddLampView(device: device)
            }
        }
    }
}

struct LampRow: View {
    @EnvironmentObject private var store: LampStore
    let lamp: Lamp

    var body: some View {
        let state = store.states[lamp.id]
        let isOn = state?.isOn ?? false
        HStack(spacing: 14) {
            Button {
                Task { await store.toggle(lamp.id) }
            } label: {
                Image(systemName: isOn ? "lightbulb.fill" : "lightbulb")
                    .font(.title2)
                    .foregroundStyle(isOn ? Color.orange : Color.secondary)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(isOn ? Color.orange.opacity(0.15) : Color.secondary.opacity(0.1)))
            }
            .buttonStyle(.borderless)
            .disabled(store.busy.contains(lamp.id))

            VStack(alignment: .leading, spacing: 2) {
                Text(lamp.name).font(.headline)
                Text(lamp.ip).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                if store.errors[lamp.id] != nil {
                    Text("Sem resposta").font(.caption).foregroundStyle(.red)
                } else if let state {
                    Text(state.isOn ? "Ligada · \(state.brightness)%" : "Desligada")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if store.busy.contains(lamp.id) { ProgressView() }
        }
        .padding(.vertical, 4)
    }
}

struct DiscoveredRow: View {
    let device: DiscoveredDevice

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title3)
                .foregroundStyle(.orange)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.ip).font(.headline.monospacedDigit())
                Text("ID \(device.deviceID)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if device.yeelightLAN {
                    Text("Controle LAN ativo, não precisa de token").font(.caption).foregroundStyle(.green)
                }
            }
            Spacer()
            Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(.orange)
        }
    }
}

// MARK: - Adicionar

struct AddLampView: View {
    @EnvironmentObject private var store: LampStore
    @Environment(\.dismiss) private var dismiss
    let device: DiscoveredDevice

    @State private var name = "Lâmpada"
    @State private var token = ""

    private var tokenOK: Bool {
        device.yeelightLAN || Hex.data(token)?.count == 16
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Aparelho") {
                    LabeledContent("IP", value: device.ip)
                    LabeledContent("ID", value: device.deviceID)
                }
                Section("Nome") {
                    TextField("Ex.: Quarto", text: $name)
                }
                Section {
                    TextField("32 caracteres (0-9, a-f)", text: $token, axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text(device.yeelightLAN ? "Token (opcional)" : "Token")
                } footer: {
                    Text(device.yeelightLAN
                         ? "Essa lâmpada aceita controle LAN Yeelight, então funciona sem token."
                         : "As lâmpadas Mi pedem um token para aceitar comandos. Pegue o seu com o “Xiaomi Cloud Tokens Extractor” no PC e confira se o ID bate com o de cima.")
                }
            }
            .navigationTitle("Adicionar lâmpada")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Adicionar") {
                        store.add(device, name: name, token: token)
                        dismiss()
                    }
                    .disabled(!tokenOK)
                }
            }
            .onAppear {
                if let hello = device.helloToken { token = hello }
            }
        }
    }
}

// MARK: - Detalhe

struct LampDetailView: View {
    @EnvironmentObject private var store: LampStore
    @Environment(\.dismiss) private var dismiss
    let lampID: String

    @State private var brightness: Double = 100
    @State private var editing = false

    var body: some View {
        if let lamp = store.lamp(lampID) {
            content(lamp)
        } else {
            Text("Lâmpada removida.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func content(_ lamp: Lamp) -> some View {
        let state = store.states[lamp.id] ?? LampState()
        let busy = store.busy.contains(lamp.id)

        List {
            Section {
                VStack(spacing: 18) {
                    Button {
                        Task { await store.toggle(lamp.id) }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(state.isOn
                                      ? Color.orange.opacity(0.25 + 0.6 * Double(state.brightness) / 100)
                                      : Color.secondary.opacity(0.12))
                                .frame(width: 168, height: 168)
                            Image(systemName: state.isOn ? "lightbulb.fill" : "lightbulb")
                                .font(.system(size: 64, weight: .regular))
                                .foregroundStyle(state.isOn ? Color.white : Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityLabel(state.isOn ? "Desligar" : "Ligar")

                    Text(busy ? "Enviando…" : (state.isOn ? "Ligada" : "Desligada"))
                        .font(.title3.weight(.semibold))

                    if let error = store.errors[lamp.id] {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }

            Section("Brilho · \(Int(brightness))%") {
                HStack {
                    Image(systemName: "sun.min")
                    Slider(value: $brightness, in: 1...100, step: 1, onEditingChanged: { isEditing in
                        if !isEditing {
                            Task { await store.perform(.brightness(Int(brightness)), on: lamp.id) }
                        }
                    })
                    Image(systemName: "sun.max.fill")
                }
                .foregroundStyle(.orange)
            }

            Section("Informações") {
                LabeledContent("IP", value: lamp.ip)
                LabeledContent("ID", value: lamp.deviceID)
                LabeledContent("Modelo", value: lamp.model ?? "—")
                LabeledContent("Protocolo", value: lamp.protocolName)
            }

            Section {
                Button("Editar nome, IP ou token") { editing = true }
                Button("Remover lâmpada", role: .destructive) {
                    store.remove(lamp.id)
                    dismiss()
                }
            }
        }
        .navigationTitle(lamp.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.perform(.status, on: lamp.id) }
        .task { await store.perform(.status, on: lamp.id) }
        .onAppear { brightness = Double(state.brightness) }
        .onChange(of: state.brightness) { newValue in brightness = Double(newValue) }
        .sheet(isPresented: $editing) {
            EditLampView(lamp: lamp)
        }
    }
}

struct EditLampView: View {
    @EnvironmentObject private var store: LampStore
    @Environment(\.dismiss) private var dismiss
    let lamp: Lamp

    @State private var name = ""
    @State private var token = ""
    @State private var ip = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Nome") { TextField("Nome", text: $name) }
                Section {
                    TextField("192.168.0.10", text: $ip)
                        .keyboardType(.decimalPad)
                        .font(.body.monospacedDigit())
                } header: {
                    Text("IP")
                } footer: {
                    Text("O IP é atualizado sozinho sempre que o app procura na rede.")
                }
                Section("Token") {
                    TextField("32 caracteres", text: $token, axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle("Editar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Salvar") {
                        store.update(lamp.id, name: name, token: token, ip: ip)
                        dismiss()
                    }
                    .disabled(IPv4.parse(ip) == nil)
                }
            }
            .onAppear {
                name = lamp.name
                token = lamp.token
                ip = lamp.ip
            }
        }
    }
}
