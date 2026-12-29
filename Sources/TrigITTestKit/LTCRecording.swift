// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import TrigITProtocols

/// Builds an LTC recording piece by piece: timecode, silence, clicks and
/// muted stretches, as mono samples (-1...1).
struct LTCRecording {
    static let sampleRate = 48_000.0
    /// -12 dBFS, a usual level for LTC.
    static let amplitude: Float = 0.25

    let rate: FrameRate
    private(set) var samples: [Float] = []

    init(rate: FrameRate) {
        self.rate = rate
    }

    mutating func addSilence(seconds: Double) {
        samples += [Float](repeating: 0, count: Int(seconds * Self.sampleRate))
    }

    /// Adds timecode running from `start` up to, not including, `end`.
    mutating func play(from start: TimecodeFields, to end: TimecodeFields) {
        let first = start.frameIndex(at: rate)
        var transitions: [Double] = []
        let bitLength = Self.sampleRate / (80 * rate.realFramesPerSecond)
        var time = 0.0
        for index in first..<end.frameIndex(at: rate) {
            for bit in Self.word(TimecodeFields(frameIndex: index, rate: rate), rate: rate) {
                transitions.append(time)
                if bit == 1 { transitions.append(time + bitLength / 2) }
                time += bitLength
            }
        }

        // A one-pole low-pass gives the edges about a 40 µs rise time.
        let alpha = Float(1 - exp(-1 / (Self.sampleRate * 0.000_02)))
        var level = -Self.amplitude, smoothed = samples.last ?? 0, next = 0
        for n in 0..<Int(time) {
            while next < transitions.count, transitions[next] <= Double(n) {
                level = -level
                next += 1
            }
            smoothed += alpha * (level - smoothed)
            samples.append(smoothed)
        }
    }

    /// Silences `seconds` of what is there, starting `offset` seconds in.
    mutating func mute(at offset: Double, seconds: Double) {
        let from = Int(offset * Self.sampleRate)
        for i in from..<from + Int(seconds * Self.sampleRate) { samples[i] = 0 }
    }

    /// Adds `count` clicks of 2 to 12 samples at places that look random but
    /// are the same every time.
    mutating func addClicks(_ count: Int) {
        var state: UInt64 = 1
        func random(below limit: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(limit))
        }
        for _ in 0..<count {
            let at = random(below: samples.count - 12), width = 2 + random(below: 11)
            let level = random(below: 2) == 0 ? Self.amplitude : -Self.amplitude
            for i in at..<at + width { samples[i] = level }
        }
    }

    /// The 80 bits of one LTC frame (SMPTE 12M), user bits 0.
    static func word(_ time: TimecodeFields, rate: FrameRate) -> [UInt8] {
        var bits = [UInt8](repeating: 0, count: 80)
        func put(_ value: Int, at from: Int, count: Int) {
            for i in 0..<count { bits[from + i] = UInt8(value >> i & 1) }
        }
        put(time.frames % 10, at: 0, count: 4)
        put(time.frames / 10, at: 8, count: 2)
        bits[10] = rate.isDropFrame ? 1 : 0
        put(time.seconds % 10, at: 16, count: 4)
        put(time.seconds / 10, at: 24, count: 3)
        put(time.minutes % 10, at: 32, count: 4)
        put(time.minutes / 10, at: 40, count: 3)
        put(time.hours % 10, at: 48, count: 4)
        put(time.hours / 10, at: 56, count: 2)
        bits.replaceSubrange(64..<80, with: [0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1])
        // Polarity correction: an even number of 0s, so every word starts with
        // the same level change. Bit 59 at 25 fps, bit 27 otherwise.
        if bits.filter({ $0 == 0 }).count % 2 == 1 { bits[rate == .fps25 ? 59 : 27] = 1 }
        return bits
    }

    /// A 16-bit mono WAV file of `samples`.
    static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2), rate = UInt32(sampleRate)
        data.append(contentsOf: "RIFF".utf8); put(36 + bytes)
        data.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(16))
        put(UInt16(1)); put(UInt16(1)); put(rate); put(rate * 2); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: "data".utf8); put(bytes)
        for sample in samples { put(Int16((max(-1, min(1, sample)) * 32_767).rounded())) }
        return data
    }
}
