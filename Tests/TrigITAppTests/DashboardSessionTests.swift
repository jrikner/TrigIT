// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import TrigITEngine
import TrigITStorage
import XCTest
@testable import TrigITApp

final class DashboardSessionTests: XCTestCase {
    @MainActor
    func testOnlyAcceptsReadyLoopbackAddress() async {
        XCTAssertEqual(DashboardSession.localURL(from: "READY http://127.0.0.1:7318/")?.port, 7318)
        for line in ["READY http://127.0.0.1:0/", "READY http://127.0.0.1:70000/",
                     "READY http://127.0.0.1:1@other.invalid/", "READY http://127.0.0.1:123/path", "other"] {
            XCTAssertNil(DashboardSession.localURL(from: line))
        }
    }

    @MainActor
    func testPreflightRejectsMissingHelperAndOversizeSnapshot() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try DashboardSession(set: ShowSet(), document: nil, executable: missing))
        let huge = ShowSet(name: String(repeating: "A", count: 4 * 1024 * 1024))
        XCTAssertThrowsError(try DashboardSession(set: huge, document: nil, executable: URL(fileURLWithPath: "/usr/bin/true")))
    }

    @MainActor
    func testSnapshotAndExternalEditProtection() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).trigit")
        defer { try? FileManager.default.removeItem(at: file) }
        let original = ShowSet.example
        try SetFile.write(original, to: file)
        let session = try DashboardSession(set: original, document: file, executable: URL(fileURLWithPath: "/usr/bin/true"))
        defer { try? FileManager.default.removeItem(at: session.directory) }
        let snapshot = session.directory.appendingPathComponent("Current.trigit")
        XCTAssertEqual(try SetFile.read(from: snapshot), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.returned.path))
        XCTAssertTrue(session.canImport(into: original, at: file))
        XCTAssertFalse(session.canImport(into: ShowSet(), at: file))
        try SetFile.write(ShowSet(), to: file)
        XCTAssertFalse(session.canImport(into: original, at: file))
        XCTAssertEqual(try SetFile.read(from: snapshot), original)
    }

    @MainActor
    func testCancellingStartupLeavesNoReturnFile() async throws {
        let executable = DashboardSession.helper
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw XCTSkip("Build the TrigITDashboard CMake target for the process handoff test.")
        }
        let session = try DashboardSession(set: ShowSet.example, document: nil, executable: executable, artNetPort: 0)
        defer { try? FileManager.default.removeItem(at: session.directory) }
        let exited = expectation(description: "Dashboard stopped")
        try session.launch { _ in
            XCTFail("Opening a browser after Cancel")
        } ended: { problem in
            XCTAssertNil(problem)
            exited.fulfill()
        }
        session.stop()
        session.stop()
        await fulfillment(of: [exited], timeout: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.returned.path))
    }

    @MainActor
    func testDashboardAppliesToPrivateCopyAndReturnsOnEOF() async throws {
        let executable = DashboardSession.helper
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw XCTSkip("Build the TrigITDashboard CMake target for the process handoff test.")
        }
        let original = ShowSet(name: "Opening")
        let session = try DashboardSession(set: original, document: nil, executable: executable, artNetPort: 0)
        defer { session.stop(); try? FileManager.default.removeItem(at: session.directory) }
        let ready = expectation(description: "Dashboard ready")
        let exited = expectation(description: "Dashboard stopped")
        try session.launch { _ in
            ready.fulfill()
        } ended: { problem in
            XCTAssertNil(problem)
            exited.fulfill()
        }
        await fulfillment(of: [ready], timeout: 12)
        let url = try XCTUnwrap(session.url)
        typealias Object = [String: Any]
        func request(_ path: String, _ body: Object? = nil) async throws -> Object {
            var request = URLRequest(url: url.appendingPathComponent("api/\(path)"), timeoutInterval: 3)
            request.setValue("1", forHTTPHeaderField: "X-TrigIT")
            if let body {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        }
        let status = try await request("status")
        XCTAssertEqual(status["armed"] as? Bool, false)
        XCTAssertEqual(status["source"] as? String, "file")
        let snapshot = try await request("set")
        let revision = try XCTUnwrap(snapshot["revision"])
        var document = try XCTUnwrap(snapshot["document"] as? Object)
        var edited = try XCTUnwrap(document["set"] as? Object)
        XCTAssertEqual(edited["name"] as? String, original.name)
        edited["name"] = "Edited in browser"
        document["set"] = edited
        let result = try await request("command", ["op": "apply", "document": document, "revision": revision])
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.returned.path))
        session.stop()
        await fulfillment(of: [exited], timeout: 10)
        XCTAssertEqual(try SetFile.read(from: session.returned).name, "Edited in browser")
        XCTAssertEqual(try SetFile.read(from: session.directory.appendingPathComponent("Current.trigit")), original)
    }
}
