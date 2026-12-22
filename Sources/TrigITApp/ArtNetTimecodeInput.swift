// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation
import TrigITProtocols

/// Listens for Art-Net packets on UDP port 6454 (or, for Learn, OSC on another port).
///
/// A plain BSD socket rather than Network.framework, because it reliably
/// receives broadcast packets (Art-Net Timecode is usually broadcast), can
/// share the port with other Art-Net software on the same Mac, and can be
/// locked to one interface with IP_BOUND_IF so packets arriving on any other
/// interface are dropped by the kernel.
final class ArtNetTimecodeInput {
    enum StartError: LocalizedError {
        case socket(port: UInt16, call: String, reason: String)
        case unknownInterface(String)

        /// Captures errno now, before anything else can change it.
        static func failed(_ call: String, port: UInt16) -> StartError {
            .socket(port: port, call: call, reason: String(cString: strerror(errno)))
        }

        var errorDescription: String? {
            switch self {
            case .socket(let port, let call, let reason): return "could not open UDP port \(port) (\(call): \(reason))"
            case .unknownInterface(let name): return "network interface \(name) is not available"
            }
        }
    }

    /// Called on the main queue with each received datagram, the monotonic
    /// time it arrived (same clock as `ProcessInfo.systemUptime`) and the
    /// sender's IPv4 address, first octet in the highest byte.
    var onPacket: (([UInt8], Double, UInt32) -> Void)?

    private let queue = DispatchQueue(label: "TrigIT.ArtNetTimecodeInput")
    private var source: DispatchSourceRead?

    /// Starts listening; `interface` is a BSD name such as "en1", or nil for every interface.
    func start(interface: String?, port: UInt16 = artNetPort) throws {
        stop()
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw StartError.failed("socket", port: port) }
        var opened = false
        defer { if !opened { close(fd) } }

        var yes: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, size) == 0
        else { throw StartError.failed("setsockopt", port: port) }

        if let interface {
            var index = if_nametoindex(interface)
            guard index != 0 else { throw StartError.unknownInterface(interface) }
            guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0
            else { throw StartError.failed("IP_BOUND_IF", port: port) }
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: 0) // any address, so broadcasts arrive too
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw StartError.failed("bind", port: port) }
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw StartError.failed("fcntl", port: port) }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain(fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        opened = true
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    deinit { stop() }

    /// Runs on `queue`: reads every waiting datagram, each stamped with its
    /// own arrival time so a burst of frames still shows real gaps.
    private func drain(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 1_500)
        var packets: [([UInt8], Double, UInt32)] = []
        while true {
            var sender = sockaddr_in()
            var senderSize = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = buffer.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &sender) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, bytes.baseAddress, bytes.count, 0, $0, &senderSize)
                    }
                }
            }
            guard count > 0 else { break }
            packets.append((Array(buffer.prefix(count)), ProcessInfo.processInfo.systemUptime,
                            UInt32(bigEndian: sender.sin_addr.s_addr)))
        }
        guard !packets.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            for (packet, time, sender) in packets { self?.onPacket?(packet, time, sender) }
        }
    }
}
