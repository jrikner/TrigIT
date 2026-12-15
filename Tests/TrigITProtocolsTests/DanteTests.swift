// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import TrigITProtocols
import XCTest

final class DanteTests: XCTestCase {
    private let group = "239.255.24.99"

    func testBundleTXTDescribesMediaPortAndLayout() throws {
        let txt = ["a.0": group, "p.0": "4321", "rate": "48000", "enc": "24", "nchan": "8", "fpp": "16"]
        let flow = try XCTUnwrap(DanteFlow(txt: txt))
        XCTAssertEqual(flow, DanteFlow(group: group, channels: 8, sampleRate: 48_000, bits: 24, framesPerPacket: 16))
        XCTAssertNil(DanteLTCDecoder(flow: flow, channel: -1))
        XCTAssertNil(DanteLTCDecoder(flow: flow, channel: 8))
        for (key, value) in [("a.0", "127.0.0.1"), ("a.0", "239.69.8.8"), ("a.0", "239.255.4.256"),
                             ("a.0", "239.255.01.4"), ("a.0", "239.255.3"), ("p.0", "5004"),
                             ("nchan", "0"), ("nchan", "99999999"), ("rate", "0"), ("enc", "20"),
                             ("fpp", "0"), ("fpp", "16,4"), ("fpp", "99999")] {
            var bad = txt
            bad[key] = value
            XCTAssertNil(DanteFlow(txt: bad), "\(key)=\(value)")
        }
        var alternate = txt
        alternate["enc"] = nil
        alternate["en"] = "0x18"
        XCTAssertEqual(DanteFlow(txt: alternate), flow)
    }

    func testReadsOnlySelectedBigEndianChannelAtEachDepth() throws {
        for bits in DanteFlow.bitDepths {
            let flow = try XCTUnwrap(DanteFlow(group: group, channels: 2, sampleRate: 96_000, bits: bits))
            var decoder = try XCTUnwrap(DanteLTCDecoder(flow: flow, channel: 1))
            var packet: [UInt8] = [2, 0, 0, 0, 1, 0, 1, 0, 0] // sample 65536 of second 1
            for sample: [UInt8] in [[0x10, 0, 0, 0], [0xbf, 0x80, 0, 0]] {
                packet += [0x80, 0, 0, 0].prefix(bits / 8)
                packet += sample.prefix(bits / 8)
            }
            let block = try XCTUnwrap(packet.withUnsafeBytes { decoder.decode($0, at: 1) })
            XCTAssertEqual(block.peak, 0.50390625)
            XCTAssertTrue(block.frames.isEmpty)
        }
    }

    func testRejectsMalformedLateAndDuplicatePacketsAndRecoversAfterSenderRestart() throws {
        let flow = try XCTUnwrap(DanteFlow(group: group, channels: 1, sampleRate: 48_000, bits: 24, framesPerPacket: 1))
        var decoder = try XCTUnwrap(DanteLTCDecoder(flow: flow, channel: 0))
        func read(_ bytes: [UInt8], at time: Double = 0) -> Float? {
            bytes.withUnsafeBytes { decoder.decode($0, at: time)?.peak }
        }
        let packet: [UInt8] = [1, 0, 0, 0, 2, 0, 0, 0, 5, 0x80, 0, 0]
        for end in 0..<packet.count {
            XCTAssertNil(read(Array(packet.prefix(end))))
        }
        XCTAssertNil(read(packet + [0, 0, 0]))
        XCTAssertNil(read([UInt8](repeating: 0, count: 1_503)))
        var invalid = packet
        invalid[5] = 1
        XCTAssertNil(read(invalid))
        XCTAssertEqual(read(packet), 1)
        XCTAssertNil(read(packet))
        var earlier = packet
        earlier[8] = 4
        XCTAssertNil(read(earlier))
        XCTAssertEqual(read(earlier, at: 0.5), 1)
    }

    func testRealLTCOnChannelTwoSurvivesPacketBoundariesSecondsWrapAndDuplicates() throws {
        let frames = try decodeFixture()
        XCTAssertEqual(frames.count, 73)
        for (index, reading) in frames.enumerated() {
            let frame = index + 1
            let seconds = 58 + frame / 25
            XCTAssertEqual(reading.frame.fields, [1, seconds / 60, seconds % 60, frame % 25])
            XCTAssertEqual(reading.frame.frameRate, .fps25)
            XCTAssertEqual(reading.time, 100 + Double(frame) / 25, accuracy: 0.0001)
        }
    }

    func testMissingPacketBreaksTheCurrentWordThenRelocks() throws {
        let frames = try decodeFixture(skipSample: 48_960)
        XCTAssertFalse(frames.contains { $0.frame.fields == [1, 0, 59, 0] })
        XCTAssertEqual(frames.last?.frame.fields, [1, 1, 0, 23])
        XCTAssertGreaterThanOrEqual(frames.count, 70)
        XCTAssertEqual(try XCTUnwrap(frames.last).time, 102.92, accuracy: 0.0001)
    }

    func testBurstAfterNetworkJitterKeepsTheOriginalSampleSpacing() throws {
        let frames = try decodeFixture(burst: true)
        XCTAssertEqual(frames.count, 73)
        for (before, after) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(after.time - before.time, 1.0 / 25, accuracy: 0.0003)
        }
    }

    /// The reference audio is independent of TrigIT. A loud DC signal on
    /// channel one must never reach the decoder or the selected peak meter.
    private func decodeFixture(skipSample: Int? = nil, burst: Bool = false) throws -> [(frame: LTCFrame, time: Double)] {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "libltc-25fps-01-00-58-00", withExtension: "u8",
                                                   subdirectory: "Fixtures"))
        let audio = try Data(contentsOf: file)
        let flow = try XCTUnwrap(DanteFlow(group: group, channels: 2, sampleRate: 48_000, bits: 24, framesPerPacket: 16))
        var decoder = try XCTUnwrap(DanteLTCDecoder(flow: flow, channel: 1))
        var frames: [(frame: LTCFrame, time: Double)] = []
        for start in stride(from: 0, to: audio.count, by: 16) where start != skipSample {
            let second = UInt32.max &+ UInt32(start / 48_000)
            let offset = UInt32(start % 48_000)
            var bytes: [UInt8] = [2]
            for value in [second, offset] {
                withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
            }
            for sample in audio[start..<(start + 16)] {
                bytes += [0x80, 0, 0, sample ^ 0x80, 0, 0]
            }
            // Hold 180 ms of packets and deliver them at the same instant.
            let end = burst && (48_000..<56_640).contains(start) ? 56_640 : start + 16
            let arrival = 100 + Double(end) / 48_000
            let block = try XCTUnwrap(bytes.withUnsafeBytes { decoder.decode($0, at: arrival) })
            XCTAssertLessThan(block.peak, 0.2)
            frames += block.frames
            XCTAssertNil(bytes.withUnsafeBytes { decoder.decode($0, at: arrival) })
        }
        return frames
    }
}
