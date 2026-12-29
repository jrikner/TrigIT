// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
import TrigITEngine
import TrigITProtocols
import TrigITStorage
@testable import TrigITTestKit

final class TestKitTests: XCTestCase {
    /// The kit's audio, played through the decoder and the Show Engine as the
    /// app does, must log exactly what the kit says it should.
    func testEveryTestGivesItsExpectedLogPlayedOnItsOwn() {
        for test in TestKit.tests { assertExpected(play(test.samples), [test]) }
    }

    func testEveryTestGivesItsExpectedLogPlayedInOneGo() throws {
        let log = play(TestKit.allSamples)
        assertExpected(log, TestKit.tests)
        // For checking the page by hand or in a browser.
        if let path = ProcessInfo.processInfo.environment["TRIGIT_TEST_KIT_LOG"] {
            try csv(log).write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// A player and an interface change the level, polarity and sample rate.
    func testInvertedQuietNoisyPlaybackGivesTheSameLog() {
        var state: UInt64 = 7
        let samples = TestKit.allSamples.map { sample -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return sample * -0.2 + (Float(state >> 40) / Float(1 << 24) - 0.5) * 0.004
        }
        assertExpected(play(samples), TestKit.tests)
    }

    /// libltc is independent of TrigIT; its recordings are fixtures of the protocol tests.
    func testTheAudioMatchesLibltc() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TrigITProtocolsTests/Fixtures")
        for (name, rate, start, count) in [
            ("libltc-24fps-01-00-58-00", FrameRate.fps24, [1, 0, 58, 0], 72),
            ("libltc-25fps-01-00-58-00", .fps25, [1, 0, 58, 0], 75),
            ("libltc-2997df-00-00-58-00", .fps2997DropFrame, [0, 0, 58, 0], 90),
        ] {
            let reference = try Data(contentsOf: fixtures.appendingPathComponent(name + ".u8")).map { $0 > 128 }
            let from = TimecodeFields(hours: start[0], minutes: start[1], seconds: start[2], frames: start[3])
            var recording = LTCRecording(rate: rate)
            recording.play(from: from, to: from.advanced(by: count, rate: rate))
            let ours = recording.samples.map { $0 > 0 }
            let length = min(ours.count, reference.count)
            // The same level all the way, but for a few samples at each edge.
            let agree = (0..<length).filter { ours[$0] == reference[$0] }.count
            let share = Double(max(agree, length - agree)) / Double(length)
            XCTAssertGreaterThan(share, 0.9, name)
        }
    }

    func testTheKitsFilesAreWrittenAndTheSetOpens() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trigit-kit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try TestKit.write(to: folder)
        let set = try SetFile.read(from: folder.appendingPathComponent("TrigIT test kit.trigit"))
        XCTAssertEqual(set, TestKit.set)
        XCTAssertEqual(set.songs.count, 35)
        let wav = try Data(contentsOf: folder.appendingPathComponent("All tests.wav"))
        XCTAssertEqual(wav.count, 44 + TestKit.allSamples.count * 2)
        for test in TestKit.tests {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("One at a time/\(test.fileName)").path))
        }
        XCTAssertFalse(try TestKit.checkPage().contains("/*TESTS*/"))
    }

    // MARK: Helpers

    private struct Line {
        var timecode: Timecode?
        var kind: String
        var song: String?
        var at: Timecode?
        var detail: String
    }

    /// What the app would log, from the same calls it makes: blocks of audio
    /// to the decoder, its frames to the engine, and a tick every block.
    private func play(_ samples: [Float]) -> [Line] {
        let rate = LTCRecording.sampleRate
        var decoder = LTCDecoder(sampleRate: rate)
        var engine = ShowEngine(set: TestKit.set, armed: true)
        var playhead: Timecode?
        var lines: [Line] = []
        func name(_ id: SongID) -> String { TestKit.set.songs.first { $0.id == id }!.name }
        func log(_ events: [EngineEvent]) {
            for event in events {
                switch event {
                case .playheadMoved(let timecode): playhead = timecode
                case .fired(let id, _):
                    lines.append(Line(timecode: playhead, kind: "Fired", song: name(id), at: playhead, detail: "Fired \(name(id))"))
                case .ended(let id, _):
                    lines.append(Line(timecode: playhead, kind: "Ended", song: name(id), at: playhead, detail: "\(name(id)) ended (played past its end)"))
                case .jumped(let from, let to):
                    lines.append(Line(timecode: playhead, kind: "Jump", at: to, detail: "Jump \(from) → \(to)"))
                case .stopped: lines.append(Line(timecode: playhead, kind: "Stop", detail: "Timecode stopped"))
                case .dropout(let seconds):
                    lines.append(Line(timecode: playhead, kind: "Dropout", detail: "Timecode dropout: \(Int((seconds * 1000).rounded())) ms gap"))
                case .send(let outgoing):
                    let stop = outgoing.reason == .ending ? " (Stop Action)" : ""
                    lines.append(Line(timecode: playhead, kind: "Sent", detail: "\(name(outgoing.songID))\(stop) → OSC monitor: /trigit/testkit"))
                default: break
                }
            }
        }
        // Two seconds more, so a Stop at the end is noticed too.
        let samples = samples + [Float](repeating: 0, count: Int(2.5 * rate))
        for start in stride(from: 0, to: samples.count, by: 512) {
            let end = min(start + 512, samples.count)
            for frame in decoder.decode(Array(samples[start..<end])) {
                let timecode = Timecode(hours: frame.hours, minutes: frame.minutes, seconds: frame.seconds, frames: frame.frames)!
                log(engine.handle(TimecodeReading(timecode: timecode, frameRate: frame.frameRate, source: .ltc,
                                                  timestamp: Double(frame.startSample) / rate)))
            }
            log(engine.tick(at: Double(end) / rate))
        }
        return lines
    }

    private func assertExpected(_ log: [Line], _ tests: [TestKit.Test], file: StaticString = #filePath, line: UInt = #line) {
        let checked = log.filter { $0.kind != "Sent" }
        // A test starts when its marker fires.
        let starts = checked.indices.filter { checked[$0].kind == "Fired" && checked[$0].song!.hasPrefix("Test ") }
        XCTAssertEqual(starts.map { checked[$0].song! }, tests.map { "Test \($0.number) begins" }, file: file, line: line)
        guard starts.count == tests.count else { return }
        for (index, test) in tests.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1] : checked.endIndex
            var run = Array(checked[starts[index]..<end])
            // Between tests, the silence is a Stop.
            if run.last?.kind == "Stop" { run.removeLast() }
            XCTAssertEqual(run.map { "\($0.kind) \($0.song ?? "")" }, test.expected.map { "\($0.kind.rawValue) \($0.song ?? "")" },
                           "test \(test.number)", file: file, line: line)
            for (got, want) in zip(run, test.expected) {
                guard let text = want.at, let at = got.at, let expected = Timecode(text) else { continue }
                let late = at.frameIndex(at: test.rate) - expected.frameIndex(at: test.rate)
                XCTAssertTrue((0...want.late).contains(late), "test \(test.number): \(got.detail) at \(at), not \(text)",
                              file: file, line: line)
            }
        }
    }

    /// The log as the app exports it.
    private func csv(_ log: [Line]) -> String {
        "time,timecode,event,detail\n" + log.map {
            "2026-01-01T00:00:00.000Z,\($0.timecode?.description ?? ""),\($0.kind),\"\($0.detail)\"\n"
        }.joined()
    }
}
