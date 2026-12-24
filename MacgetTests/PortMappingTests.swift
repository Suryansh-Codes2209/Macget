import XCTest
@testable import Macget

/// NAT-PMP (RFC 6886) codec, gateway discovery parsing, and the mapper's
/// lifecycle against a fake transport. Byte vectors follow RFC 6886 §3.3.
final class PortMappingTests: XCTestCase {

    // MARK: Codec

    func test_encodesTCPMappingRequest() {
        let data = NATPMP.mappingRequest(.tcp, internalPort: 6881, externalPort: 6881, lifetime: 7200)
        XCTAssertEqual([UInt8](data), [0x00, 0x02, 0x00, 0x00, 0x1A, 0xE1, 0x1A, 0xE1, 0x00, 0x00, 0x1C, 0x20])
    }

    func test_encodesUDPDeleteRequest() {
        // Delete = lifetime 0 and external port 0 (RFC 6886 §3.4).
        let data = NATPMP.mappingRequest(.udp, internalPort: 6881, externalPort: 0, lifetime: 0)
        XCTAssertEqual([UInt8](data), [0x00, 0x01, 0x00, 0x00, 0x1A, 0xE1, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    func test_decodesSuccessfulMappingResponse() throws {
        let bytes: [UInt8] = [0x00, 0x82, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
                              0x1A, 0xE1, 0x1A, 0xE2, 0x00, 0x00, 0x1C, 0x20]
        let r = try NATPMP.parseMappingResponse(Data(bytes))
        XCTAssertEqual(r.proto, .tcp)
        XCTAssertEqual(r.resultCode, 0)
        XCTAssertEqual(r.epoch, 16)
        XCTAssertEqual(r.internalPort, 6881)
        XCTAssertEqual(r.externalPort, 6882)
        XCTAssertEqual(r.lifetime, 7200)
    }

    func test_rejectsShortAndForeignResponses() {
        XCTAssertThrowsError(try NATPMP.parseMappingResponse(Data([0x00, 0x82, 0x00])))
        // A PCP-only router answers a NAT-PMP request with version 2.
        var pcp = [UInt8](repeating: 0, count: 16); pcp[0] = 2; pcp[1] = 0x82
        XCTAssertThrowsError(try NATPMP.parseMappingResponse(Data(pcp))) { error in
            XCTAssertEqual(error as? NATPMP.DecodeError, .unsupportedVersion(2))
        }
        // Not a mapping response (external-address reply is opcode 128).
        var ext = [UInt8](repeating: 0, count: 16); ext[1] = 0x80
        XCTAssertThrowsError(try NATPMP.parseMappingResponse(Data(ext)))
    }

    func test_renewsAtHalfTheGrantedLifetime() {
        XCTAssertEqual(NATPMP.renewalDelay(lifetime: 7200), 3600)
        XCTAssertEqual(NATPMP.renewalDelay(lifetime: 0), 1)
    }

    // MARK: Gateway discovery

    func test_parsesGatewayFromRouteOutput() {
        let out = """
           route to: default
        destination: default
               mask: default
            gateway: 192.168.1.1
          interface: en0
              flags: <UP,GATEWAY,DONE,STATIC,PRCLONING,GLOBAL>
        """
        XCTAssertEqual(NATPMP.parseDefaultGateway(routeOutput: out), "192.168.1.1")
    }

    func test_noGatewayLineMeansNoGateway() {
        XCTAssertNil(NATPMP.parseDefaultGateway(routeOutput: "route: writing to routing socket: not in table\n"))
        // An interface-scoped default (VPN) has no IPv4 gateway to ask.
        XCTAssertNil(NATPMP.parseDefaultGateway(routeOutput: "    gateway: utun3\n"))
    }

    // MARK: Mapper lifecycle

    func test_successfulMappingOfBothProtocolsIsOpen() async {
        let transport = FakeNATPMPTransport(grant: { req in req.externalPort })
        let mapper = PortMapper(transport: transport, gateway: { "192.168.1.1" })
        let status = await mapper.map(internalPort: 6881)
        XCTAssertEqual(status, .open)
        let port = await mapper.mappedPort
        XCTAssertEqual(port, 6881)
        let protos = await transport.requests.map(\.proto)
        XCTAssertEqual(Set(protos), [.tcp, .udp])
    }

    func test_noGatewayIsClosed() async {
        let transport = FakeNATPMPTransport(grant: { $0.externalPort })
        let mapper = PortMapper(transport: transport, gateway: { nil })
        let status = await mapper.map(internalPort: 6881)
        XCTAssertEqual(status, .closedNoMapping)
        let count = await transport.requests.count
        XCTAssertEqual(count, 0)
    }

    func test_routerThatDoesNotAnswerIsClosed() async {
        let transport = FakeNATPMPTransport(grant: nil)
        let mapper = PortMapper(transport: transport, gateway: { "192.168.1.1" })
        let status = await mapper.map(internalPort: 6881)
        XCTAssertEqual(status, .closedNoMapping)
        let port = await mapper.mappedPort
        XCTAssertNil(port)
    }

    /// The engine can only announce the port it listens on, so a different external
    /// port is as good as none — release it and report closed.
    func test_differentExternalPortIsReleasedAndClosed() async {
        let transport = FakeNATPMPTransport(grant: { $0.externalPort == 0 ? 0 : $0.externalPort + 1 })
        let mapper = PortMapper(transport: transport, gateway: { "192.168.1.1" })
        let status = await mapper.map(internalPort: 6881)
        XCTAssertEqual(status, .closedNoMapping)
        let deletes = await transport.requests.filter { $0.lifetime == 0 }
        XCTAssertFalse(deletes.isEmpty, "the stray mapping was not released")
    }

    func test_unmapSendsDeletesForBothProtocols() async {
        let transport = FakeNATPMPTransport(grant: { $0.externalPort })
        let mapper = PortMapper(transport: transport, gateway: { "192.168.1.1" })
        _ = await mapper.map(internalPort: 6881)
        await mapper.unmapAll()
        let deletes = await transport.requests.filter { $0.lifetime == 0 }
        XCTAssertEqual(Set(deletes.map(\.proto)), [.tcp, .udp])
        let status = await mapper.status
        XCTAssertEqual(status, .unknown)
    }

    func test_renewsBeforeTheLifetimeExpires() async throws {
        // Router grants only 2 s, so renewal is due after 1 s.
        let transport = FakeNATPMPTransport(grant: { $0.externalPort }, grantedLifetime: 2)
        let mapper = PortMapper(transport: transport, gateway: { "192.168.1.1" })
        _ = await mapper.map(internalPort: 6881)
        try await Task.sleep(for: .milliseconds(1600))
        let count = await transport.requests.filter { $0.lifetime > 0 }.count
        await mapper.unmapAll()
        XCTAssertGreaterThanOrEqual(count, 4, "mapping was not renewed")
    }

    // MARK: Over the network

    /// Quitting waits for a running request, so it must end.
    func test_aSilentRouterIsGivenUpOn() async throws {
        let (socket, port) = try silentRouter()
        defer { close(socket) }
        let gaveUp = expectation(description: "gave up")
        Task {
            _ = try? await UDPPortMappingTransport(timeouts: [0.05, 0.1], port: port).exchange(Data([0, 2]), gateway: "127.0.0.1")
            gaveUp.fulfill()
        }
        await fulfillment(of: [gaveUp], timeout: 5)
        var buffer = [UInt8](repeating: 0, count: 16)
        XCTAssertEqual(recv(socket, &buffer, buffer.count, MSG_DONTWAIT), 2, "the request never got there")
    }

    /// A UDP socket nobody answers on.
    private func silentRouter() throws -> (socket: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard bound else { close(fd); throw POSIXError(.EADDRNOTAVAIL) }
        return (fd, UInt16(bigEndian: address.sin_port))
    }
}

/// Answers NAT-PMP mapping requests in-process. `grant` returns the external
/// port to grant for a request (nil closure = never answer).
actor FakeNATPMPTransport: PortMappingTransport {
    struct Request: Equatable {
        let proto: NATPMP.MappingProtocol
        let internalPort: UInt16
        let externalPort: UInt16
        let lifetime: UInt32
    }
    private(set) var requests: [Request] = []
    private let grant: (@Sendable (Request) -> UInt16)?
    private let grantedLifetime: UInt32?

    init(grant: (@Sendable (Request) -> UInt16)?, grantedLifetime: UInt32? = nil) {
        self.grant = grant
        self.grantedLifetime = grantedLifetime
    }

    func exchange(_ request: Data, gateway: String) async throws -> Data {
        let b = [UInt8](request)
        let req = Request(proto: b[1] == 1 ? .udp : .tcp,
                          internalPort: UInt16(b[4]) << 8 | UInt16(b[5]),
                          externalPort: UInt16(b[6]) << 8 | UInt16(b[7]),
                          lifetime: UInt32(b[8]) << 24 | UInt32(b[9]) << 16 | UInt32(b[10]) << 8 | UInt32(b[11]))
        requests.append(req)
        guard let grant else { throw URLError(.timedOut) }
        let ext = grant(req)
        let life = req.lifetime == 0 ? 0 : (grantedLifetime ?? req.lifetime)
        return Data([0x00, 0x80 + b[1], 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
                     b[4], b[5], UInt8(ext >> 8), UInt8(ext & 0xFF),
                     UInt8(life >> 24), UInt8((life >> 16) & 0xFF), UInt8((life >> 8) & 0xFF), UInt8(life & 0xFF)])
    }
}
