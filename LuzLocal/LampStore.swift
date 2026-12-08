import Foundation
import SwiftUI

struct Lamp: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String { deviceID }
    var deviceID: String
    var name: String
    var ip: String
    var token: String
    var yeelightLAN: Bool
    var model: String?
    var usesMiot: Bool?

    var protocolName: String {
        if yeelightLAN { return "Yeelight LAN (sem token)" }
        switch usesMiot {
        case .some(true): return "MIoT (com token)"
        case .some(false): return "miIO (com token)"
        case .none: return "miIO (ainda não testado)"
        }
    }
}

@MainActor
final class LampStore: ObservableObject {
    @Published private(set) var lamps: [Lamp] = []
    @Published private(set) var discovered: [DiscoveredDevice] = []
    @Published private(set) var states: [String: LampState] = [:]
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var scanning = false
    @Published private(set) var scanInfo: String?

    private let storageKey = "lamps.v1"

    init() {
        load()
        Task { await scan() }
    }

    // MARK: Descoberta

    func scan() async {
        guard !scanning else { return }
        guard let network = LocalNetwork.current() else {
            scanInfo = LampError.noWifi.errorDescription
            return
        }
        scanning = true
        scanInfo = "Procurando em \(network.hosts.count) endereços a partir de \(IPv4.string(network.ip))…"

        let found = await Scanner.scan(network: network)

        // Lâmpadas já salvas: atualiza o IP (o roteador pode ter trocado) e o modo Yeelight.
        var unsaved: [DiscoveredDevice] = []
        for device in found {
            if let index = lamps.firstIndex(where: { $0.deviceID == device.deviceID }) {
                lamps[index].ip = device.ip
                if device.yeelightLAN { lamps[index].yeelightLAN = true }
            } else {
                unsaved.append(device)
            }
        }
        discovered = unsaved
        save()

        scanning = false
        scanInfo = found.isEmpty
            ? "Nada encontrado. Na primeira vez, permita o acesso à rede local e procure de novo."
            : "\(found.count) aparelho(s) Xiaomi na rede. Seu iPhone: \(IPv4.string(network.ip))"

        for lamp in lamps { await perform(.status, on: lamp.id) }
    }

    // MARK: Lâmpadas salvas

    func add(_ device: DiscoveredDevice, name: String, token: String) {
        let lamp = Lamp(
            deviceID: device.deviceID,
            name: name.isEmpty ? "Lâmpada" : name,
            ip: device.ip,
            token: token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            yeelightLAN: device.yeelightLAN
        )
        lamps.append(lamp)
        discovered.removeAll { $0.deviceID == device.deviceID }
        save()
        Task { await perform(.status, on: lamp.id) }
    }

    func update(_ id: String, name: String, token: String, ip: String) {
        guard let index = lamps.firstIndex(where: { $0.id == id }) else { return }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleanToken != lamps[index].token || ip != lamps[index].ip {
            lamps[index].usesMiot = nil
            lamps[index].model = nil
        }
        lamps[index].name = name.isEmpty ? "Lâmpada" : name
        lamps[index].token = cleanToken
        lamps[index].ip = ip
        save()
        Task { await perform(.status, on: id) }
    }

    func remove(_ id: String) {
        lamps.removeAll { $0.id == id }
        states[id] = nil
        errors[id] = nil
        save()
        Task { await scan() }
    }

    func lamp(_ id: String) -> Lamp? { lamps.first { $0.id == id } }

    // MARK: Comandos

    func toggle(_ id: String) async {
        let isOn = states[id]?.isOn ?? false
        await perform(.power(!isOn), on: id)
    }

    func perform(_ command: LampCommand, on id: String) async {
        guard let lamp = self.lamp(id) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            let result = try await LampController.run(command, on: lamp)
            errors[id] = nil
            if let index = lamps.firstIndex(where: { $0.id == id }) {
                if let miot = result.usesMiot { lamps[index].usesMiot = miot }
                if let model = result.model { lamps[index].model = model }
                save()
            }
            switch command {
            case .status:
                if let state = result.state { states[id] = state }
            case .power(let on):
                states[id, default: LampState()].isOn = on
            case .brightness(let value):
                states[id, default: LampState()].brightness = value
                states[id, default: LampState()].isOn = true
            }
        } catch {
            errors[id] = error.localizedDescription
        }
    }

    // MARK: Persistência

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode([Lamp].self, from: data) else { return }
        lamps = saved
    }

    private func save() {
        if let data = try? JSONEncoder().encode(lamps) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}
