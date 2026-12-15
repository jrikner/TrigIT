# The Resolume plugin is an FFGL effect that runs the Lua engine

The request: TrigIT inside Resolume as an FFGL plugin, so a show needs no second app. FFGL is a video-effect interface, but a plugin is ordinary native code in Resolume's process, so it can keep a thread and UDP sockets. We found no published FFGL plugin that fires cues from timecode; the tools that do this for Resolume (TimeCue, LTCue, ShowCockpit, Chataigne) are separate apps.

## Decisions

- **Run `ma3-plugin/src/engine.lua`, don't port the engine a third time.** The plugin embeds Lua 5.4 (about 250 KB) and loads the grandMA3 plugin's `engine`, `timecode` and `json` modules unchanged, so the Swift engine and its Lua port stay the only two to keep in step. Linking the Swift engine was the alternative: fine on a Mac, but on Windows it would put about 70 MB of Swift runtime DLLs beside the plugin, where Resolume's loader may not find them.
- **An effect, not a source.** A source runs only while its clip plays. An effect on the Composition is there for the whole show and passes the picture through.
- **The engine has its own thread.** Resolume calls the plugin once per frame; firing from there would be a frame late and would stop when the effect isn't drawn. The thread blocks on the Art-Net socket and fires the moment a packet arrives, as the Windows spike does (ADR 0002).
- **One engine per process.** Every copy of the effect shares it, so two copies never fire a Song twice.
- **Art-Net Timecode in and OSC out only, for now.** Both are plain UDP. LTC and MTC need an audio or MIDI device opened inside Resolume's process, and MIDI out likewise; they wait until the plugin is proven in Resolume.
- **Cues are typed into parameters.** FFGL gives a plugin sliders, toggles, text boxes and file choosers, no lists or windows, so the Mac app's Set editor can't be rebuilt there. Sixteen Cues, each a time and a Resolume column (or an OSC message), cover the common show with no file and no other app; `host.lua` turns them into a Set for the unchanged engine. A Set file is still read, for what Cues can't say.
- **Lua and the FFGL SDK are fetched at build time**, pinned to a commit, not copied into the repository.

## Dashboard and input changes in 0.3

The original 16 Cue pairs remain in place for saved compositions. A final event control opens the embedded dashboard. Its Set takes precedence until restored or the last instance closes. The browser can export the Set, but cannot select arbitrary files on the host.

One local HTTP server shares the engine across instances. A separate, authenticated listener runs only while the local operator enables LAN control. The engine thread owns Lua, timecode selection, recording and OSC. Render and HTTP threads consume snapshots. The engine checks revisions before accepting edits or GO, and Disarm inhibits sends before it reaches the front of the queue.

Native Dante multicast carries LTC without opening a Core Audio device. The receiver decodes one selected channel and feeds the same timecode path as Art-Net. Source selection and failover use the existing Lua engine. Generated audio and loopback multicast exercise this path. Physical Dante hardware and show-network timing remain unverified.

## Host verification

The same HTTP server, browser assets and show engine also build as a standalone process on macOS, Windows and Linux. It starts locally and disarmed. The Mac app closes its native inputs while the helper runs and transfers a private Set copy. Closing the control pipe disarms the helper and returns applied edits for review. The grandMA3 Bridge sends timecode to the selected receiver. It carries no Set edits or arm commands.

The local dashboard can start an authenticated LAN listener on a separate port. A QR code carries the session link in a URL fragment. A manually entered code expires after one successful use, five failed guesses or five minutes. Each paired device has operator privileges. This design assumes a trusted network because HTTP is unencrypted.

On 2026-12-15, Arena 7.13.2 on Apple silicon loaded the Composition effect, exposed the Set file control and 16 Cue pairs, and launched columns on three layers from loopback Art-Net Timecode. A reopened composition loaded a Set with a Unicode filename and fired its Start and Stop Actions. Cue 16 took precedence and the Set resumed when both fields were cleared. The test used OSC input port 17037 because another application occupied 7000.

The 0.3.0 build also passed manual GO, Song 25, disarm synchronization, rehearsal suppression and a synthetic multicast Dante LTC transition in a disposable Arena composition. An isolated Wine 11 environment loaded the Windows DLL, read all 37 parameters and unloaded it. The standalone host passed loopback checks on both Mac architectures, in Wine and in Linux guests.

Windows host playback, shared unicast reception with Arena's own Art-Net input, and sustained latency on a show network still need measurement.
