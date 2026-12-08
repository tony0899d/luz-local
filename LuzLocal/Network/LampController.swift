import Foundation

/// Controle local Yeelight (TCP 55443, JSON por linha). Não precisa de token,
/// mas só funciona se o "Controle LAN" estiver ativado na lâmpada.
enum Yeelight {
    static let port: UInt16 = 55443

    static func call(ip: String, method: String, params: [Any]) async throws -> [Any] {
        let id = Int.random(in: 1...9_999)
        let request: [String: Any] = ["id": id, "method": method, "params": params]
        var payload = try JSONSerialization.data(withJSONObject: request)
        payload.append(contentsOf: Array("\r\n".utf8))

        guard let data = try await TCP.request(host: ip, port: port, payload: payload, timeout: 3) else {
            throw LampError.badResponse
        }
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        for line in lines {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  (object["id"] as? Int) == id else { continue }
            if let error = object["error"] as? [String: Any] {
                throw LampError.device(error["message"] as? String ?? "erro")
            }
            return object["result"] as? [Any] ?? []
        }
        throw LampError.badResponse
    }
}

struct LampState: Codable, Equatable, Sendable {
    var isOn = false
    var brightness = 100
}

enum LampCommand: Sendable {
    case status
    case power(Bool)
    case brightness(Int)
}

struct CommandResult: Sendable {
    var state: LampState?
    var usesMiot: Bool?
    var model: String?
}

/// Escolhe o protocolo certo para cada lâmpada:
/// 1. Yeelight LAN, se a porta 55443 estiver aberta;
/// 2. miIO clássico (get_prop / set_power / set_bright);
/// 3. MIoT (get_properties / set_properties, siid 2), usado pelas lâmpadas Xiaomi mais novas.
enum LampController {
    static func run(_ command: LampCommand, on lamp: Lamp) async throws -> CommandResult {
        if lamp.yeelightLAN {
            return try await runYeelight(command, ip: lamp.ip)
        }
        guard let token = Hex.data(lamp.token), token.count == 16 else { throw LampError.noToken }
        guard let ip = IPv4.parse(lamp.ip) else { throw LampError.badIP }

        let client = MiioClient(ip: ip, token: token)
        let preferMiot = lamp.usesMiot
        let knownModel = lamp.model
        return try await Task.detached(priority: .userInitiated) { () throws -> CommandResult in
            try runMiio(command, client: client, preferMiot: preferMiot, knownModel: knownModel)
        }.value
    }

    // MARK: Yeelight

    private static func runYeelight(_ command: LampCommand, ip: String) async throws -> CommandResult {
        switch command {
        case .status:
            let r = try await Yeelight.call(ip: ip, method: "get_prop", params: ["power", "bright"])
            return CommandResult(state: parseLegacyStatus(r), usesMiot: nil, model: nil)
        case .power(let on):
            _ = try await Yeelight.call(ip: ip, method: "set_power", params: [on ? "on" : "off", "smooth", 300])
        case .brightness(let value):
            _ = try await Yeelight.call(ip: ip, method: "set_bright", params: [clamp(value), "smooth", 300])
        }
        return CommandResult()
    }

    // MARK: miIO / MIoT (síncrono, fora da main thread)

    private static func runMiio(_ command: LampCommand, client: MiioClient,
                                preferMiot: Bool?, knownModel: String?) throws -> CommandResult {
        // Primeira vez: miIO.info confirma o token e devolve o modelo.
        var model: String?
        if knownModel == nil || preferMiot == nil {
            let info = try client.call("miIO.info")
            model = (info as? [String: Any])?["model"] as? String
        }

        if preferMiot == true {
            var result = try runMiot(command, client)
            result.model = model
            return result
        }
        do {
            var result = try runLegacy(command, client)
            result.usesMiot = false
            result.model = model
            return result
        } catch LampError.device(_) where preferMiot == nil {
            return try fallbackToMiot(command, client, model: model)
        } catch LampError.timeout where preferMiot == nil {
            return try fallbackToMiot(command, client, model: model)
        }
    }

    private static func fallbackToMiot(_ command: LampCommand, _ client: MiioClient, model: String?) throws -> CommandResult {
        var result = try runMiot(command, client)
        result.usesMiot = true
        result.model = model
        return result
    }

    private static func runLegacy(_ command: LampCommand, _ client: MiioClient) throws -> CommandResult {
        switch command {
        case .status:
            let r = try client.call("get_prop", ["power", "bright"])
            guard let values = r as? [Any] else { throw LampError.badResponse }
            return CommandResult(state: parseLegacyStatus(values))
        case .power(let on):
            _ = try client.call("set_power", [on ? "on" : "off"])
        case .brightness(let value):
            _ = try client.call("set_bright", [clamp(value)])
        }
        return CommandResult()
    }

    private static func runMiot(_ command: LampCommand, _ client: MiioClient) throws -> CommandResult {
        switch command {
        case .status:
            let props: [Any] = [
                ["did": "power", "siid": 2, "piid": 1] as [String: Any],
                ["did": "bright", "siid": 2, "piid": 2] as [String: Any],
            ]
            let r = try client.call("get_properties", props)
            guard let items = r as? [[String: Any]] else { throw LampError.badResponse }
            var state = LampState()
            for item in items where (item["code"] as? Int ?? 0) == 0 {
                switch item["did"] as? String {
                case "power": state.isOn = item["value"] as? Bool ?? false
                case "bright": state.brightness = (item["value"] as? NSNumber)?.intValue ?? 100
                default: break
                }
            }
            return CommandResult(state: state)
        case .power(let on):
            let prop: [String: Any] = ["did": "power", "siid": 2, "piid": 1, "value": on]
            try checkMiotSet(client.call("set_properties", [prop]))
        case .brightness(let value):
            let prop: [String: Any] = ["did": "bright", "siid": 2, "piid": 2, "value": clamp(value)]
            try checkMiotSet(client.call("set_properties", [prop]))
        }
        return CommandResult()
    }

    private static func checkMiotSet(_ result: Any) throws {
        guard let items = result as? [[String: Any]] else { return }
        if let bad = items.first(where: { ($0["code"] as? Int ?? 0) != 0 }) {
            throw LampError.device("código \(bad["code"] as? Int ?? -1)")
        }
    }

    // MARK: Helpers

    private static func parseLegacyStatus(_ values: [Any]) -> LampState {
        var state = LampState()
        if let power = values.first as? String { state.isOn = power == "on" }
        if values.count > 1 {
            if let s = values[1] as? String, let b = Int(s) { state.brightness = b }
            else if let n = values[1] as? NSNumber { state.brightness = n.intValue }
        }
        return state
    }

    private static func clamp(_ value: Int) -> Int { min(100, max(1, value)) }
}
