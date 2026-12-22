// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Darwin

/// One TrigIT at a time: a second copy (the launch agent starting while TrigIT
/// is open, say) would take the running one for crashed, arm itself and send
/// every Action twice.
enum SingleInstance {
    /// Held open for as long as TrigIT runs; the system drops it if TrigIT dies.
    private static var lock: Int32 = -1

    /// Ends this copy, showing the other, if another is running. Call before
    /// anything else reads or writes TrigIT's state.
    static func claimOrExit() {
        let folder = ShowModel.applicationSupport
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        lock = open(folder.appendingPathComponent("running.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        // If the lock can't be made at all, run: better two copies than none.
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK else { return }
        if let bundleID = Bundle.main.bundleIdentifier {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first { $0.processIdentifier != getpid() }?.activate(options: [])
        }
        FileHandle.standardError.write(Data("TrigIT is already running\n".utf8))
        exit(0) // a normal end, so the launch agent doesn't try again
    }
}
