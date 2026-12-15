// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation
import Network
import TrigITProtocols

/// Persist the actual subscription. A change to the list of advertised
/// flows must never redirect a show or interrupt an established input.
struct DanteRoute: Hashable, Codable {
    let flow: DanteFlow
    let interface: String?
    var channel: Int = 0
    var name: String?

    var isValid: Bool {
        flow.isValid && (0..<flow.channels).contains(channel)
    }

    var label: String {
        [name, flow.group, interface].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Browse only while the operator has the Dante controls open.
final class DanteBrowser: ObservableObject {
    @Published private(set) var routes: [DanteRoute] = []
    @Published private(set) var problem: String?
    private let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_netaudio-bund._udp", domain: "local."),
                                    using: .udp)

    init() {
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var routes: [DanteRoute] = []
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint,
                      case .bonjour(let txt) = result.metadata,
                      let flow = DanteFlow(txt: txt.dictionary) else { continue }
                for interface in result.interfaces {
                    routes.append(DanteRoute(flow: flow, interface: interface.name, name: name))
                }
            }
            self?.routes = Set(routes).sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        }
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error), .waiting(let error):
                self?.problem = "Dante discovery unavailable (\(error.localizedDescription)). Check Local Network access."
            case .ready: self?.problem = nil
            default: break
            }
        }
        browser.start(queue: .main)
    }

    deinit { browser.cancel() }
}

/// One receive-only multicast membership. Drop the instance to cancel the
/// socket and any already queued callbacks when changing inputs.
final class DanteInput {
    let route: DanteRoute
    private let source: DispatchSourceRead

    enum StartError: LocalizedError {
        case invalidRoute
        case missingInterface(String)
        case socket(String, Int32)

        var errorDescription: String? {
            switch self {
            case .invalidRoute: return "Check the multicast address, format and channel."
            case .missingInterface(let name): return "Waiting for an IPv4 address on \(name)."
            case .socket(let operation, let code): return "\(operation) failed (\(String(cString: strerror(code))))."
            }
        }
    }

    init(route: DanteRoute, onFrame: @escaping (LTCFrame, Double) -> Void,
         onLevel: @escaping (Float, Double) -> Void) throws {
        guard var decoder = DanteLTCDecoder(flow: route.flow, channel: route.channel) else {
            throw StartError.invalidRoute
        }
        self.route = route
        let fd = try Self.openSocket(route)
        let queue = DispatchQueue(label: "TrigIT.DanteInput", qos: .userInitiated)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        // One extra byte ensures a truncated oversized packet is rejected.
        var buffer = [UInt8](repeating: 0, count: 1_501)
        var peak: Float = 0
        var nextLevel = 0.0
        source.setEventHandler { [weak self] in
            // Bound each drain so cancellation is serviced even on a busy LAN.
            for _ in 0..<256 {
                let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                guard count >= 0 else { break }
                let arrival = ProcessInfo.processInfo.systemUptime
                guard let block = buffer.withUnsafeBytes({
                    decoder.decode(UnsafeRawBufferPointer(rebasing: $0.prefix(count)), at: arrival)
                }) else { continue }
                peak = max(peak, block.peak)
                let level = arrival >= nextLevel ? peak : nil
                if level != nil {
                    peak = 0
                    nextLevel = arrival + 0.1
                }
                guard level != nil || !block.frames.isEmpty else { continue }
                DispatchQueue.main.async { [weak self] in
                    guard self != nil else { return }
                    if let level { onLevel(level, arrival) }
                    for (frame, time) in block.frames { onFrame(frame, time) }
                }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }

    private static func openSocket(_ route: DanteRoute) throws -> Int32 {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = DanteFlow.port.bigEndian
        guard inet_pton(AF_INET, route.flow.group, &address.sin_addr) == 1 else { throw StartError.invalidRoute }
        var membership = ip_mreq(imr_multiaddr: address.sin_addr, imr_interface: in_addr())
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw StartError.socket("socket", errno) }
        do {
            var yes: Int32 = 1
            let size = socklen_t(MemoryLayout<Int32>.size)
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, size) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, size) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw StartError.socket("UDP setup", errno) }
            if let interface = route.interface {
                var index = if_nametoindex(interface)
                guard index != 0, let ip = ipv4Address(of: interface) else { throw StartError.missingInterface(interface) }
                membership.imr_interface = ip
                guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, size) == 0 else {
                    throw StartError.socket("Selecting \(interface)", errno)
                }
            }
            // Bind the group, not INADDR_ANY. Different flows on this Mac
            // share port 4321 and must never feed each other's decoders.
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { throw StartError.socket("Binding UDP \(DanteFlow.port)", errno) }
            guard setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership, socklen_t(MemoryLayout<ip_mreq>.size)) == 0
            else { throw StartError.socket("Joining \(route.flow.group)", errno) }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func ipv4Address(of interface: String) -> in_addr? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let info = item.pointee
            guard let address = info.ifa_addr, address.pointee.sa_family == AF_INET,
                  String(cString: info.ifa_name) == interface else { continue }
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        }
        return nil
    }
}
