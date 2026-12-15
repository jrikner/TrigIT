# TrigIT for Resolume

Originally created by Jonathan Rikner.

**FFGL 0.3.0 preview.** Run the Show Engine inside Resolume. Video passes through unchanged unless you enable the timecode overlay. The dashboard runs from the plugin itself, so you can close the browser during playback.

## Install

1. Get the plugin. Until a release carries it, CI builds it: run the **CI** workflow on GitHub (Actions > CI > Run workflow) and download `TrigIT-FFGL-macOS` or `TrigIT-FFGL-Windows` from the run. Or build it, below.
2. Copy `TrigIT.bundle` (Mac) or `TrigIT.dll` (Windows) to Resolume's extra effects folder: `Documents/Resolume Arena/Extra Effects`.
3. On a Mac, a downloaded plugin is quarantined. Clear it once in Terminal: `xattr -dr com.apple.quarantine ~/Documents/Resolume\ Arena/Extra\ Effects/TrigIT.bundle`
4. Restart Resolume. **TrigIT** is in the Effects list.

## Quick start

1. Drag **TrigIT** onto the **Composition** so it runs for the whole show. The picture passes through unchanged.
2. Switch on OSC input in Resolume's Preferences. The default port is 7000. Check which program owns that port under **Edit → Timecode** in the dashboard. If another application has 7000, choose a free port in both Arena and the Set. Choose one way to enter cues.
   - **Dashboard**. Click **Open dashboard** at the end of the effect controls, or open [127.0.0.1:7318](http://127.0.0.1:7318/) on this computer. Choose **Edit**, import a Set or add Songs, and check the OSC Destination. Apply while disarmed. Export a copy for later.
   - **Cues**, typed in Resolume, no file needed. For each, **Cue n time** is a timecode such as `01:00:00:00` and **Cue n column** is the Resolume column to launch. When the timecode reaches a Cue's time, or jumps to anywhere between it and the next Cue, its column launches. Instead of a column number you can type any OSC address and its arguments, such as `/composition/layers/2/clear 1`. Two Cues with the same time both fire. **Cue OSC port** is Resolume's OSC input port.
   - For **Set**, open a `.trigit` file from the Mac app or the grandMA3 plugin. A Set supports end times, Stop Actions and other Destinations. To reach Resolume itself, use `127.0.0.1` and Arena's OSC input port in the Set. Clear **both fields of every Cue** to enable the file. Even a partially entered Cue takes precedence over it.
3. Send Art-Net Timecode to this computer, UDP port 6454. Broadcast is safest: if Resolume or another program also listens for Art-Net on this computer, a packet sent to the computer's own address may reach only one of them.
4. Switch **Show timecode** on. The Playhead works even before entering Cues. Dashes mean no timecode has arrived. Grey means disarmed, green means Armed, amber means rehearsal, and red indicates a timecode or input port problem. Switch the overlay off for the show.
5. Switch **Armed** on before entering the first Cue. Arming inside a Song does not fire it. To stop triggers, turn **Armed** off. Video bypass can leave the background engine running.

Resolume saves the effect parameters with the composition. Disarm before saving or removing an effect. Dashboard settings, rehearsal, lock and recorded takes last only for this session. What fired, and anything that could not be sent, is written to Resolume's log, each line starting `TrigIT:`.

The plugin loads the Set when you choose it and when the composition opens. After changing the file, choose it again. Clearing the file or choosing an unreadable or invalid Set removes the previous file's Actions.

Use the effect once. More copies share one engine, so nothing fires twice, but they also share the Set, the Cues and Armed: the last one changed wins.

## Show and Edit

**Show** keeps the live time, current Song, next Song, countdown and Set together. Select a Song deliberately before pressing **GO**. GO runs its Start Actions once and leaves the timecode position alone. GO requires Armed. **Disarm** cancels queued triggers and stops further sends. It cannot recall a packet already sent.

**Edit** lets you change Song times, OSC Start and Stop Actions, arguments and Destinations. Use a numeric IPv4 address. The browser has no 16-Cue limit. Its import and command payload limit is 4 MiB. Other Action types are retained but skipped during playback. The plugin sends OSC only. It does not process MIDI notes.

**Apply Set** replaces the running Set for this plugin session. Browser edits stay in draft until applied. A stale browser cannot overwrite a more recent change. To return to the latest file or typed FFGL Cues, disarm and choose **Edit → Destinations → Restore FFGL Set**. **Export** downloads a .trigit file. For a permanent setup, select that file in the FFGL Set control, clear the typed Cues, restore FFGL control, and save the composition while disarmed. Export does not save the input settings.

### Before going live

- **Rehearsal** mutes OSC for both automatic triggers and manual GO. Arm in rehearsal and watch the Fire Log. Disarm to leave rehearsal, then check the destination before arming live.
- **Offset** shifts the input by up to 300 frames in either direction. A positive offset fires earlier. A negative offset delays cues. The playhead displays the adjusted time. Drop-frame numbering and midnight wrapping are handled by the engine.
- **Show Lock** protects the active Set and settings, including against FFGL parameter edits. Disarm remains available. Disarm to unlock. Host edits made while locked take effect on unlock if the dashboard has no active override.
- **Fire Log** retains the most recent 64 entries. A successful send means the operating system accepted a UDP datagram. Confirm the result in Arena.

### Native Dante and backup timecode

Use an existing native Dante multicast audio flow containing LTC. In **Edit → Timecode**, choose Dante LTC and enter the multicast group (239.255.x.y, UDP 4321), local interface IPv4 address (0.0.0.0 uses the default interface), flow channel count, one-based LTC channel, sample rate and bit depth. Match the transmitter. The plugin listens passively and does not create routes or require a virtual soundcard. It has no Dante unicast, PTP playout or automatic discovery.

For redundancy, select Art-Net with Dante backup or Dante with Art-Net backup. Feed both inputs matching, synchronized timecode. After 250 ms without the active source, the next reading from a healthy backup takes over. The engine stays on that source until loss or Stop. An unsynchronized input can jump to another Song. Test both directions in rehearsal before a show.

### Record column triggers

1. Disarm and send timecode. Set Arena's OSC feedback output to 127.0.0.1 on a separate unused UDP port, for example 17038. Route column connect messages such as `/composition/columns/4/connect`.
2. Under **Edit → Timecode**, enter that feedback port and start recording. Only positive presses received with a live playhead are captured. Recording blocks arming. Use **Capture at Playhead** for one column without a feedback route.
3. Stop recording, copy the take into the draft and check the times and overlaps. Apply and export to keep it. A take holds up to 4,096 triggers. Clear it explicitly before starting a fresh take.

### Phone or tablet

In Show or Edit on the host computer, choose **Devices → Enable Network Access**. Scan the QR code or open the displayed address on a second device and enter the six-digit code. It works once for five minutes. **New Code** adds another device and **Reset Link** revokes old access. **Stop Sharing** closes the network port. A paired device has full show control over unencrypted HTTP. Use a trusted private network. See the [dashboard guide](../docs/dashboard.md) for all platforms.

## Checking the signal

- **Dashes stay on screen.** Check that the sender is transmitting Art-Net Timecode to UDP 6454. If another application blocks the port, the plugin retries every second. On macOS, `lsof -nP -iUDP:6454` shows the listeners.
- **The clock moves but columns stay put.** Check **Armed**, the Cue time and the OSC input port. On macOS, `lsof -nP -iUDP:7000` should list Arena. If another program such as Logic has the port, free it before starting Arena or choose an unused port such as 17037 in Arena and **Cue OSC port**. Set files use their own Destination ports. Update other controllers if changing Arena's port.
- **Check what fired.** Search Arena's log for `TrigIT:`. A send entry confirms that the system accepted the UDP packet. Verify the destination reacted as expected. Check especially for incomplete Cues, disabled OSC destinations and unsupported Actions.

## Build

Needs CMake 3.20 and a C++17 compiler (Xcode, or Visual Studio 2022). The build fetches pinned versions of Lua 5.4.8, the FFGL SDK, cpp-httplib and JSON for Modern C++ from GitHub, plus qrcode-generator from npm. All browser assets are embedded.

```
cd ffgl-plugin
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --config Release
ctest --test-dir build -C Release --output-on-failure
```

The plugin is `build/TrigIT.bundle` or `build/Release/TrigIT.dll`. To build a universal Mac bundle, add `"-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64"` to the configure command. CMake ad-hoc signs the Mac bundle. Linux builds the engine, dashboard and their tests. On Windows, keep TrigIT-Notices.txt with the DLL.

`core` exercises Art-Net input and OSC output over loopback. On Mac and Windows, `ffgl` loads the compiled plugin, checks its identity and all 37 parameters, and unloads it. On Mac it also opens and clears a Set and renders into an offscreen framebuffer. It compares all RGBA bytes with the input before and after toggling the overlay. It skips if OpenGL 4.1 is unavailable.

The other suites cover generated Dante LTC, two-way failover, OSC column feedback, local UDP diagnostics, dashboard permissions and shutdown. On an idle test Mac with ports 6454 and 7318 free, `python3 test/plugin_smoke.py` tests the real bundle, HTTP commands, arm synchronization, rehearsal, recorded takes and failover using host-only synthetic multicast. Close other copies of TrigIT before this test.

For a loopback check across the console and browser engines, install Lua 5.4 and LuaSocket, then run `python3 test/ma3_bridge.py`. It records two simultaneous column presses, opens the resulting Set in the standalone host and feeds it Art-Net frames from the console's Bridge encoder. It accepts a path to a built dashboard executable as an optional argument.

## How it is made

- `core/` is the engine with its own thread and sockets, no OpenGL: it embeds Lua and runs `ma3-plugin/src/engine.lua`, `timecode.lua` and `json.lua` unchanged, plus `src/host.lua`. Art-Net packets wake the thread. The engine polls the Dante receiver and checks for lost timecode on a 10 ms tick. HTTP threads read snapshots and queue edits. The renderer never handles a browser request.
- `plugin/` is the FFGL effect: its parameters, a pass-through shader and the timecode overlay.
- Why this shape: [ADR 0005](../docs/adr/0005-ffgl-plugin.md).
