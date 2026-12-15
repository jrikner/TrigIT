# TrigIT for grandMA3

Run a TrigIT Set on grandMA3 with the native panel, or send slot timecode to another TrigIT engine.

- **Standalone** follows the console's timecode slots and sends OSC, MIDI note and DMX pulse Actions while Armed.
- **Bridge** forwards Art-Net Timecode to an FFGL effect, the standalone companion or the Mac app. The receiving engine owns its Set and controls its own output.

**Version 0.2.0 changes arming behavior.** Manual GO and Stop Song now require Armed. Bridge starts paused until you explicitly start it. Disarm before editing a Set or changing settings. The packaged Lua adapter has been exercised against a simulated station. Earlier panel versions were checked on onPC 2.5.1. The updated panel still needs verification on onPC and a console.

An imported Timecode Show runs independently of the plugin. **Switch off its AutoStart before rehearsing or using the panel for that Set.** Rehearsal and DISARM control only this plugin.

## Install

1. Download `TrigIT-MA3-plugin.zip` from the newest [release](https://github.com/jrikner/TrigIT/releases) and unpack it. Copy its `TrigIT` folder, with `TrigIT.xml` and `TrigIT.lua` in it, into the MA3 library's plugins folder:
   - onPC: `~/MALightingTechnology/gma3_library/datapools/plugins/TrigIT/` (macOS), or the same path under your user folder on Windows.
   - Console: on a USB stick, `grandMA3/gma3_library/datapools/plugins/TrigIT/`.
2. In a Plugins pool window, edit an empty pool object, tap **Import**, and choose `TrigIT.xml`. Or type `Import Plugin <n> /Path "<that folder>" /File "TrigIT.xml"` on the command line.
3. Run it: the panel's title and the System Monitor show its version, such as `TrigIT 0.9.0`. Check it matches the release you downloaded.
4. Put your Set files in `gma3_library/trigit/`, or at the top of a USB stick, or in a `trigit` folder on it. Export the `.trigit` from the Mac app, or write a CSV (below).

## The panel

Tap the plugin or type `Plugin <n>` to open its panel. It opens disarmed.

- **Playhead** displays the selected slot with your frame offset applied. Follow the current Song, its progress, the countdown to the next Song and the recent firing log. The status banner reports lost timecode, Backup takeover and conflicting imported Timecode Shows.
- **Settings** selects the Primary slot, a different optional Backup slot and the rate. Both slots must carry matching timecode. An offset from −300 to +300 frames shifts both sources, including forwarded Bridge timecode. A positive offset fires earlier. Apply compensation in only one engine.
- **Rehearsal** mutes the plugin’s OSC, MIDI, DMX and Bridge output. Select Standalone, enable Rehearsal and tap **Arm test** to run timecode or GO. Intended Actions appear in the log. Disarm and confirm **Exit Rehearsal** to return to live operation. The mode is remembered in the show.
- **GO** opens a numbered list of all Songs, including those outside the ten visible rows. Choosing a Song fires its Start Actions. Tapping a visible row also offers manual Start or Stop. **Stop Song** sends Stop Actions for the current Song. All of these require Armed and respect Rehearsal.
- **DISARM** cancels unsent Actions and stops forwarding immediately. It releases MIDI notes and DMX pulses already started by this plugin. A receiving dashboard may still have its own Backup Source or manual controls active. Disarm it separately.
- **Diagnostics** shows slot activity, the selected source, offset and mode. In Standalone it also checks OSC output enablement, matching lines, receiver addresses and SendCommand. In Bridge it reports the target, sent frames and any socket error. A local configuration check cannot establish receipt on another machine.
- **Set** opens the editor, file picker and Show Lock. **Record column** captures the live Playhead into a new Song. **Import Show** writes a separate Timecode Show. It is unavailable during Rehearsal.
- **Compact** keeps the Playhead, Song, arming button and status visible beside the console's other views. Tap the active arm control to disarm. Use **Full** to restore the larger panel. Drag the title bar to move either size.
- **Quit** disarms and stops the plugin. Close its stopped panel with ✖.

The panel sends OSC on the In & Out line named `TrigIT <Destination>` (an import makes it), or else the first line with the Destination's IP and port. Closing the panel with its ✖ only hides it: TrigIT keeps following timecode and, while Armed, keeps sending. Run the plugin again to reopen the panel on the same Set, Armed state and log. Use **Quit** to stop it.

Only one TrigIT runs at a time. Running the plugin while TrigIT runs opens its panel; it never starts a second one. Loading another show, or importing the plugin again, stops the running TrigIT and disarms it; its panel stays, saying TrigIT stopped, until you close it. Quit TrigIT before you delete or re-import the plugin: deleting a plugin from Lua crashed onPC 2.5.1 in testing.

Use the panel or an imported Timecode Show for a Set, not both: both fire the same Actions.

## Making and editing a Set

Disarm and turn off Show Lock before editing. The console can create and edit the entire Set locally.

- **Set > New Set** makes an empty Set and saves it in the library's `trigit` folder.
- **Set > Add Song**, or tap a Song and **Edit**: its Name, Start and End (hh:mm:ss:ff). **Start = Playhead** and **End = Playhead** take the timecode on the slot now, so you can play the track and press at the right moments. **Delete** removes the Song.
- **Actions** in the Song's dialog lists its Actions; tap one to remove it. **Add Action** offers the Mac app's presets (Resolume: launch column, launch clip, clear layer, clear composition, next and previous column, tempo resync; grandMA3: Go+ executor and command, over OSC), or type an OSC message, MIDI note or DMX pulse as in the CSV columns. A new Destination asks for its IP address and port.

The same rules as the Mac app apply: a Song needs a name, its End can't be before its Start, and no two Songs share a frame. Each edit updates the Set file immediately without firing Actions. The file is the Mac app's own format: it opens there unchanged, and fields the console doesn't edit are kept.

**Record column** captures the offset Playhead before opening the dialog. Enter the Resolume column and an OSC Destination. With moving timecode, the plugin records a Song with an OSC Start Action `/composition/columns/<N>/connect` and integer argument `1`. Its span covers up to four frames to accommodate skipped slot updates. It ends before the next Song or midnight. Stopped timecode, occupied frames, invalid columns and missing Destinations are rejected. Recording never triggers the column. Use this manual stamp even on a station without LuaSocket.

**Show Lock** in the Set menu protects loading, editing, capture, import, settings, Bridge configuration and Rehearsal mode. Arming, disarming, diagnostics and manual firing remain available. Disarm before changing Show Lock.

### Automatically capture Resolume column feedback

1. Load a writable copy of your Set in **Standalone**, disarm the plugin and turn off Show Lock. Choose an existing OSC Destination for playback.
2. On the console, choose **Record column → OSC feedback**. Enter the exact sender IPv4 address, a dedicated UDP port (default 7001) and the Destination name. Use a port between 1024 and 65535, excluding timecode ports 4321 and 6454 and the Destination’s own outgoing OSC port.
3. Configure the sender to send `/composition/columns/<N>/connect` presses to this station on the feedback port. Tap **Start listening**. The plugin binds on all local IPv4 interfaces and filters by the chosen sender IP. Use a trusted show network. The IP filter does not authenticate devices.
4. Play timecode and trigger the columns. The recording count tracks qualifying presses while the active slot is healthy. Tap **Review** to stop listening and inspect the captured frames. **Review later** keeps the unsaved take with the listener closed. **Apply all** adds the Songs and saves once. **Discard** or **DISARM** drops the take.

Only positive OSC integer or float values and boolean true count. Bundles are accepted. Simultaneous columns share a Song, and repeated presses of the same column at the same frame are counted once. The console records against the offset Playhead, ignoring bundle timestamps. Overlap with existing Songs blocks the whole take. Inspect the Set before arming.

The listener opens only on explicit request. A take stays in memory and stops at 256 presses. The plugin reads up to eight datagrams per loop, each up to 8192 bytes. It ignores oversized or deeply nested bundles. Arming and settings changes are blocked until you apply or discard. If LuaSocket or the requested port is unavailable, the panel reports the problem. These controls have been simulated with mocked LuaSocket calls and need a console test.

## Commands

Put these in a macro, on an executor or on the command line, with the plugin's number or name:

| Command | Does |
|---|---|
| `Plugin TrigIT` or `Plugin TrigIT "open"` | Open the panel |
| `Plugin TrigIT "start"` | Start TrigIT, disarmed, without opening the panel. Does nothing if it runs already. |
| `Plugin TrigIT "arm"`, `"disarm"`, `"toggle"` | Arm or disarm Standalone, or start and stop Bridge |
| `Plugin TrigIT "panic"` | Disarm immediately and stop Bridge |
| `Plugin TrigIT "record 17"` | While disarmed, stamp column 17 at the live Playhead using the existing OSC Destination named Resolume |
| `Plugin TrigIT "go Intro"` or `"fire Intro"` | Fire Start Actions while Armed. Names are case-insensitive. Use the panel for duplicate names. |
| `Plugin TrigIT "stop"` | Fire Stop Actions for the current Song while Armed |
| `Plugin TrigIT "screen 2"` | Open the panel on screen 2 from now on. If it is open, close it and open it again to move it. |
| `Plugin TrigIT "quit"` | Stop TrigIT, as the Quit button does |

They act on the running TrigIT. If it isn't running, any command but `quit` starts it first, with the Set, slot and mode it remembers, and only `open` (or no command) opens the panel. Each command says what it did in the System Monitor. In Bridge mode, GO and Stop Song belong to the receiving engine.

## Starting with the show

Loading a show ends every plugin, TrigIT too, and MA3 has no hook to start one when a show loads. So the first time TrigIT starts in a show, it makes a macro **TrigIT start** (`Plugin "TrigIT" "start"`). Run it after loading the show, or put it on a key: TrigIT starts with the Set, slot and mode it remembers, disarmed, without opening the panel. Delete the macro if you don't want it; TrigIT won't make it again in that show. If you rename the plugin, edit the macro's line to match.

## Bridge mode

1. On the receiving computer, open the [FFGL dashboard](http://127.0.0.1:7318/) or [standalone companion](http://127.0.0.1:7319/). Load the Set and select Art-Net Timecode. Leave the receiver disarmed.
2. On the desk, choose **Settings** and select matching Primary and Backup slots, rate and offset. Leave the offset at zero if compensation is already set on the receiver.
3. Choose **Bridge**, enter the receiver's IPv4 address and tap **Use Bridge**. Use `127.0.0.1` only when running onPC and the receiver on the same machine. Avoid sharing UDP 6454 with another unicast listener.
4. Tap **Start Bridge** with Rehearsal off. Check the desk's **Diagnostics** and the Playhead on the receiving dashboard. Rehearse on the receiver before arming live Actions.

Bridge sends each new active slot frame as an ArtTimeCode packet on UDP 6454, stream 0. Both the panel and Bridge follow the same engine. The Backup takes over after the Primary is still for 0.25 seconds. If the Backup remains healthy, the Primary waits for a Stop before taking over again.

The link carries timecode only. Transfer the Set separately. HTTP hosting, port-owner diagnostics and Dante LTC decoding run on the receiver. The native Lua panel does not open a dashboard server or decode a Dante stream. A receiver configured with Dante backup may continue firing after the Bridge is stopped.

It is not frame-accurate: MA updates a slot about 24 times a second, so the Mac gets about 20 frames a second, with steps of one or two frames. That is within the Mac engine's Jump tolerance, but firing can be up to two frames later than from the source itself. MA also runs the slot on for its afterroll (0.5 s) when timecode stops.

## Import Show

**Import Show** asks, one dialog at a time:

1. **Which Set.** It lists every `.trigit` and `.csv` it finds in those folders.
2. **Frame rate, timecode slot, and numbers.** The frame rate is the incoming timecode's: the Set stores none, and it decides when Stop Actions fire. The Timecode and Sequence numbers must be free or from an earlier TrigIT import. It suggests free ones.
3. **An OSC line per OSC Destination.** It picks the line it made last time, or one with the same address, or offers to make a new line `TrigIT <Destination>` from the Set's IP and port (type them for a CSV Set). Choose **Leave out** to skip that Destination.
4. **A summary** with every warning (skipped Songs, Actions it can't send). The warnings also go to the System Monitor.

On **Import** it writes:

- **Sequence** `TrigIT <Set>`: one cue per moment, named after its Song (`Intro start`, `Intro stop`, `Intro note off`, `Intro DMX release`). Each cue's Command holds that moment's Actions, joined with `;`.
- **Timecode** `TrigIT <Set>`: one track playing that sequence, with a `Goto` event per cue at its time. It follows the chosen slot, and starts and stops by itself when timecode arrives and stops (Auto Start, Auto Stop).
- **OSC lines** in In & Out, when you asked for new ones: Send Command on, Send off. Without Send Command, MA3 refuses `SendOSC`. With Send on, MA3 would also send its own playback feedback to the device.

Importing again, with the same or another Set, replaces that Timecode and Sequence. The plugin finds them by their Note and never touches anything else. **Oops** undoes an import.

The Mac app writes the same Sequence and Timecode as XML files the console imports itself, with no plugin: File > Export > grandMA3 Timecode Show (see the main README). They carry the same Note, so Import Show here replaces them too. Its cue rules are a Swift port of `trigit_plan.lua`, `commands.lua` and `ma3.lua`; `spec/ma3_spec.lua` writes `spec/fixtures/ma3-cues.json`, which the Swift tests compare against. Change both together.

OSC needs an interface: if Menu > In & Out > OSC shows Interface "None", choose one there. The summary says so.

## Earlier onPC 2.5.1 checks

These historical results and the [earlier panel screenshot](docs/panel-running.png) predate 0.2.0. Disarmed manual firing and automatic Bridge start have since been removed.

- The panel: Load Set, Timecode, Fire Song and Import Show open their dialogs and work; Armed toggles; the panel stays live while its loop runs at about 30 Hz.
- Closing the panel (#94): with the panel closed and Armed, the slot's generator running across 01:00:00:00 Entered Intro and sent its Action; running the plugin again reopened the panel on the same run with that log. Quit disarmed and stopped it, with the panel left open saying so. A changed run token (as after a re-import or a show load) stopped the loop; its panel now stays, saying so (removing it while a dialog was open crashed onPC, #100).
- Panel (#97): Playhead, current Song with its progress, next Song with its countdown, the red alert banner, fired and current Song rows; tapping a Song row offered Fire Start, Fire Stop and Cancel, and Fire Start sent it; Settings showed slot, rate, mode and IP in one dialog.
- Set editor (#96): New Set saved a file; Add Song with Name, Start and End in that order; an overlapping Song was refused with 'overlaps "Opener"'; Show Lock hid Edit; Add Action offered the presets, and Resolume: launch clip added `/composition/layers/2/clips/5/connect 1`, saved at once. The Mac app's SetFile.decode opened the saved file with that Action.
- Bridge mode with a Backup slot: sending to the subnet broadcast address, 155 ArtTimeCode frames arrived with no gap while slot 1 was paused and slot 2 ran on; the switch stepped back 6 frames because the two test generators started 0.2 s apart. Sending to a broadcast address failed before this check (LuaSocket 3.0's `udp()` has no address family for the broadcast option; `udp4()` does).
- Commands (#98), sent with `Plugin <n> "..."`: `arm` started TrigIT without its panel, Armed; `open` showed it; `fire intro` fired Intro; `toggle` disarmed; `stop` stopped the current Song; `quit` stopped TrigIT; unknown commands and Songs changed nothing.
- Compact panel (#95): Compact and Full switch; the rest of onPC stayed usable with the compact panel open; dragged, it came back at the same place after Full and Compact; `screen 2` was refused on a one-screen onPC and `screen 1` stored.
- Start macro (#99): the first `start` made Macro "TrigIT start"; after the loop was stopped as a show load would, running the macro started TrigIT again, disarmed, without its panel; running it again changed nothing; no second macro was made.
- Bridge mode to 127.0.0.1: ArtTimeCode packets arrive with the slot's timecode and rate type, about 20 a second (steps: 1 frame 80%, 2 frames 20%, rarely 2–4 back), and stop 0.5 s after the input does. Not yet with the Mac app itself.
- Armed, with Art-Net Timecode from 00:59:58:00 on slot 1 at 30 fps: the panel shows the Playhead, Enters Intro at 01:00:00:00 and sends `/composition/columns/1/connect 1` once. When timecode stops it shows Timecode lost, then logs the Stop after the Stop time. Fire Song sends while disarmed.

- `SendOSC` sends the same bytes as the Mac app for int, float and string arguments, UTF-8, `;` inside strings, and messages with no arguments (`"/address,"`). MA3 refuses a bare `"/address"`.
- The example Set, imported with Art-Net Timecode on slot 1, fires Resolume's `/composition/columns/1/connect 1` 25–58 ms after 01:00:00:00 arrives at 30 fps, over 4 runs, and a 4-cue Set fires each cue 52–59 ms after its frame at 25 fps. That is one to two frames, from MA3's own timecode handling.
- Importing a second Set replaces the first: one Timecode, one Sequence, and the same OSC line.
- DMX pulses (#102), read back from MA3's DMX tester (`PatchInfo[channel].test_value` of `LivePatch.DmxUniverses`): `DMXUniverse 1.12 At Decimal8 200` sets exactly 200 (also 0, 1, 128 and 255), and `Off DMXUniverse 1.12` releases it. Fired from the panel (`fire`), a 0.5 s pulse was released 0.49 s after it was set and a 1 s pulse 0.98 s after. Written as a Timecode Show by the importer's own code and played through 01:00:00:00, the pulses started at 01:00:00:01 (the first sample) and were released 0.50 s and 1.00 s later; a Stop pulse of 0.25 s at 01:00:05:01 lasted 0.28 s. Times were sampled inside MA every frame or so (about 30 ms). Not checked on the wire: onPC with no MA hardware outputs no DMX, so no Art-Net or sACN packet arrived at a listener on this Mac with Art-Net or sACN output switched on. The Timecode Show was played from its own clock: Art-Net Timecode sent to 127.0.0.1 went to another app on port 6454, not to MA.
- MIDI Show Control (#102): `SendMIDI` answers "Illegal value" for any type but `"Note"`, `"Control"` and `"Program"` (tried `"SysEx"`, `"Sysex"`, `"MSC"`, `"Raw"`), and `SendMSC` doesn't exist. The MA3 Lua globals have no MIDI or SysEx function. With MIDI Out set to an IAC bus, `SendMIDI "Note" 1/60 100` arrived as `90 3C 64` and `"Control" 1/8 64` as `B0 08 40`.
- Timecode events targeting a **macro** never ran in onPC 2.5.1, so the plugin targets a sequence and puts the commands in cue Commands.

## Differences from the Mac app

The panel runs the Mac app's Show Engine, with the same rules. It has no Start or Stop Notes yet, since MIDI input to a plugin is unchecked (#43). A CSV Set can be imported but not followed. The differences below are those of an imported Timecode Show.

- **Jumps:** starting timecode in the middle of a Song doesn't fire its Start Actions. The Mac app does, because a Jump landing inside a Song Enters it. MA3 only fires events the playhead passes.
- **Stops:** MA3 runs on for its slot's afterroll (0.5 s by default) when timecode stops, so a Stop cue within that time still fires.
- **Not sent:** MIDI Show Control Actions, Songs with only Start or Stop Notes, and OSC strings containing `,` or `"`. Each is listed as a warning.
- **MIDI Show Control can't be sent from grandMA3 2.5.** MSC is SysEx (`F0 7F <device> 02 <format> <command> <data> F7`), and `SendMIDI` only sends notes, control changes and program changes; no other command or Lua function sends MIDI. MA3's own MSC output (In & Out > MSC) only reports its own executors' Go, Pause and so on, with one device ID and command format for the whole show, so it can't send an Action's GO for any cue and list. Send MSC from the Mac app, or use an OSC or MIDI note Action instead.
- **DMX pulses** go out on the console's own DMX output, with MA3's DMX tester: `DMXUniverse <u>.<channel> At Decimal8 <value>`, then `Off DMXUniverse <u>.<channel>` after the pulse's duration. So:
  - They go wherever the console outputs that universe (its DMX ports, Art-Net or sACN lines), not to the Destination's DMX address. onPC needs MA hardware to output DMX at all.
  - The universe is the Mac app's: an Art-Net port-address for an Art-Net Destination (and for CSV `dmx` rows), an sACN universe for sACN. MA3 counts universes from 1 and by default puts its universe 1 on Art-Net 0 and sACN 1, so Art-Net universe `u` is MA3 universe `u + 1` and sACN universe `u` is MA3 universe `u`. If the console maps its Art-Net or sACN lines differently, the pulse lands where that mapping sends MA3 universe `u + 1` (or `u`). Universes past the console's 1024 are left out with a warning.
  - The tester overrides whatever the show outputs on that channel while the pulse lasts. At the end the channel goes back to the show's value (0 if nothing is patched there), where the Mac app sends 0.
  - Two pulses on one channel at once: the later one sets its value and the first one's release ends both. The Mac app holds the higher value until the last pulse ends.
- **MIDI** goes out of the console's MIDI output, whichever Destination it names. A note is held 0.1 s, as in the Mac app.
- **Drop-frame:** at 29.97 DF, times are counted in real seconds (frames × 1001/30000). This is not checked against MA3's own DF handling yet.

## Files

- `src/trigit_plan.lua`: `fromCSV(text, options)` and `fromTrigit(text, options)` turn a Set into a plan. Pure Lua, no MA calls.
- `src/ma3.lua`: turns a plan into the cues the plugin writes. Pure Lua.
- `src/commands.lua`: every MA3 command the plugin writes, formatted in one place.
- `src/engine.lua` and `src/timecode.lua`: TrigIT's Show Engine ported from `Sources/TrigITEngine/ShowEngine.swift` (#47). Pure Lua. `spec/engine_spec.lua` ports the Swift engine tests one for one.
- `src/live.lua`: the engine on the console: slot seconds in, MA commands and the panel's log out. Pure Lua.
- `src/feedback.lua` handles opt-in OSC feedback, in-memory takes and proposed Set changes.
- `src/artnet.lua`: ArtTimeCode packets for bridge mode. Pure Lua.
- `src/json.lua`: a small JSON decoder and encoder for `.trigit` files.
- `src/arguments.lua`: reads the commands above. Pure Lua.
- `src/setedit.lua`: making and editing a Set, the Mac app's presets, and writing the `.trigit` file. Pure Lua.
- `src/view.lua`: what the panel shows: progress, countdown, fired Songs. Pure Lua.
- `adapter/TrigIT.lua`: the MA3 side: the panel and its loop, dialogs, OSC lines, the Sequence and the Timecode. The only file that calls MA.
- `docs/`: screenshots of the panel on onPC.
- `build.lua`: bundles all of these into `dist/` (an MA3 plugin can't `require` files). Run `lua build.lua` after changing them, and commit `dist/`. CI fails if it is out of date. The version is `VERSION` in `build.lua`; a release builds the plugin with its tag's version instead (`TRIGIT_PLUGIN_VERSION=0.9.0 lua build.lua`), so a release needs no commit.
- `spec/`: busted tests. `spec/fixtures/*.trigit` are written by the Swift tests (`Tests/TrigITStorageTests/MA3FixtureTests.swift`). After changing those Sets or the file format, run `TRIGIT_WRITE_FIXTURES=1 swift test --filter MA3FixtureTests`.

## Run the tests

```bash
cd ma3-plugin && busted && lua build.lua --check
```

You need Lua 5.4 (the MA3 runs 5.4.8) and `luarocks install busted`. The packaged adapter tests simulate MA API calls, clocks, dialogs, sockets and file writes. Check native behavior separately on onPC.

## Checking on onPC

1. Import the plugin (above) in a scratch show, and copy `spec/fixtures/example.trigit` to `gma3_library/trigit/`.
2. Set up Art-Net Timecode input: Menu > DMX Protocols > Art-Net: Enable Input, an interface, and in the Timecode tab an enabled input on slot 1.
3. Run the plugin, tap Import Show, choose the example, 30 fps, slot 1, and a new OSC line to an address where something listens on port 7000. Check that the summary, the Sequence and the Timecode look as described above.
4. Send Art-Net Timecode from 00:59:58:00 to that machine from any Art-Net timecode generator, and check that `/composition/columns/1/connect 1` arrives at 01:00:00:00.
5. Import a changed Set and check that the Timecode and Sequence were replaced, not added.
6. Switch off the Timecode's AutoStart, Load Set the example in the panel, arm it, and send the timecode again: the panel shows the Playhead and Intro, and the message arrives once. With AutoStart on, the status line warns.
7. Disarm. Enable Rehearsal and Arm test. Verify logged GO and timecode Actions with no physical output, then press DISARM. Check that subsequent GO is blocked.
8. With a copy of the Set and moving timecode in a gap, record a column. Reload the Set and check the new Song and Action. Turn on Show Lock and verify the Set and settings are protected.
9. Turn off Show Lock and exit Rehearsal. Follow the Bridge setup above. Stop the Primary with the Backup moving, verify the receiver continues, then stop both and verify a return to the Primary. Press DISARM and verify forwarding stops.

## The plan

```lua
local plan = require("trigit_plan").fromTrigit(text, { frameRate = "25" })
-- or: local result, reason = ...; result is nil and reason says why when the file isn't a readable Set
{
  frameRate = "25",          -- "24", "25", "29.97 DF" or "30" (default "30"); a Set stores none
  destinations = { { name = "Resolume", kind = "osc", host = "127.0.0.1", port = 7000, midiPort = nil } },
  events = {
    { time = "01:00:00:00", song = "Intro", phase = "start",
      destination = { osc_line_for = "Resolume" },
      command = 'SendOSC $line "/composition/columns/1/connect,i,1"' },
    { time = "01:04:00:01", song = "Intro", phase = "stop",
      destination = { midi_for = "MA3" },
      command = 'SendMIDI "Note" 10/36 100',
      release = { after = 0.1, command = 'SendMIDI "Note" 10/36 0' } },
  },
  warnings = { 'Song "Pull-up": skipped: it has a Start Note and no timecode span, so it can\'t become timecode events' },
}
```

- `kind` lists the Destination's switched-on transports, joined with `+` (`osc+midi+dmx`). A CSV Set has no addresses, so `host`, `port` and `midiPort` are nil.
- Destinations stay symbolic. `ma3.cues` replaces `$line` with the Destination's OSC line.
- `release` is a second command to send `after` seconds later, with the `name` its cue gets: the Note Off for a MIDI note (`"note off"`), the tester's `Off` for a DMX pulse (`"DMX release"`).
- Events are in timecode order. Actions keep their Set order within one time.

## Rules (as in the Mac app and `GLOSSARY.md`)

- Each Song's **Start Actions** become events at its start time, in order.
- Its **Stop Actions** become events on the frame after its end time, at the plan's frame rate. The app Ends a Song when the Playhead plays on past its end time.
- A Song with no timecode span (only a Start Note or Stop Note) can't become timecode events. It is skipped with a warning.
- Songs whose spans overlap an earlier Song are refused, with `line N: overlaps "Name"` for CSV, as the app's CSV import says it. Spans include both ends.
- A Song whose times use frames the frame rate doesn't have, such as `:27` at 25 fps, gets a warning.
- Actions are left out with a warning when their Destination is missing, has that transport switched off, or is of a kind MA3 can't send (MIDI Show Control, above), and DMX pulses on a universe past the console's 1024.

## CSV format

This extends the CSV the Mac app imports (Set > Import Songs from CSV). One row per Song or per Action, with up to eight columns:

| # | Column | Meaning |
|---|--------|---------|
| 1 | name | The Song's name. Empty on a row that adds another Action to the Song above. |
| 2 | start | `hh:mm:ss:ff`. `;` or `.` before the frames also works. Frames 0–29. |
| 3 | end | `hh:mm:ss:ff`, not before start. Both ends are part of the Song. |
| 4 | destination | The Destination's name, such as `Resolume`. Each name used becomes a Destination. |
| 5 | kind | `osc`, `midi-note` or `dmx` (any case). |
| 6 | address | `osc`: the OSC address (`/composition/columns/1/connect`). `midi-note`: the note `60` (channel 1) or `channel/note` (`10/36`, channels 1–16). `dmx`: `universe.channel` (`2.101`, channel 1–512), the universe an Art-Net port-address as in the Mac app (MA3 universe 3 for `2.101`). |
| 7 | args / value | `osc`: arguments as typed in the app's editor. Whole numbers are ints, numbers with a `.` or `e` are floats, anything else is a string, and `"two words"` keeps spaces. `midi-note`: velocity 1–127 (default 127). `dmx`: value 0–255 (default 255), held 0.5 s. |
| 8 | when | `start` (default) or `stop`: a Start Action or a Stop Action. |

- Separators: comma, semicolon or tab, whichever the first non-empty line uses most outside quotes.
- Quote a field to use the separator in it, and double a quote inside quotes (`"Intro, ""live"""`). Fields are trimmed.
- An optional header: a first row whose start and end are both not timecodes is skipped.
- Empty lines are skipped. Problems are reported with 1-based line numbers. Bad Song rows are skipped. A bad Action row loses only that Action.
- The Mac app imports the same format with the same rules and problem messages (Import CSV…). Its Destinations are found by name or added, with the transports their Actions need.

```csv
name,start,end,destination,kind,address,args,when
Intro,01:00:00:00,01:04:00:00,Resolume,osc,/composition/columns/1/connect,1
,,,Resolume,osc,/composition/layers/2/clear,"""fade out"" 0.5"
,,,Ableton,midi-note,10/36,100,stop
DJ Pull-up,02:00:00:00,02:01:30:00,Resolume,osc,/composition/columns/2/connect,1
```

The Mac app's importer reads the same columns with the same rules (`ShowSet.importSongs(csv:)` in `Sources/TrigITEngine/SetEditing.swift`). Change both together.
