// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Network
import TrigITEngine

/// A network interface the user can send through.
struct NetworkInterfaceInfo: Hashable, Identifiable {
    var name: String
    var kind: String
    var id: String { name }

    var label: String { "\(name) (\(kind))" }
}

/// Sends UDP datagrams to Destinations. When a Destination names a network
/// interface, traffic goes out through that interface only; if it is
/// missing, nothing is sent and an error is reported.
final class UDPSender {
    enum SendError: LocalizedError {
        case interfaceUnavailable(String)
        case invalidPort
        case invalidHost(String)
        case connectionFailed(String)
        case notReady

        var errorDescription: String? {
            switch self {
            case .interfaceUnavailable(let name): return "network interface \(name) is not available"
            case .invalidPort: return "port 0 is not valid"
            case .invalidHost(let host): return "\"\(host)\" is not a valid host"
            case .connectionFailed(let reason): return reason
            case .notReady: return "no network connection to the host within 1 second; not sent"
            }
        }
    }

    private struct ConnectionKey: Hashable {
        var host: String
        var port: UInt16
        var interface: String?
    }

    /// Called on the main queue whenever the list of interfaces changes.
    var onInterfacesChanged: (([NetworkInterfaceInfo]) -> Void)?

    // Everything below is only touched on `queue`.
    private let queue = DispatchQueue(label: "TrigIT.UDPSender")
    private let monitor = NWPathMonitor()
    private var interfaces: [String: NWInterface] = [:]
    private var connections: [ConnectionKey: NWConnection] = [:]

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.interfaces = Dictionary(path.availableInterfaces.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            let infos = path.availableInterfaces
                .map { NetworkInterfaceInfo(name: $0.name, kind: Self.describe($0.type)) }
                .sorted { $0.name < $1.name }
            DispatchQueue.main.async { self.onInterfacesChanged?(infos) }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
        connections.values.forEach { $0.cancel() }
    }

    /// How long a datagram may wait for its connection. A cue that leaves
    /// later than this is worse than one that fails: without the limit, sends
    /// made while the network was down would all go out when it came back.
    private static let readyTimeout = 1.0

    private struct Pending {
        let id: UInt64
        let data: Data
        let finish: (Error?) -> Void
    }

    /// Datagrams waiting for their connection to become ready, oldest first.
    /// Never holds an empty list: no entry means nothing is waiting.
    private var pending: [ConnectionKey: [Pending]] = [:]
    private var lastPendingID: UInt64 = 0

    /// A cue waiting for a network route must not be sent after handoff.
    func cancelPending() {
        queue.sync {
            for connection in connections.values {
                connection.cancel()
            }
            connections.removeAll()
            for requests in pending.values {
                for request in requests { request.finish(SendError.connectionFailed("Dashboard opened")) }
            }
            pending.removeAll()
        }
    }

    /// Sends `bytes` as one datagram. `completion` runs on the main queue with
    /// nil on success. A new connection waits until it is ready so the first
    /// send is not raced against setup.
    func send(_ bytes: [UInt8], to destination: Destination, completion: @escaping (Error?) -> Void) {
        let finish: (Error?) -> Void = { error in DispatchQueue.main.async { completion(error) } }
        queue.async { [self] in
            guard destination.port != 0 else { return finish(SendError.invalidPort) }
            let host = destination.host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Destination.isValidHost(host) else { return finish(SendError.invalidHost(destination.host)) }
            let key = ConnectionKey(host: host, port: destination.port, interface: destination.networkInterface)
            guard let connection = connection(for: key) else {
                return finish(SendError.interfaceUnavailable(destination.networkInterface ?? "?"))
            }
            let data = Data(bytes)
            // Keep Action order: if anything is already queued for this
            // connection, append and let the ready flush send in order.
            if connection.state == .ready, pending[key] == nil {
                connection.send(content: data, completion: .contentProcessed { error in finish(error) })
            } else {
                lastPendingID += 1
                let id = lastPendingID
                pending[key, default: []].append(Pending(id: id, data: data, finish: finish))
                if connection.state == .ready {
                    flushPending(key, on: connection)
                } else {
                    queue.asyncAfter(deadline: .now() + Self.readyTimeout) { [weak self] in
                        self?.failPending(key, through: id)
                    }
                }
            }
        }
    }

    private func flushPending(_ key: ConnectionKey, on connection: NWConnection) {
        let waiting = pending.removeValue(forKey: key) ?? []
        for item in waiting {
            let finish = item.finish
            connection.send(content: item.data, completion: .contentProcessed { error in finish(error) })
        }
    }

    /// Fails the datagrams queued up to and including `id` that are still
    /// waiting for their connection.
    private func failPending(_ key: ConnectionKey, through id: UInt64) {
        guard let waiting = pending[key] else { return }
        let late = waiting.filter { $0.id <= id }
        let rest = waiting.filter { $0.id > id }
        pending[key] = rest.isEmpty ? nil : rest
        for item in late { item.finish(SendError.notReady) }
    }

    /// An open connection for the key, created on first use. Returns nil when
    /// the required interface is not present.
    private func connection(for key: ConnectionKey) -> NWConnection? {
        if let existing = connections[key] { return existing }
        let parameters = NWParameters.udp
        if let name = key.interface {
            guard let interface = interfaces[name] else { return nil }
            parameters.requiredInterface = interface
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(key.host),
            port: NWEndpoint.Port(rawValue: key.port)!,
            using: parameters
        )
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            self.queue.async {
                guard self.connections[key] === connection else { return }
                switch state {
                case .ready:
                    self.flushPending(key, on: connection)
                case .failed(let error):
                    let waiting = self.pending.removeValue(forKey: key) ?? []
                    for item in waiting { item.finish(SendError.connectionFailed(error.localizedDescription)) }
                    self.connections[key] = nil
                case .cancelled:
                    let waiting = self.pending.removeValue(forKey: key) ?? []
                    for item in waiting { item.finish(SendError.connectionFailed("connection cancelled")) }
                    self.connections[key] = nil
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
        connections[key] = connection
        return connection
    }

    private static func describe(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wiredEthernet: return "Ethernet"
        case .wifi: return "Wi-Fi"
        case .loopback: return "Loopback"
        case .cellular: return "Cellular"
        case .other: return "Other"
        @unknown default: return "Other"
        }
    }
}
