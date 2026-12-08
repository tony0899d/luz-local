import Foundation
import CommonCrypto
import CryptoKit

/// Protocolo local miIO (UDP 54321), usado pelas lâmpadas Mi Smart LED.
///
/// Pacote: cabeçalho de 32 bytes + JSON cifrado com AES-128-CBC.
///   0x2131 | tamanho (2) | 0x00000000 | device id (4) | stamp (4) | checksum MD5 (16)
/// Chave = MD5(token), IV = MD5(chave + token).
enum Miio {
    static let port: UInt16 = 54321

    /// "Hello": qualquer aparelho Xiaomi Wi‑Fi responde com seu device id e stamp.
    static let hello: Data = {
        var d = Data([0x21, 0x31, 0x00, 0x20])
        d.append(Data(repeating: 0xFF, count: 28))
        return d
    }()

    struct HelloReply {
        let deviceID: UInt32
        let stamp: UInt32
        /// Só vem preenchido em aparelhos ainda não pareados; nos demais vem 00… ou ff….
        let token: Data
    }

    static func parseHello(_ data: Data) -> HelloReply? {
        guard data.count >= 32, data[data.startIndex] == 0x21, data[data.startIndex + 1] == 0x31 else { return nil }
        let token = data.subdata(in: data.startIndex + 16..<data.startIndex + 32)
        return HelloReply(
            deviceID: Bytes.readBE32(data, at: 8),
            stamp: Bytes.readBE32(data, at: 12),
            token: token
        )
    }

    static func isUsableToken(_ token: Data) -> Bool {
        token.count == 16 && !token.allSatisfy { $0 == 0x00 } && !token.allSatisfy { $0 == 0xFF }
    }

    static func md5(_ data: Data) -> Data { Data(Insecure.MD5.hash(data: data)) }

    static func aes(_ operation: Int, _ input: Data, key: Data, iv: Data) -> Data? {
        let outCapacity = input.count + kCCBlockSizeAES128
        var output = Data(count: outCapacity)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inp in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(operation),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count,
                                v.baseAddress,
                                inp.baseAddress, input.count,
                                out.baseAddress, outCapacity,
                                &moved)
                    }
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess) else { return nil }
        return output.prefix(moved)
    }
}

/// Cliente síncrono: chame sempre fora da thread principal.
struct MiioClient: Sendable {
    let ip: UInt32
    let token: Data

    private var key: Data { Miio.md5(token) }
    private var iv: Data { Miio.md5(key + token) }

    func call(_ method: String, _ params: [Any] = []) throws -> Any {
        guard let socket = UDPSocket() else { throw LampError.socket }

        // 1. Handshake: pega device id e stamp atuais.
        var reply: Miio.HelloReply?
        for _ in 0..<3 where reply == nil {
            socket.send(Miio.hello, to: ip, port: Miio.port)
            if let r = socket.receive(timeout: 1.0), r.from == ip {
                reply = Miio.parseHello(r.data)
            }
        }
        guard let hello = reply else { throw LampError.timeout }

        // 2. Comando cifrado.
        let requestID = Int.random(in: 1...9_999)
        let request: [String: Any] = ["id": requestID, "method": method, "params": params]
        let body = try JSONSerialization.data(withJSONObject: request)
        guard let packet = makePacket(deviceID: hello.deviceID, stamp: hello.stamp &+ 1, payload: body) else {
            throw LampError.noToken
        }

        for _ in 0..<2 {
            socket.send(packet, to: ip, port: Miio.port)
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline, let r = socket.receive(timeout: deadline.timeIntervalSinceNow) {
                guard r.from == ip, r.data.count > 32 else { continue }
                let encrypted = r.data.subdata(in: r.data.startIndex + 32..<r.data.endIndex)
                guard var plain = Miio.aes(kCCDecrypt, encrypted, key: key, iv: iv) else { continue }
                while plain.last == 0 { plain.removeLast() }
                guard let object = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any] else { continue }
                if let id = object["id"] as? Int, id != requestID { continue }
                if let error = object["error"] as? [String: Any] {
                    throw LampError.device(error["message"] as? String ?? "código \(error["code"] ?? "?")")
                }
                return object["result"] ?? NSNull()
            }
        }
        throw LampError.timeout
    }

    private func makePacket(deviceID: UInt32, stamp: UInt32, payload: Data) -> Data? {
        guard let encrypted = Miio.aes(kCCEncrypt, payload, key: key, iv: iv) else { return nil }
        var header = Data()
        header.append(Bytes.be16(0x2131))
        header.append(Bytes.be16(UInt16(32 + encrypted.count)))
        header.append(Bytes.be32(0))
        header.append(Bytes.be32(deviceID))
        header.append(Bytes.be32(stamp))
        let checksum = Miio.md5(header + token + encrypted)
        return header + checksum + encrypted
    }
}

// MARK: - Descoberta na rede

struct DiscoveredDevice: Identifiable, Hashable, Sendable {
    var id: String { deviceID }
    let deviceID: String      // decimal, igual ao "ID" mostrado pelo Xiaomi Cloud Tokens Extractor
    let ip: String
    let helloToken: String?   // só em aparelhos sem pareamento
    var yeelightLAN: Bool     // porta 55443 aberta = controle local Yeelight, sem token
}

enum Scanner {
    /// Manda o "hello" miIO para cada endereço da rede (unicast) e depois testa a porta Yeelight.
    static func scan(network: LocalNetwork) async -> [DiscoveredDevice] {
        let hosts = network.hosts
        let replies = await Task.detached(priority: .userInitiated) { () -> [DiscoveredDevice] in
            helloSweep(hosts: hosts)
        }.value

        return await withTaskGroup(of: DiscoveredDevice.self) { group in
            for device in replies {
                group.addTask {
                    var d = device
                    d.yeelightLAN = await TCP.isOpen(host: device.ip, port: Yeelight.port, timeout: 1.2)
                    return d
                }
            }
            var result: [DiscoveredDevice] = []
            for await d in group { result.append(d) }
            return result.sorted { (IPv4.parse($0.ip) ?? 0) < (IPv4.parse($1.ip) ?? 0) }
        }
    }

    private static func helloSweep(hosts: [UInt32]) -> [DiscoveredDevice] {
        guard let socket = UDPSocket() else { return [] }
        var found: [UInt32: DiscoveredDevice] = [:]

        for _ in 0..<2 {
            for host in hosts {
                socket.send(Miio.hello, to: host, port: Miio.port)
                usleep(1_500)
            }
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline, let r = socket.receive(timeout: deadline.timeIntervalSinceNow) {
                guard found[r.from] == nil, let hello = Miio.parseHello(r.data) else { continue }
                found[r.from] = DiscoveredDevice(
                    deviceID: String(hello.deviceID),
                    ip: IPv4.string(r.from),
                    helloToken: Miio.isUsableToken(hello.token) ? Hex.string(hello.token) : nil,
                    yeelightLAN: false
                )
            }
        }
        return Array(found.values)
    }
}
