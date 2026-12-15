# Testing the TrigIT Windows preview

Originally created by Jonathan Rikner

## Dashboard or timing probe

In the development build, double-click **Dashboard.cmd** or **TrigITWindows.exe** to open the full dashboard. You can also drop a Set onto **Dashboard.cmd**, or run `TrigITWindows --dashboard "My Set.trigit"`. It starts disarmed. Select **Devices** for phone access. For setup, recording, rehearsal and backups, see the [dashboard guide](dashboard.md).

The steps below cover the separate timing probe. Run one engine at a time. Both use local TCP port 7319 by default.

The timing probe runs in a command window and shows its status in your browser.
It listens for timecode, fires a Set's OSC messages and measures timing.
Test reports help guide development of the Windows app ([issue #1](https://github.com/jrikner/TrigIT/issues/1)).

The preview runs on Windows 10 or 11 (x64). You can check it without show equipment in about 20 seconds. For a full rehearsal, allow about 20 minutes and use one or both of these sources.

- **Art-Net Timecode** from something on the network: a lighting console (grandMA, ETC Eos, ChamSys, Avolites), Resolume, Ableton with an Art-Net plug-in, or a timecode generator app.
- **LTC** (audio timecode) on an audio input: from a playback rig, a timecode generator, or simply an LTC audio file played from a phone or another computer into your line-in or audio interface.

## 1. Download

1. Open the [Releases page](https://github.com/jrikner/TrigIT/releases) and download `TrigIT-Windows-preview.zip` from the newest release. While the repository is private, you must be signed in to GitHub and have accepted your invitation to it.
2. Right-click the zip, choose **Extract All…**, and extract it to a folder, for example `C:\TrigIT-Windows`.

Keep the `.dll` files next to `TrigITWindows.exe` in the extracted folder.

### Rehearse without sending OSC

Double-click **Rehearse.cmd** to open the example Set, or drop your own `.trigit` Set onto it. It listens for Art-Net Timecode on UDP port 6454. The browser shows **Dry run · OSC off**. Without timecode the playhead stays at “Waiting for timecode”. Press **Ctrl+C** in the command window to stop and save a report. Closing the browser alone leaves the program running.

For LTC or other command-line options, add `--dry-run` to any playback command below. The program logs Song starts and ends, counts the OSC sends it suppresses and skips Destination lookups. **Playback without this option sends OSC to the Destinations in the Set.**

### Check the package without a timecode source

In PowerShell 7, run this command from the extracted folder.

```powershell
./Test-Preview.ps1
```

This sends Art-Net Timecode to the preview on this PC using temporary ports. It checks the browser status, verifies silence in a dry run, and then checks the exact OSC packet sent to a temporary receiver on this PC. It uses a temporary copy of the example and prints both timing reports. It does not test your audio interface or show network.

## 2. Open a command window in that folder

Open the folder in File Explorer, click the address bar, type `cmd` and press Enter. A black command window opens in the folder. Check the program starts:

```
TrigITWindows.exe --help
```

- If Windows says **VCRUNTIME140.dll was not found**, install the [Microsoft Visual C++ Redistributable (x64)](https://aka.ms/vs/17/release/vc_redist.x64.exe) and try again.
- This preview is unsigned. Windows may show a SmartScreen warning. Check the source of the package before running it.

## 3. Tell it where to send OSC

The example Set has three Songs: Song 1 starts at **00:00:10:00**, Song 2 at **00:01:00:00** and Song 3 at **00:02:00:00**. Each sends one OSC message, `/trigit/song` with the Song's number, to `127.0.0.1` port `9000` (this PC).

That is fine as it is: the timing is measured whether or not anything listens. To see the messages arrive somewhere, open `windows-spike-example.trigit` in Notepad and change `"host"` and `"port"` near the top to the computer and port of something that receives OSC (Resolume, Protokol, TouchOSC…). If you have a TrigIT Set from the Mac, you can use that instead.

## 4. Test with Art-Net Timecode

1. Start your Art-Net Timecode sender, pointing at this PC or broadcasting on the network, at any frame rate.
2. In the command window:

   ```
   TrigITWindows.exe windows-spike-example.trigit --source artnet
   ```

3. When Windows Firewall asks, **allow access** on the network you are using (private networks are enough for most show networks). Without it, no timecode arrives.
4. Play timecode across the Songs' start times: for example from 00:00:05:00 for 2½ minutes. Also try stopping and starting, and jumping around. The window prints a line for each Song that fires, and a status line every 5 seconds.
   Your browser also opens TrigIT's page at <http://127.0.0.1:7319/>: the playhead, the current Song and the recent fires. Keep it open during the test and note anything that looks wrong or lags.
5. Press **Ctrl+C**. The program writes `TrigIT-timing-report-<date>-<time>.txt` in the folder and tells you its name.

If nothing arrives: check the sender sends Art-Net *Timecode* (not only DMX), that both are on the same network, and that the firewall allowed it. Another program on this PC holding UDP port 6454 can also block it; close it, or try `--artnet-port`.

## 5. Test with LTC

1. List the audio inputs:

   ```
   TrigITWindows.exe --list-devices
   ```

2. Connect LTC to an input and start it with part of that input's name, and the channel the LTC is on (1 is left or the first input):

   ```
   TrigITWindows.exe windows-spike-example.trigit --source ltc --ltc-device "Focusrite" --ltc-channel 1
   ```

   Leave out `--ltc-device` to use the Windows default recording device. If the input stays silent or the program reports an error ending in `0x80070005`, turn on **Settings > Privacy & security > Microphone > Let desktop apps access your microphone**: Windows treats every audio input as a microphone.
3. Play LTC across the Songs as in step 4, then press **Ctrl+C**.

The status line shows the input's level. "LTC input silent" means no sound arrives: check the cable, the channel, and Windows' **Sound settings > Input** volume. Aim for a peak between about -20 and -3 dBFS.

## 6. Both at once (if you can)

If you have Art-Net Timecode and LTC running together, the first `--source` is followed and the second takes over when the first stops:

```
TrigITWindows.exe windows-spike-example.trigit --source artnet --source ltc --ltc-device "Focusrite"
```

Unplug or stop the first one mid-way to see the take-over.

## 7. Send the reports

Add a comment on [issue #1](https://github.com/jrikner/TrigIT/issues/1) and drag each report `.txt` file into it. Please also write a few lines:

- the PC (make and model, or CPU), Windows version, and the audio interface;
- what sent the timecode, and at which frame rate;
- anything odd you saw or heard: messages that came late, twice, or not at all.

## Options

| Option | Meaning |
|---|---|
| `--source artnet` or `--source ltc` | The timecode to follow. Give it twice for a main and a backup source. Default: `artnet`. |
| `--ltc-device <name>` | Part of the audio input's name, from `--list-devices`. Default: the Windows default recording device. |
| `--ltc-channel <n>` | The input channel carrying LTC, from 1. Default: 1. |
| `--artnet-port <port>` | The UDP port for Art-Net. Default: 6454. |
| `--report <file>` | Where to write the report. |
| `--duration <seconds>` | Stop by itself after this long, instead of waiting for Ctrl+C. |
| `--ui-port <port>` | The port of the browser page at `http://127.0.0.1:<port>/`; `0` turns the page off. Default: 7319. |
| `--no-browser` | Serve the page but don't open the browser. |
| `--dry-run` | Rehearse with OSC disabled. Start and Stop Actions still appear in the report. |

## Reading the status page

The page shows the current Song, timecode, input and Primary or Backup role. **Signal lost** means TrigIT lost timecode. **Offline** means the browser lost contact with TrigIT. It clears the playhead, keeps the last counts and retries automatically.

**Fired** counts Song starts. **OSC sent** counts successful local sends, which cannot confirm delivery to a remote device. **Skipped** counts unsupported Actions and disabled or missing Destinations. A dry run counts eligible OSC sends under **OSC suppressed**. **Failed sends** counts errors reaching the local network stack or resolving a Destination.

## What the report means

- **Songs fired**: how many Songs fired. *Late* means a Song fired on a later frame than its start time while timecode played normally (frames went missing); *double* means a Song fired twice without anything that should re-fire it; *missed* means a Song became current without firing. All three should be 0.
- **Frame arrival jitter**: how far apart frames arrived compared with a perfect frame interval, in milliseconds. Lower is better; for LTC it includes the audio buffer size.
- **Send latency**: from the moment timecode reached the program to the moment the OSC message left it. Should be well under a millisecond.
- **Clock ticks**: how evenly Windows wakes the program up every 10 ms. This is the timer the real app would rely on.
