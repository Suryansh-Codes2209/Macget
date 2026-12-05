import Foundation
import Network
import OSLog

/// Whether peers outside the router can reach aria2's listen port. Surfaced on
/// torrent snapshots so the UI can say "Port closed — fewer peers".
enum TorrentPortStatus: String, Sendable, Codable, Equatable {
    /// The router forwarded the listen port (TCP and UDP) via NAT-PMP.
    case open
    /// Mapping was attempted and failed: no gateway, no NAT-PMP answer, an
    /// error result, or a different external port than aria2 can announce.
    case closedNoMapping
    /// Not attempted (auto port mapping off) or not yet known.
    case unknown
}

/// NAT-PMP (RFC 6886) wire format. Pure, so every branch is unit-tested.
///
/// PCP (RFC 6887) is not spoken. A PCP-only router answers a NAT-PMP request
/// with version 2 and `UNSUPP_VERSION`; that decodes as
/// `DecodeError.unsupportedVersion(2)` and the port is reported closed.
enum NATPMP {
    static let serverPort: UInt16 = 5351
    /// Lifetime MacGet asks for; RFC 6886 recommends 7200 s.
    static let requestedLifetime: UInt32 = 7200

    enum MappingProtocol: UInt8, Sendable, Hashable {
        case udp = 1
        case tcp = 2
    }

    struct MappingResponse: Equatable, Sendable {
        let proto: MappingProtocol
        let resultCode: UInt16
        let epoch: UInt32
        let internalPort: UInt16
        let externalPort: UInt16
        let lifetime: UInt32
    }

    enum DecodeError: Error, Equatable {
        case tooShort
        case unsupportedVersion(UInt8)
        case unexpectedOpcode(UInt8)
    }

    /// A map request (RFC 6886 §3.3). Lifetime 0 with external port 0 deletes.
    static func mappingRequest(_ proto: MappingProtocol, internalPort: UInt16, externalPort: UInt16, lifetime: UInt32) -> Data {
        var bytes: [UInt8] = [0, proto.rawValue, 0, 0]
        bytes += be16(internalPort) + be16(externalPort) + be32(lifetime)
        return Data(bytes)
    }

    static func parseMappingResponse(_ data: Data) throws -> MappingResponse {
        let b = [UInt8](data)
        guard b.count >= 2 else { throw DecodeError.tooShort }
        guard b[0] == 0 else { throw DecodeError.unsupportedVersion(b[0]) }
        guard b.count >= 16 else { throw DecodeError.tooShort }
        guard b[1] >= 128, let proto = MappingProtocol(rawValue: b[1] - 128) else {
            throw DecodeError.unexpectedOpcode(b[1])
        }
        return MappingResponse(
            proto: proto,
            resultCode: u16(b, 2),
            epoch: u32(b, 4),
            internalPort: u16(b, 8),
            externalPort: u16(b, 10),
            lifetime: u32(b, 12)
        )
    }

    /// Renew at half the granted lifetime (RFC 6886 §3.3), never sooner than 1 s.
    static func renewalDelay(lifetime: UInt32) -> TimeInterval {
        max(1, TimeInterval(lifetime) / 2)
    }

    /// The IPv4 default gateway from `route -n get default` output, or nil.
    static func parseDefaultGateway(routeOutput: String) -> String? {
        for line in routeOutput.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts[0] == "gateway" else { continue }
            let value = parts[1]
            // An interface-scoped default (e.g. a VPN's `utun3`) has no router to ask.
            let octets = value.split(separator: ".")
            guard octets.count == 4, octets.allSatisfy({ UInt8($0) != nil }) else { return nil }
            return value
        }
        return nil
    }

    private static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }
}

/// The network seam: send one NAT-PMP datagram to the gateway, return the reply.
protocol PortMappingTransport: Sendable {
    func exchange(_ request: Data, gateway: String) async throws -> Data
}

/// Keeps aria2's listen port forwarded on the router for as long as the daemon
/// runs: maps TCP and UDP, renews at half the granted lifetime, deletes both
/// on shutdown.
actor PortMapper {
    static let shared = PortMapper(transport: UDPPortMappingTransport(), gateway: { await DefaultGateway.lookup() })

    private let transport: any PortMappingTransport
    private let gateway: @Sendable () async -> String?
    private let log = Logger(subsystem: "com.macget", category: "PortMapper")

    private(set) var status: TorrentPortStatus = .unknown
    private(set) var mappedPort: UInt16?
    private var mappedGateway: String?
    private var renewTask: Task<Void, Never>?

    init(transport: any PortMappingTransport, gateway: @escaping @Sendable () async -> String?) {
        self.transport = transport
        self.gateway = gateway
    }

    /// Map `internalPort` to the same external port for TCP and UDP.
    @discardableResult
    func map(internalPort: UInt16) async -> TorrentPortStatus {
        renewTask?.cancel()
        renewTask = nil
        guard let gw = await gateway() else {
            log.info("No IPv4 default gateway — skipping port mapping.")
            return settle(.closedNoMapping, port: nil, gateway: nil)
        }
        var lifetimes: [UInt32] = []
        for proto in [NATPMP.MappingProtocol.tcp, .udp] {
            guard let response = await request(proto, internalPort: internalPort, externalPort: internalPort,
                                               lifetime: NATPMP.requestedLifetime, gateway: gw),
                  response.resultCode == 0 else {
                log.info("NAT-PMP mapping of \(internalPort) failed on \(gw, privacy: .public).")
                await delete(internalPort: internalPort, gateway: gw)
                return settle(.closedNoMapping, port: nil, gateway: nil)
            }
            guard response.externalPort == internalPort else {
                // aria2 announces the port it listens on; a different external
                // port would send every inbound peer to a closed one.
                log.info("Router offered external port \(response.externalPort) for \(internalPort); releasing it.")
                await delete(internalPort: internalPort, gateway: gw)
                return settle(.closedNoMapping, port: nil, gateway: nil)
            }
            lifetimes.append(response.lifetime)
        }
        log.info("Forwarded port \(internalPort) (TCP+UDP) via NAT-PMP on \(gw, privacy: .public).")
        scheduleRenewal(internalPort: internalPort, after: NATPMP.renewalDelay(lifetime: lifetimes.min() ?? 0))
        return settle(.open, port: internalPort, gateway: gw)
    }

    /// Delete both mappings and forget them. Called when aria2 shuts down.
    func unmapAll() async {
        renewTask?.cancel()
        renewTask = nil
        if let port = mappedPort, let gw = mappedGateway {
            await delete(internalPort: port, gateway: gw)
        }
        _ = settle(.unknown, port: nil, gateway: nil)
    }

    private func settle(_ status: TorrentPortStatus, port: UInt16?, gateway: String?) -> TorrentPortStatus {
        self.status = status
        self.mappedPort = port
        self.mappedGateway = gateway
        return status
    }

    private func scheduleRenewal(internalPort: UInt16, after delay: TimeInterval) {
        renewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.map(internalPort: internalPort)
        }
    }

    private func delete(internalPort: UInt16, gateway: String) async {
        for proto in [NATPMP.MappingProtocol.tcp, .udp] {
            _ = await request(proto, internalPort: internalPort, externalPort: 0, lifetime: 0, gateway: gateway)
        }
    }

    private func request(_ proto: NATPMP.MappingProtocol, internalPort: UInt16, externalPort: UInt16,
                         lifetime: UInt32, gateway: String) async -> NATPMP.MappingResponse? {
        let packet = NATPMP.mappingRequest(proto, internalPort: internalPort, externalPort: externalPort, lifetime: lifetime)
        guard let reply = try? await transport.exchange(packet, gateway: gateway),
              let response = try? NATPMP.parseMappingResponse(reply),
              response.proto == proto else { return nil }
        return response
    }
}

/// Finds the IPv4 default gateway by running `route -n get default`.
enum DefaultGateway {
    static func lookup() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/sbin/route")
                process.arguments = ["-n", "get", "default"]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: NATPMP.parseDefaultGateway(routeOutput: String(decoding: data, as: UTF8.self)))
            }
        }
    }
}

/// NAT-PMP over UDP to `gateway:5351`, retransmitting at 250 ms, 500 ms and
/// 1 s (RFC 6886 §3.1 doubles from 250 ms; three tries keeps a router without
/// NAT-PMP from delaying aria2's launch by more than ~1.75 s).
struct UDPPortMappingTransport: PortMappingTransport {
    var timeouts: [TimeInterval] = [0.25, 0.5, 1.0]

    func exchange(_ request: Data, gateway: String) async throws -> Data {
        for timeout in timeouts {
            if let reply = try? await attempt(request, gateway: gateway, timeout: timeout) {
                return reply
            }
        }
        throw URLError(.timedOut)
    }

    private func attempt(_ request: Data, gateway: String, timeout: TimeInterval) async throws -> Data {
        let connection = NWConnection(host: NWEndpoint.Host(gateway),
                                      port: NWEndpoint.Port(rawValue: NATPMP.serverPort)!,
                                      using: .udp)
        defer { connection.cancel() }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                    let once = ResumeOnce(continuation)
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            connection.send(content: request, completion: .contentProcessed { error in
                                if let error { once.resume(throwing: error) }
                            })
                            connection.receiveMessage { data, _, _, error in
                                if let data { once.resume(returning: data) }
                                else { once.resume(throwing: error ?? URLError(.badServerResponse)) }
                            }
                        case .failed(let error):
                            once.resume(throwing: error)
                        case .cancelled:
                            once.resume(throwing: CancellationError())
                        default:
                            break
                        }
                    }
                    connection.start(queue: .global(qos: .utility))
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw URLError(.timedOut) }
            return first
        }
    }
}

/// Resumes a continuation at most once; NWConnection callbacks can race.
private final class ResumeOnce: @unchecked Sendable {
    private var continuation: CheckedContinuation<Data, Error>?
    private let lock = NSLock()
    init(_ continuation: CheckedContinuation<Data, Error>) { self.continuation = continuation }
    func resume(returning value: Data) { take()?.resume(returning: value) }
    func resume(throwing error: Error) { take()?.resume(throwing: error) }
    private func take() -> CheckedContinuation<Data, Error>? {
        lock.lock(); defer { lock.unlock() }
        let c = continuation
        continuation = nil
        return c
    }
}
