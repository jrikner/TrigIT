// SPDX-License-Identifier: GPL-3.0-or-later

/// Follows one sender of Art-Net Timecode at a time. Two consoles on one
/// network, or two streams from one, would otherwise take turns moving the
/// Playhead, and Songs would fire again and again.
///
/// The first sender heard is followed until it has been silent for
/// `silenceTime`; then the next one heard takes over.
/// ffgl-plugin/src/host.lua has the same rule: change both together.
public struct ArtNetSenderLock: Sendable {
    public struct Sender: Hashable, Sendable, CustomStringConvertible {
        /// The IPv4 address, first octet in the highest byte.
        public var address: UInt32
        public var streamID: UInt8

        public init(address: UInt32, streamID: UInt8) {
            self.address = address
            self.streamID = streamID
        }

        public var description: String {
            let octets = [24, 16, 8, 0].map { String(address >> $0 & 0xFF) }.joined(separator: ".")
            return streamID == 0 ? octets : "\(octets) stream \(streamID)"
        }
    }

    public enum Verdict: Hashable, Sendable {
        case follow
        /// Another sender is being followed. `isNew` the first time this one
        /// is turned away, so a warning is given once.
        case ignore(following: Sender, isNew: Bool)
    }

    /// Shorter than the default Stop time, longer than network jitter.
    public static let silenceTime = 1.0

    private var followed: Sender?
    private var lastHeard = 0.0
    private var ignored: Set<Sender> = []

    public init() {}

    /// Whether to follow a packet from `sender` that arrived at `time`.
    public mutating func hear(_ sender: Sender, at time: Double) -> Verdict {
        if let followed, followed != sender, time - lastHeard <= Self.silenceTime {
            return .ignore(following: followed, isNew: ignored.insert(sender).inserted)
        }
        if followed != sender { ignored = [] }
        followed = sender
        lastHeard = time
        return .follow
    }
}
