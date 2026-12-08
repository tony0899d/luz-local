import Foundation
import Darwin
import Network

// MARK: - Erros

enum LampError: LocalizedError {
    case noWifi
    case socket
    case timeout
    case noToken
    case badIP
    case badResponse
    case device(String)

    var errorDescription: String? {
        switch self {
        case .noWifi: return "Conecte o iPhone ao Wi‑Fi da casa."
        case .socket: return "Não foi possível abrir a conexão de rede."
        case .timeout: return "A lâmpada não respondeu. Confira se ela está ligada na tomada e se o token está certo."
        case .noToken: return "Essa lâmpada precisa do token (32 caracteres) para ser controlada."
        case .badIP: return "Endereço IP inválido."
        case .badResponse: return "Resposta inesperada da lâmpada."
        case .device(let msg): return "A lâmpada recusou o comando: \(msg)"
        }
    }
}

// MARK: - Hex / IP

enum Hex {
    static func data(_ string: String) -> Data? {
        let clean = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
        var out = Data()
        var i = clean.startIndex
        while i < clean.endIndex {
            let j = clean.index(i, offsetBy: 2)
            guard let byte = UInt8(clean[i..<j], radix: 16) else { return nil }
            out.append(byte)
            i = j
        }
        return out
    }

    static func string(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

enum IPv4 {
    static func string(_ ip: UInt32) -> String {
        "\(ip >> 24 & 255).\(ip >> 16 & 255).\(ip >> 8 & 255).\(ip & 255)"
    }

    static func parse(_ string: String) -> UInt32? {
        let parts = string.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var ip: UInt32 = 0
        for part in parts {
            guard let byte = UInt8(part) else { return nil }
            ip = ip << 8 | UInt32(byte)
        }
        return ip
    }
}

enum Bytes {
    static func be16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
    static func be32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

    static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return data[start..<start + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }
}

// MARK: - Rede local do iPhone

struct LocalNetwork: Sendable {
    let ip: UInt32
    let mask: UInt32

    /// Endereço IPv4 e máscara da interface Wi‑Fi (en0).
    static func current() -> LocalNetwork? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            let ifa = entry.pointee
            if let addr = ifa.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET),
               String(cString: ifa.ifa_name) == "en0",
               let maskPtr = ifa.ifa_netmask {
                let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                let mask = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                return LocalNetwork(ip: ip, mask: mask)
            }
            cursor = ifa.ifa_next
        }
        return nil
    }

    /// Endereços a varrer. Redes maiores que /24 são limitadas ao /24 do iPhone.
    var hosts: [UInt32] {
        let effectiveMask = max(mask, 0xFFFF_FF00)
        let network = ip & effectiveMask
        let broadcast = network | ~effectiveMask
        guard broadcast > network + 1 else { return [] }
        return (network + 1..<broadcast).filter { $0 != ip }
    }
}

// MARK: - UDP (sockets BSD, só unicast: não precisa da permissão de multicast da Apple)

final class UDPSocket {
    private let fd: Int32

    init?() {
        let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { return nil }
        fd = s
    }

    deinit { close(fd) }

    @discardableResult
    func send(_ data: Data, to ip: UInt32, port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = ip.bigEndian
        let socketFD = fd
        let sent = data.withUnsafeBytes { buf -> Int in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(socketFD, buf.baseAddress, buf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == data.count
    }

    /// Espera até `timeout` segundos por um pacote. Devolve os dados e o IP de origem.
    func receive(timeout: TimeInterval) -> (data: Data, from: UInt32)? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ms = Int32(max(0, timeout * 1000))
        guard poll(&pfd, 1, ms) > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: 4096)
        var from = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let socketFD = fd
        let capacity = buffer.count
        let n = buffer.withUnsafeMutableBytes { buf -> Int in
            withUnsafeMutablePointer(to: &from) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(socketFD, buf.baseAddress, capacity, 0, sa, &len)
                }
            }
        }
        guard n > 0 else { return nil }
        return (Data(buffer[0..<n]), UInt32(bigEndian: from.sin_addr.s_addr))
    }
}

// MARK: - TCP (Network.framework)

/// Garante que a continuation seja retomada uma vez só (estado, timeout e resposta competem).
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

enum TCP {
    /// Conecta em host:port. Se `payload` for nil, só testa se a porta está aberta.
    static func request(host: String, port: UInt16, payload: Data?, timeout: TimeInterval) async throws -> Data? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw LampError.badIP }
        let queue = DispatchQueue(label: "tcp.\(host).\(port)")
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)

        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let finish: @Sendable (Result<Data?, Error>) -> Void = { result in
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(with: result)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let payload else { finish(.success(nil)); return }
                    connection.send(content: payload, completion: .contentProcessed { error in
                        if let error { finish(.failure(error)); return }
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, error in
                            if let data, !data.isEmpty {
                                finish(.success(data))
                            } else {
                                finish(.failure(error ?? LampError.badResponse))
                            }
                        }
                    })
                case .failed(let error), .waiting(let error):
                    finish(.failure(error))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.failure(LampError.timeout)) }
        }
    }

    static func isOpen(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        do {
            _ = try await request(host: host, port: port, payload: nil, timeout: timeout)
            return true
        } catch {
            return false
        }
    }
}
