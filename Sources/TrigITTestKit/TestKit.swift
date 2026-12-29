// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import TrigITEngine
import TrigITProtocols
import TrigITStorage

/// A kit for testing TrigIT on real gear: a Set, LTC recordings to play into
/// it, and a page that checks the exported Fire Log against what should have
/// happened. The expected results are written from the README's Firing rules,
/// not taken from the Show Engine.
public enum TestKit {
    /// One line the Fire Log must have.
    public struct Expected: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case fired = "Fired", ended = "Ended", jump = "Jump", stop = "Stop", dropout = "Dropout"
        }
        public var kind: Kind
        /// The Song that Fired or Ended.
        public var song: String?
        /// The timecode it Fired or Ended at, or where a Jump landed.
        public var at: String?
        /// How many frames later than `at` is still right.
        public var late: Int
    }

    public struct Test: Sendable {
        public var number: Int
        public var title: String
        /// What the recording does and what must come of it.
        public var about: String
        public var rate: FrameRate
        public var expected: [Expected]
        /// The LTC, with a second of silence at each end.
        public var samples: [Float]

        public var fileName: String { "Test \(number) - \(title).wav" }
    }

    // Every test has the same Songs, in the hour of its number, so one Fire
    // Log can hold every test. The first Song only marks where a test begins.
    private static let spans: [(start: String, end: String)] = [
        ("00:31:00", "00:31:12"),
        ("00:35:00", "00:42:00"),
        ("00:42:01", "00:49:00"), // back to back with the one before
        ("00:52:00", "00:56:00"),
        ("00:58:00", "01:04:00"), // over a minute, where drop-frame skips numbers
    ]

    static func songName(_ test: Int, _ song: Int) -> String {
        song == 0 ? "Test \(test) begins" : "T\(test) Song \(song)"
    }

    /// The Set to open in TrigIT.
    public static let set: ShowSet = {
        let monitor = Destination(id: DestinationID(rawValue: 1), name: "OSC monitor", host: "127.0.0.1", port: 9000)
        var songs: [Song] = []
        for test in tests {
            for (index, span) in spans.enumerated() {
                let id = UInt64(test.number * 100 + index * 10)
                func action(_ offset: UInt64, _ name: String) -> [Action] {
                    guard index > 0 else { return [] }
                    let message = OSCMessage(address: "/trigit/testkit/\(name)", arguments: [.int(Int32(test.number)), .int(Int32(index))])
                    return [Action(id: ActionID(rawValue: id + offset), destinationID: monitor.id, message: .osc(message))]
                }
                songs.append(Song(id: SongID(rawValue: id), name: songName(test.number, index),
                                  start: Timecode("0\(test.number):\(span.start)")!, end: Timecode("0\(test.number):\(span.end)")!,
                                  startActions: action(1, "start"), stopActions: action(2, "stop")))
            }
        }
        return ShowSet(id: SetID(rawValue: 1), name: "TrigIT test kit", songs: songs, destinations: [monitor], stopTime: 2)
    }()

    public static let tests: [Test] = [
        playThrough(1, .fps25, "25 fps"),
        playThrough(2, .fps24, "24 fps"),
        playThrough(3, .fps2997DropFrame, "29.97 drop-frame"),
        playThrough(4, .fps30, "30 fps"),
        stopsAndJumps(5),
        clicksAndDropouts(6),
        smallStepsBack(7),
    ]

    /// Every test after the other, with enough silence between for a Stop.
    public static var allSamples: [Float] {
        let gap = [Float](repeating: 0, count: Int(2 * LTCRecording.sampleRate))
        return Array(tests.map(\.samples).joined(separator: gap))
    }

    /// Writes the kit's files into `folder`, making it if needed.
    public static func write(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try SetFile.write(set, to: folder.appendingPathComponent("TrigIT test kit.trigit"))
        try Data(try checkPage().utf8).write(to: folder.appendingPathComponent("START HERE.html"))
        try LTCRecording.wav(allSamples).write(to: folder.appendingPathComponent("All tests.wav"))
        let single = folder.appendingPathComponent("One at a time")
        try FileManager.default.createDirectory(at: single, withIntermediateDirectories: true)
        for test in tests { try LTCRecording.wav(test.samples).write(to: single.appendingPathComponent(test.fileName)) }
    }

    // MARK: The tests

    /// Collects one test's audio and expected lines. Times are `mm:ss:ff`.
    private struct Builder {
        let number: Int
        var recording: LTCRecording
        var expected: [Expected] = []

        init(_ number: Int, _ rate: FrameRate) {
            self.number = number
            recording = LTCRecording(rate: rate)
            recording.addSilence(seconds: 1)
        }

        func time(_ text: String) -> TimecodeFields {
            let time = Timecode("0\(number):\(text)")!
            return TimecodeFields(hours: time.hours, minutes: time.minutes, seconds: time.seconds, frames: time.frames)
        }

        mutating func play(_ start: String, _ end: String) {
            recording.play(from: time(start), to: time(end))
        }

        mutating func expect(_ kind: Expected.Kind, song: Int? = nil, at: String? = nil, late: Int = 2) {
            expected.append(Expected(kind: kind, song: song.map { songName(number, $0) },
                                     at: at.map { "0\(number):\($0)" }, late: late))
        }

        /// The Song played from its start past its end.
        mutating func expectWhole(_ song: Int, late: Int = 2) {
            expect(.fired, song: song, at: spans[song].start, late: late)
            expectEnd(song, late: late)
        }

        /// A Song Ends on the first frame after its end time.
        mutating func expectEnd(_ song: Int, late: Int = 2) {
            var after = time(spans[song].end)
            after.frames += 1
            expected.append(Expected(kind: .ended, song: songName(number, song), at: after.description, late: late))
        }

        func test(_ title: String, _ about: String) -> Test {
            var recording = recording
            recording.addSilence(seconds: 1)
            return Test(number: number, title: title, about: about, rate: recording.rate,
                        expected: expected, samples: recording.samples)
        }
    }

    private static func playThrough(_ number: Int, _ rate: FrameRate, _ name: String) -> Test {
        var b = Builder(number, rate)
        b.play("00:30:00", "01:07:00")
        for song in spans.indices { b.expectWhole(song) }
        return b.test("Play through at \(name)", "Plays past every Song. Each one fires once and ends once.")
    }

    private static func stopsAndJumps(_ number: Int) -> Test {
        var b = Builder(number, .fps25)
        b.play("00:30:00", "00:38:00")
        b.expectWhole(0)
        b.expect(.fired, song: 1, at: "00:35:00")
        // Stop in Song 1, start again in Song 3: Song 1 doesn't End.
        b.recording.addSilence(seconds: 3)
        b.expect(.stop)
        b.play("00:53:00", "00:54:10")
        b.expect(.fired, song: 3, at: "00:53:00")
        // Stop and carry on in the same Song: it fires again.
        b.recording.addSilence(seconds: 3)
        b.expect(.stop)
        b.play("00:54:10", "00:55:15")
        b.expect(.fired, song: 3, at: "00:54:10")
        // Jumps with no silence: into another Song, inside it, and out of one.
        b.play("00:36:00", "00:38:00")
        b.expect(.jump, at: "00:36:00")
        b.expect(.fired, song: 1, at: "00:36:00")
        b.play("00:40:00", "00:44:00")
        b.expect(.jump, at: "00:40:00")
        b.expectEnd(1)
        b.expect(.fired, song: 2, at: "00:42:01")
        b.play("00:50:00", "00:57:00")
        b.expect(.jump, at: "00:50:00")
        b.expectWhole(3)
        return b.test("Stops and jumps", """
            Stops twice, then jumps three times. A Song fires when timecode lands in it, and again when timecode \
            resumes in it after a Stop. A jump inside a Song fires nothing, and a jump out of a Song doesn't end it.
            """)
    }

    private static func clicksAndDropouts(_ number: Int) -> Test {
        var b = Builder(number, .fps25)
        b.play("00:30:00", "01:07:00")
        b.recording.addClicks(60)
        // Seconds from the recording's start: 1 of silence, then 00:30:00.
        b.recording.mute(at: 8, seconds: 0.48) // 00:37:00, inside Song 1
        b.recording.mute(at: 22.8, seconds: 0.52) // 00:51:20 to 00:52:08, over Song 3's start
        b.expectWhole(0, late: 3)
        b.expect(.fired, song: 1, at: "00:35:00", late: 3)
        b.expect(.dropout)
        b.expectEnd(1, late: 3)
        b.expectWhole(2, late: 3)
        b.expect(.dropout)
        b.expect(.fired, song: 3, at: "00:52:08", late: 3)
        b.expectEnd(3, late: 3)
        b.expectWhole(4, late: 3)
        return b.test("Clicks and dropouts", """
            60 clicks on the line and two half-second dropouts. No click fires a Song. The first dropout is inside \
            Song 1, which doesn't fire again. The second hides the start of Song 3, which fires as soon as timecode is back.
            """)
    }

    private static func smallStepsBack(_ number: Int) -> Test {
        var b = Builder(number, .fps25)
        // Each step goes back 3 frames, just after a Song's start or end.
        b.play("00:30:00", "00:35:02")
        b.play("00:34:23", "00:42:03")
        b.play("00:41:24", "00:56:03")
        b.play("00:55:24", "01:07:00")
        for song in spans.indices { b.expectWhole(song) }
        return b.test("Small steps back", """
            Steps back 3 frames just after Song 1 starts, after Song 2 starts and after Song 3 ends. \
            Each Song still fires once and ends once, and no jump is logged.
            """)
    }
}
