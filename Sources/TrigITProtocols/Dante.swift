// SPDX-License-Identifier: GPL-3.0-or-later

/// The layout of a native Dante multicast flow. The audio datagrams alone
/// don't describe the PCM format. Use the bundle's Bonjour TXT or the
/// transmitter's settings. See https://github.com/teodly/inferno (wire format).
public struct DanteFlow: Hashable, Codable, Sendable {
    public static let port: UInt16 = 4321
    public static let sampleRates = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
    public static let bitDepths = [16, 24, 32]
    public static let channelCounts = 1...64

    public let group: String
    public let channels: Int
    public let sampleRate: Int
    public let bits: Int
    public let framesPerPacket: Int?

    public init?(group: String, channels: Int, sampleRate: Int, bits: Int, framesPerPacket: Int? = nil) {
        self.group = group
        self.channels = channels
        self.sampleRate = sampleRate
        self.bits = bits
        self.framesPerPacket = framesPerPacket
        guard isValid else { return nil }
    }

    /// Check saved choices too, since synthesized Decodable bypasses init.
    public var isValid: Bool {
        let octets = group.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets[0] == "239", octets[1] == "255",
              octets.suffix(2).allSatisfy({ part in
                  guard let byte = UInt8(part) else { return false }
                  return String(byte) == part
              }),
              Self.channelCounts.contains(channels), Self.sampleRates.contains(sampleRate),
              Self.bitDepths.contains(bits) else { return false }
        if let framesPerPacket {
            return (1...((1_500 - 9) / (channels * (bits / 8)))).contains(framesPerPacket)
        }
        return true
    }

    /// _netaudio-bund._udp advertises the multicast destination separately
    /// from its SRV control address. Only the primary network is supported.
    public init?(txt: [String: String]) {
        func number(_ key: String) -> Int? {
            guard let text = txt[key] else { return nil }
            return text.hasPrefix("0x") ? Int(text.dropFirst(2), radix: 16) : Int(text)
        }
        guard let group = txt["a.0"], number("p.0") == Int(Self.port),
              let channels = number("nchan"), let sampleRate = number("rate"),
              let bits = number("enc") ?? number("en") else { return nil }
        let count = number("fpp")
        guard txt["fpp"] == nil || count != nil else { return nil }
        self.init(group: group, channels: channels, sampleRate: sampleRate, bits: bits, framesPerPacket: count)
    }
}

/// Receives one zero-based channel for LTC analysis. No playout clock is
/// needed. Use media timestamps for continuity and local monotonic time
/// for the Show Engine, just like the Core Audio input.
public struct DanteLTCDecoder {
    private let flow: DanteFlow
    private let channel: Int
    private var decoder: LTCDecoder
    private var samplesFed = 0
    private var nextSample: UInt32?
    private var lastPacketEnd: Double?
    private var samples: [Float] = []

    public init?(flow: DanteFlow, channel: Int) {
        guard flow.isValid, (0..<flow.channels).contains(channel) else { return nil }
        self.flow = flow
        self.channel = channel
        decoder = LTCDecoder(sampleRate: Double(flow.sampleRate))
    }

    public struct Block {
        public let peak: Float
        public let frames: [(frame: LTCFrame, time: Double)]
    }

    /// The nine-byte header has an opaque first byte, then seconds and
    /// samples within that second, both big-endian. Ignore late duplicates.
    /// On loss, never splice the two halves of an LTC word together.
    public mutating func decode(_ packet: UnsafeRawBufferPointer, at arrival: Double) -> Block? {
        let width = flow.bits / 8
        let stride = flow.channels * width
        let payload = packet.count - 9
        guard payload > 0, packet.count <= 1_500, payload % stride == 0 else { return nil }
        let count = payload / stride
        if let expected = flow.framesPerPacket, expected != count { return nil }
        let seconds = UInt32(bigEndian: packet.loadUnaligned(fromByteOffset: 1, as: UInt32.self))
        let offset = UInt32(bigEndian: packet.loadUnaligned(fromByteOffset: 5, as: UInt32.self))
        guard offset < flow.sampleRate else { return nil }
        let position = seconds &* UInt32(flow.sampleRate) &+ offset
        var packetEnd = arrival
        if let nextSample, let lastPacketEnd {
            let delta = Int32(bitPattern: position &- nextSample)
            let timedOut = arrival - lastPacketEnd > 0.25
            if !timedOut && delta < 0 { return nil }
            if timedOut || delta != 0 {
                decoder = LTCDecoder(sampleRate: Double(flow.sampleRate))
                samplesFed = 0
            } else {
                // Contiguous audio keeps its sample spacing even when the
                // socket drains a burst. Allow 1 ms/s for clock drift, and
                // never put a sample later than the packet containing it.
                let duration = Double(count) / Double(flow.sampleRate)
                packetEnd = min(arrival, lastPacketEnd + duration * 1.001)
            }
        }
        nextSample = position &+ UInt32(count)
        lastPacketEnd = packetEnd

        // Interleaved signed big-endian PCM. Left-align the sample in an
        // Int32 so every word length has the same sign bit and scale.
        samples.removeAll(keepingCapacity: true)
        var peak: Float = 0
        var index = 9 + channel * width
        for _ in 0..<count {
            var word = Int32(packet[index]) << 24 | Int32(packet[index + 1]) << 16
            if width >= 3 { word |= Int32(packet[index + 2]) << 8 }
            if width == 4 { word |= Int32(packet[index + 3]) }
            let sample = Float(word) / 2_147_483_648
            samples.append(sample)
            peak = max(peak, abs(sample))
            index += stride
        }
        samplesFed += count
        let frames = decoder.decode(samples).map { frame in
            (frame, packetEnd + Double(frame.startSample - samplesFed) / Double(flow.sampleRate))
        }
        return Block(peak: peak, frames: frames)
    }
}
