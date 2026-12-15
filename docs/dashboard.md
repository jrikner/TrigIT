# TrigIT dashboard

Originally created by Jonathan Rikner.

## Start one engine

Choose **one** row for the show. Two independent hosts following the same clock can fire the same Song twice.

| Where you work | How to start |
| --- | --- |
| Resolume Arena on Mac or Windows | Put TrigIT on the Composition and click **Open dashboard**. The local address is [127.0.0.1:7318](http://127.0.0.1:7318/). |
| TrigIT for Mac | Open your Set and choose **Dashboard**. TrigIT pauses its native inputs and output, then opens a copy of the Set on a free local port. |
| Windows preview | Double-click **Dashboard.cmd** or drop a Set onto it. Opening the packaged **TrigITWindows.exe** with no arguments also starts the dashboard. |
| Standalone computer | Open **TrigITDashboard** on Mac or **TrigITDashboard.exe** on Windows. On Linux run `./TrigITDashboard`. The browser opens at [127.0.0.1:7319](http://127.0.0.1:7319/). |
| grandMA3 | For browser control, start one of the receivers above. Set the desk to **Bridge**, enter that computer's IPv4 address, and start forwarding from the panel. Select Art-Net in the browser. The desk sends timecode to UDP 6454. |

The browser controls the engine running on the computer. It sends OSC to numeric IPv4 Destinations. MIDI, MIDI Show Control and DMX Actions stay in imported Sets but do not fire in the browser session. For those outputs use the native Mac or grandMA3 player. The Windows preview's original Set-first command still starts the separate timing probe with audio LTC and a read-only status page.

## Join from a phone, tablet or second computer

1. Connect the devices to the same trusted private network. Open **Devices** on the host computer in Show or Edit and choose **Enable Network Access**.
2. Select the adapter connected to the show network if several are listed. Scan the QR code with the phone's camera, or open the displayed address on the other device and enter the six digits. **Copy Link** works for a second computer.
3. Check that the Set and playhead match. Every paired browser can edit, arm, disarm and fire the show. Keep the link private. The connection uses unencrypted HTTP.

The code works once for five minutes. Five incorrect attempts invalidate it. Choose **New Code** for another device. **Reset Link** disconnects previous devices and issues a new link. **Stop Sharing** closes the network port and keeps the local dashboard running. Sharing starts off every session.

If the page won't open, check the selected address, the host firewall and whether Wi-Fi clients can reach one another. A phone cannot use the computer's 127.0.0.1 address. The QR image is generated offline on the computer.

## Check the show

1. In **Edit**, import a `.trigit` Set or enter Songs. Check each Destination and the OSC input port on the receiving device. Apply the Set while disarmed. The editor accepts more than 16 Songs. Requests are limited to 4 MiB.
2. Open **Timecode**. Check port diagnostics and choose Art-Net, Dante LTC, or a primary and backup. For Dante, match the existing 239.255.x.y multicast flow, local interface, channel count, LTC channel, bit depth and sample rate. The receiver listens on UDP 4321. It cannot create a route. Use matching clocks for failover. After 250 ms of loss, a healthy backup can take over.
3. Use **Rehearsal** and save the timecode settings. Arm rehearsal, follow the playhead and check **Fire Log**. Select a Song and press **GO** to test a manual start. Rehearsal suppresses OSC. An offset of +2 advances the playhead by two frames. The range is −300 to +300 frames.
4. To record, disarm and route Resolume's column feedback to a spare port on the same computer, for example 127.0.0.1 UDP 17038. In **Timecode**, set the port and choose **Record Columns**. Trigger columns while timecode moves. Stop recording, copy the take into the draft and review it before applying. **Capture at Playhead** stamps one column manually. A take holds up to 4,096 triggers.
5. Disarm, check the actual receiving application, turn off Rehearsal and save. Use Show Lock to protect the Set and settings. Arm only when ready. **Disarm** stops future triggers. It cannot recall messages already sent.

In grandMA3 Bridge mode, the receiver owns its own Set, GO and arm state. Stopping Bridge stops the clock feed. Disarm the receiver separately, especially when it has a backup input. The grandMA3 **Standalone** panel runs its own Set without a browser. The desk does not host the web server or decode Dante audio.

## Save and stop

**Apply Set** changes the running session. **Export Set** saves a file to the device using the browser. Export before stopping the host. Drafts, recorded takes and timecode settings are temporary. Closing the browser alone leaves the engine running.

On Mac, choose **Stop Dashboard** in TrigIT, then review the applied changes. The native show resumes disarmed. In Resolume, disarm before removing the effect or saving the composition. On the standalone computer, disarm and press Ctrl+C in the terminal.

For a headless start, run `TrigITDashboard --no-browser --port 0 --rehearsal --set "My Show.trigit"`. Open the printed address on the computer. Port 0 picks a free local port. `--rehearsal` starts with OSC muted and can be changed by the operator. Run `TrigITDashboard --help` for the other options.
