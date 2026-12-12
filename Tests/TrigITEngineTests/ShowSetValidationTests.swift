// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
import TrigITEngine
import TrigITProtocols

final class ShowSetValidationTests: XCTestCase {
    func testOverlappingSongPairs() {
        let a = Song(id: SongID(rawValue: 1), name: "A", start: tc("01:00:00:00"), end: tc("01:05:00:00"))
        let b = Song(id: SongID(rawValue: 2), name: "B", start: tc("01:04:00:00"), end: tc("01:08:00:00"))
        let c = Song(id: SongID(rawValue: 3), name: "C", start: tc("02:00:00:00"), end: tc("02:01:00:00"))
        let set = ShowSet(songs: [a, b, c])
        let pairs = set.overlappingSongPairs()
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(pairs[0].0.id, a.id)
        XCTAssertEqual(pairs[0].1.id, b.id)
    }

    func testValidHost() {
        XCTAssertTrue(Destination.isValidHost("127.0.0.1"))
        XCTAssertTrue(Destination.isValidHost("resolume.local"))
        XCTAssertTrue(Destination.isValidHost("2.255.255.255"))
        XCTAssertFalse(Destination.isValidHost(""))
        XCTAssertFalse(Destination.isValidHost("   "))
        XCTAssertFalse(Destination.isValidHost("bad host"))
        XCTAssertFalse(Destination.isValidHost("one two"))
        XCTAssertFalse(Destination.isValidHost(":"))
        XCTAssertFalse(Destination.isValidHost("..."))
        XCTAssertFalse(Destination.isValidHost("_"))
    }

    func testValidIPv4Host() {
        XCTAssertTrue(Destination.isValidIPv4Host("127.0.0.1"))
        XCTAssertTrue(Destination.isValidIPv4Host("2.255.255.255"))
        XCTAssertFalse(Destination.isValidIPv4Host("resolume.local"))
        XCTAssertFalse(Destination.isValidIPv4Host("1.2.3"))
        XCTAssertFalse(Destination.isValidIPv4Host("1.2.3.256"))
        XCTAssertFalse(Destination.isValidIPv4Host("01.2.3.4"))
    }
}
