// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import TrigITEngine
import TrigITStorage

/// A private snapshot, a return file and a control pipe belong to one run.
/// The helper never receives the open document's path. EOF also stops it if
/// TrigIT exits unexpectedly.
@MainActor
final class DashboardSession: ObservableObject {
    @Published private(set) var url: URL?
    @Published private(set) var stopping = false
    private let process = Process()
    private let control = Pipe()
    private let output = Pipe()
    private var timeout: Task<Void, Never>?
    private var failure: String?
    let original: ShowSet
    let originalURL: URL?
    private let originalBytes: Data?
    let directory: URL
    var returned: URL { directory.appendingPathComponent("Dashboard.trigit") }

    static var helper: URL {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" {
            return bundle.appendingPathComponent("Contents/Helpers/TrigITDashboard")
        }
        let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../ffgl-plugin/build").standardizedFileURL
        let debug = build.appendingPathComponent("TrigITDashboard")
        return FileManager.default.isExecutableFile(atPath: debug.path)
            ? debug : build.appendingPathComponent("mac-dashboard/TrigITDashboard")
    }

    init(set: ShowSet, document: URL?, executable: URL, artNetPort: UInt16 = 6454) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The dashboard helper is missing. Rebuild or reinstall TrigIT."])
        }
        original = set
        originalURL = document
        originalBytes = document.flatMap { try? Data(contentsOf: $0) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TrigIT-\(UUID().uuidString)", isDirectory: true)
        directory = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let snapshot = folder.appendingPathComponent("Current.trigit")
        do {
            let bytes = try SetFile.encode(set)
            guard bytes.count <= 4 * 1024 * 1024 else {
                throw CocoaError(.fileReadTooLarge, userInfo: [NSLocalizedDescriptionKey: "The dashboard accepts Sets up to 4 MiB."])
            }
            try bytes.write(to: snapshot, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        process.executableURL = executable
        process.arguments = ["--set", snapshot.path, "--port", "0", "--artnet-port", String(artNetPort), "--no-browser", "--host", "Mac",
                             "--stdin-control", "--return-set", returned.path]
        process.standardInput = control
        process.standardOutput = output
    }

    /// The dashboard may run for an entire show. An external edit made
    /// during the session must not be overwritten when importing the result.
    func canImport(into set: ShowSet, at document: URL?) -> Bool {
        guard set == original, let document, document == originalURL, let originalBytes else { return false }
        return (try? Data(contentsOf: document)) == originalBytes
    }

    static func localURL(from line: String) -> URL? {
        let prefix = "READY http://127.0.0.1:"
        guard line.hasPrefix(prefix), line.hasSuffix("/"),
              let port = UInt16(line.dropFirst(prefix.count).dropLast()), port != 0,
              line == "\(prefix)\(port)/" else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/")
    }

    func launch(open: @escaping (URL) -> Void, ended: @escaping (String?) -> Void) throws {
        process.terminationHandler = { [weak self] child in
            Task { @MainActor in
                guard let self else { return }
                self.timeout?.cancel()
                if !self.stopping || child.terminationStatus != 0 {
                    self.failure = self.failure ?? "The dashboard stopped unexpectedly. The Mac show remains disarmed."
                }
                self.stopping = true
                ended(self.failure)
            }
        }
        try process.run()
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, self.url == nil else { return }
            self.failure = "The dashboard did not start in time."
            self.stop()
        }
        Task { [weak self, output] in
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    guard let self, !self.stopping, self.url == nil,
                          let url = Self.localURL(from: line) else { continue }
                    self.timeout?.cancel()
                    self.url = url
                    open(url)
                }
            } catch {
                self?.failure = "Couldn’t read the dashboard address."
                self?.stop()
            }
        }
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        timeout?.cancel()
        try? control.fileHandleForWriting.close()
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self, self.process.isRunning else { return }
            self.process.terminate()
        }
    }
}

/// While the browser owns the show, keep the Mac's controls out of reach.
/// The session remains accessible if the operator closes the browser tab.
struct DashboardSessionView: View {
    @ObservedObject var session: DashboardSession

    var body: some View {
        VStack(spacing: 18) {
            if session.stopping {
                ProgressView("Stopping dashboard…")
            } else if let url = session.url {
                Label("Dashboard running", systemImage: "safari")
                    .font(TrigType.pageTitle)
                    .accessibilityAddTraits(.isHeader)
                Text("The Mac show is paused. The dashboard follows Art-Net or Dante timecode and sends OSC only.")
                    .foregroundStyle(.secondary)
                Text(url.absoluteString).font(TrigType.code).textSelection(.enabled)
                HStack(spacing: 12) {
                    Button("Open Dashboard") { NSWorkspace.shared.open(url) }
                        .keyboardShortcut(.defaultAction)
                    Button("Stop Dashboard", role: .destructive) { session.stop() }
                        .help("Disarm and stop the dashboard, then review applied changes.")
                }
                Text("Apply edits in the browser before stopping to bring them back to TrigIT.")
                    .font(TrigType.secondary)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView("Starting dashboard…")
                Button("Cancel") { session.stop() }.keyboardShortcut(.cancelAction)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 450)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Web Dashboard")
        .navigationSubtitle(session.original.name)
    }
}
