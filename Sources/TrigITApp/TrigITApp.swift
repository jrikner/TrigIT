// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

@main
struct TrigITApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = ShowModel()

    var body: some Scene {
        WindowGroup("TrigIT") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 960, minHeight: 620)
        }
        .defaultSize(width: 1280, height: 800)
        .commands { SetCommands(model: model) }
    }
}

/// File and Edit menu commands for the one open Set.
struct SetCommands: Commands {
    @ObservedObject var model: ShowModel
    private var editingDisabled: Bool { model.isShowLocked || model.dashboard != nil }

    var body: some Commands {
        // The attribution is a GPL §7(b) term (see NOTICE): modified versions keep it here.
        CommandGroup(replacing: .appInfo) {
            Button("About TrigIT") {
                NSApp.orderFrontStandardAboutPanel(options: [
                    .applicationName: "TrigIT",
                    .credits: NSAttributedString(
                        string: "Originally created by Jonathan Rikner.\nLicensed under GPL-3.0-or-later.",
                        attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]),
                ])
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Set…") { model.chooseAndCreateNew() }
                .keyboardShortcut("n")
                .disabled(editingDisabled)
            Button("Open Set…") { model.chooseAndOpen() }
                .keyboardShortcut("o")
                .disabled(editingDisabled)
            Menu("Open Recent") {
                ForEach(model.recentDocuments, id: \.self) { url in
                    Button(url.deletingPathExtension().lastPathComponent) { model.open(url) }
                }
            }
            .disabled(editingDisabled || model.recentDocuments.isEmpty)
            Divider()
            Button("New Song") { model.newSong() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(editingDisabled)
            Button("New Destination") { model.newDestination() }
                .disabled(editingDisabled)
            Divider()
            Button("Save As…") { model.chooseAndSaveAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(model.dashboard != nil)
            Button("Show in Finder") { model.showInFinder() }
                .disabled(model.documentURL == nil || model.dashboard != nil)
            Button("Previous Versions…") { model.showingVersions = true }
                .disabled(model.documentURL == nil || model.dashboard != nil)
            Divider()
            Menu("Export") {
                Button("grandMA3 Timecode Show…") { model.showingMA3Export = true }
                    .disabled(model.dashboard != nil)
            }
        }
        CommandGroup(before: .toolbar) {
            Button("Show") { model.setMode(.show) }
                .keyboardShortcut("1")
                .disabled(model.dashboard != nil)
            Button("Edit") { model.setMode(.edit) }
                .keyboardShortcut("2")
                .disabled(editingDisabled)
            Divider()
        }
        CommandMenu("Show") {
            Button("Open Dashboard") { model.openDashboard() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(model.isShowLocked || model.showingWelcome || model.openingSetName != nil)
            if let dashboard = model.dashboard {
                Button("Stop Dashboard") { dashboard.stop() }
            }
            Divider()
            Button(model.isArmed ? "Disarm" : "Arm") { model.setArmed(!model.isArmed) }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(model.dashboard != nil)
            Button(model.isShowLocked ? "Turn Off Show Lock" : "Turn On Show Lock") { model.setShowLocked(!model.isShowLocked) }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(model.dashboard != nil)
            Divider()
            let simulator = model.source == .simulator || model.backupSource == .simulator
            Button(model.simulator.isPlaying ? "Stop Simulator" : "Play Simulator") {
                if model.simulator.isPlaying { model.stop() } else { model.play() }
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(!simulator || model.dashboard != nil)
        }
        CommandGroup(replacing: .help) {
            Button("TrigIT Help") { NSWorkspace.shared.open(URL(string: "https://github.com/jrikner/TrigIT#readme")!) }
        }
        CommandGroup(before: .windowList) {
            Button("Welcome to TrigIT") { model.showingWelcome = true }
                .disabled(editingDisabled)
            Divider()
        }
        // Every edit is saved as it happens, so there is no Save command.
        CommandGroup(replacing: .saveItem) {}
        // Undo works on the whole Set, so it also covers what was typed in fields.
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") { model.undo() }
                .keyboardShortcut("z")
                .disabled(!model.canUndo || editingDisabled)
            Button("Redo") { model.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!model.canRedo || editingDisabled)
        }
    }
}

/// Launched with `swift run`, the executable has no app bundle, so make it a
/// regular foreground app with a Dock icon and a focused window.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Held for as long as TrigIT runs: see applicationDidFinishLaunching.
    private var timingActivity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Without this, App Nap slows the 100 Hz clock whenever TrigIT isn't the
        // front app, and timecode showed 230-320 ms dropouts in the background.
        // Idle system sleep is still allowed.
        timingActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Following timecode and firing Actions on time")
        NSApp.setActivationPolicy(.regular)
        // One window per Set: no tab bar, whose + would open a second window on the same Set.
        NSWindow.allowsAutomaticWindowTabbing = false
        // Without a bundle (`swift run`) the Dock would show a generic icon.
        if Bundle.main.bundleIdentifier == nil { NSApp.applicationIconImage = AppIcon.image }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = ShowModel.current, let dashboard = model.dashboard else { return .terminateNow }
        model.quittingDashboard = true
        dashboard.stop()
        return .terminateLater
    }

    /// Writes any unsaved change before TrigIT quits.
    func applicationWillTerminate(_ notification: Notification) {
        ShowModel.current?.saveNow()
        ShowModel.markQuitCleanly()
    }
}
