// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation
import TrigITProtocols
import XCTest
@testable import TrigITApp

final class DanteInputTests: XCTestCase {
    func testRememberedRouteAndLegacyCoreAudioChoice() throws {
        let flow = try XCTUnwrap(DanteFlow(group: "239.255.47.21", channels: 4, sampleRate: 48_000, bits: 24))
        let choice = TimecodeSourceChoice.dante(DanteRoute(flow: flow, interface: "en5", channel: 3, name: "2@Stage"))
        let data = try JSONEncoder().encode(choice)
        XCTAssertEqual(try JSONDecoder().decode(TimecodeSourceChoice.self, from: data), choice)
        XCTAssertNotEqual(choice.kind, TimecodeSourceChoice.ltc(deviceUID: "dvs", channel: 0).kind)
        let legacy = Data(#"{"ltc":{"deviceUID":"dvs","channel":2}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TimecodeSourceChoice.self, from: legacy), .ltc(deviceUID: "dvs", channel: 2))
    }

    func testMissingInterfaceDoesNotFallBackToAnotherNetwork() throws {
        let flow = try XCTUnwrap(DanteFlow(group: "239.255.47.21", channels: 1, sampleRate: 48_000, bits: 24))
        let route = DanteRoute(flow: flow, interface: "no-such-interface")
        XCTAssertThrowsError(try DanteInput(route: route, onFrame: { _, _ in }, onLevel: { _, _ in })) {
            guard case DanteInput.StartError.missingInterface = $0 else { return XCTFail("\($0)") }
        }
    }

    /// Exercise the actual macOS socket, decoder and callbacks. Keep the
    /// sender on lo0 with TTL zero, even on a Mac attached to a show LAN.
    func testMulticastLoopbackReceivesLTC() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TrigITProtocolsTests/Fixtures/libltc-25fps-01-00-58-00.u8")
        let audio = try Data(contentsOf: file)
        let flow = try XCTUnwrap(DanteFlow(group: "239.255.47.21", channels: 2, sampleRate: 48_000, bits: 24))
        let route = DanteRoute(flow: flow, interface: "lo0", channel: 1)
        let received = expectation(description: "Dante input delivered LTC from channel two")
        var level: Float?
        var frames: [[Int]] = []
        let receiver = try DanteInput(route: route, onFrame: { frame, _ in
            XCTAssertTrue(Thread.isMainThread)
            frames.append(frame.fields)
            if frames.count == 2 { received.fulfill() }
        }, onLevel: { peak, _ in level = peak })
        defer { withExtendedLifetime(receiver) {} }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return XCTFail("Could not open loopback sender") }
        defer { close(fd) }
        var loopback = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        var ttl: UInt8 = 0
        guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1) == 0,
              setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &loopback, socklen_t(MemoryLayout<in_addr>.size)) == 0
        else { return XCTFail("Could not restrict multicast sender to loopback") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = DanteFlow.port.bigEndian
        address.sin_addr.s_addr = inet_addr(flow.group)
        for start in stride(from: 0, to: 9_600, by: 48) {
            var bytes: [UInt8] = [2, 0, 0, 0, 7, 0, 0, UInt8(start >> 8), UInt8(start & 255)]
            for sample in audio[start..<(start + 48)] {
                bytes += [0x80, 0, 0, sample ^ 0x80, 0, 0]
            }
            let sent = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { dest in
                    bytes.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, dest, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
            }
            guard sent == bytes.count else { return XCTFail("Loopback send failed (\(errno))") }
            usleep(1_000)
        }
        wait(for: [received], timeout: 3)
        XCTAssertEqual(Array(frames.prefix(2)), [[1, 0, 58, 1], [1, 0, 58, 2]])
        XCTAssertLessThan(try XCTUnwrap(level), 0.2)
    }
}
