import NIOCore
import TestSupport
import Testing

@testable import FTPBackend

@Suite(.tags(.ftp))
struct Unit_FTP_DataAddress {
    @Test(arguments: ["192.0.2.7", "2001:db8::7"])
    func onlyThePortChanges(address: String) throws {
        let target = passiveTarget(peer: try SocketAddress(ipAddress: address, port: 21), port: 50_000)
        #expect(target == (try SocketAddress(ipAddress: address, port: 50_000)))
    }

    /// Without its scope the address leads nowhere.
    @Test func aLinkLocalAddressKeepsItsScope() throws {
        guard case .v6(let target) = passiveTarget(peer: try linkLocal(), port: 50_000) else {
            Issue.record("not an IPv6 address")
            return
        }
        #expect(target.address.sin6_scope_id == 7)
        #expect(SocketAddress(target.address).port == 50_000)
    }

    @Test(arguments: [
        ("192.0.2.7", 50_000, "|1|192.0.2.7|50000|"),
        ("2001:db8::7", 1024, "|2|2001:db8::7|1024|"),
    ])
    func theArgumentOfEPRT(address: String, port: Int, argument: String) throws {
        // Not the port of the control connection.
        #expect(extendedPortArgument(of: try SocketAddress(ipAddress: address, port: 21), port: port) == argument)
    }

    /// The scope means nothing to the server.
    @Test func theArgumentOfEPRTHasNoScope() throws {
        #expect(extendedPortArgument(of: try linkLocal(), port: 50_000) == "|2|fe80::1|50000|")
    }

    @Test(arguments: [
        (50_000, "192,0,2,7,195,80"), (50_176, "192,0,2,7,196,0"), (255, "192,0,2,7,0,255"),
        (65_535, "192,0,2,7,255,255"),
    ])
    func theArgumentOfPORT(port: Int, argument: String) throws {
        #expect(portArgument(of: try SocketAddress(ipAddress: "192.0.2.7", port: 21), port: port) == argument)
    }

    @Test func anIPv6AddressHasNoArgumentOfPORT() throws {
        #expect(portArgument(of: try SocketAddress(ipAddress: "2001:db8::7", port: 21), port: 50_000) == nil)
        #expect(portArgument(of: try linkLocal(), port: 50_000) == nil)
    }

    private func linkLocal() throws -> SocketAddress {
        guard case .v6(let address) = try SocketAddress(ipAddress: "fe80::1", port: 21) else {
            throw SocketAddressError.unsupported
        }
        var socketAddress = address.address
        socketAddress.sin6_scope_id = 7
        return SocketAddress(socketAddress)
    }
}
