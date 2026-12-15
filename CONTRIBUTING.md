# Contributing to TrigIT

Thanks for helping. Bug reports and feature ideas go in [Issues](https://github.com/jrikner/TrigIT/issues/new/choose); code goes in a pull request against `main`.

## Build and test

```sh
swift test          # every target this platform can build
swift run TrigIT    # the app, macOS 13+ only
```

The package has three parts:

- `TrigITProtocols`: pure encoders and decoders (OSC, LTC, MIDI, MTC, Art-Net, sACN, MSC, DMX).
- `TrigITEngine`: the Show Engine. No I/O; it emits `.send` events and the app does the sending.
- `TrigITApp`: SwiftUI and the hardware and network adapters. macOS only.

The protocols and the engine build and test on Linux too, and CI runs `swift test` on Linux and macOS for every PR. Keep them free of Apple-only frameworks.

## Building the dashboard

The standalone host and FFGL plugin share one engine and browser interface. Install Git, CMake 3.20 or newer and a C++17 compiler. The first build fetches pinned dependencies. From the repository root run

```sh
cmake -S ffgl-plugin -B ffgl-plugin/build -DCMAKE_BUILD_TYPE=Release
cmake --build ffgl-plugin/build --config Release --parallel 3
ctest --test-dir ffgl-plugin/build -C Release --output-on-failure
cmake --install ffgl-plugin/build --config Release --prefix build/TrigITDashboard
```

Open the host in `build/TrigITDashboard`. The [dashboard guide](docs/dashboard.md) explains the controls. Installing Python 3 enables the process handoff test. On Mac, `scripts/build-app.sh` builds and embeds a universal helper. A debug `swift run TrigIT` looks for the helper under `ffgl-plugin/build`.

## Building on Windows

Windows builds the portable core, dashboard, FFGL effect and Windows preview. The SwiftUI app requires macOS. See [ADR 0002](docs/adr/0002-windows-spike.md) and [ADR 0004](docs/adr/0004-windows-browser-ui.md) for how it's put together.

1. Install the Swift toolchain for Windows, version 6.4.2 (CI's `SWIFT_VERSION`), following [swift.org/install/windows](https://www.swift.org/install/windows/). It installs Visual Studio's C++ build tools and the Windows SDK too. Use a newer toolchain only if CI moves to it.
2. Install [Git for Windows](https://git-scm.com/download/win) and clone the repository.
3. In a new terminal (so the toolchain is on the PATH), in the repository folder:

   ```powershell
   swift build
   swift test
   swift build -c release --product TrigITWindows
   .build\release\TrigITWindows.exe docs\windows-spike-example.trigit
   ```

For the full Windows package install CMake and run `./scripts/package-windows.ps1` after the release build. Then run `./scripts/smoke-windows.ps1` in PowerShell 7. The Set-first command above follows Art-Net Timecode on UDP port 6454 and opens the status page at <http://127.0.0.1:7319/>. `--help` lists the options, and [the Windows guide](docs/windows-spike.md) explains the test.

Windows API calls go through the small C shim in `Sources/CWindowsIO`. Keep logic in the portable `TrigITSpike` target, so `swift test` covers it on the Mac and Linux too. CI's `windows` job builds, tests and smoke-runs the preview on every push to main; on a pull request, run it by hand with **Actions → CI → Run workflow** on your branch.

## Words and decisions

- Use the vocabulary in [GLOSSARY.md](GLOSSARY.md): Set, Song, Destination, Start Actions and so on. The Set is `ShowSet` in code because `Set` clashes with the Swift standard library.
- Decisions that are hard to undo are written up in [docs/adr/](docs/adr/). Read the relevant ADR before changing something it covers, and add one when you make such a decision.

## Tests

- **Show Engine:** test it through its public inputs (timecode readings, Set updates) and its outputs (`EngineEvent`s), never its internal state.
- **Protocol codecs:** test against reference bytes from the protocol's specification, or against an independent implementation (libltc for LTC; the Python `sacn` and `stupidArtnet` libraries for sACN and ArtDmx). Say in the test where the bytes come from.
- If a change touches real timecode or real Destinations, say in the PR what you ran it against.

## Sign your commits (DCO)

Every commit must be signed off under the [Developer Certificate of Origin](https://developercertificate.org): a `Signed-off-by: Your Name <you@example.com>` line that says you have the right to submit the change under this project's license. `git commit -s` adds it. There is no CLA.

A CI check fails the PR if any of its commits lacks the line. To fix that, sign off the commits and force-push:

```sh
git rebase --signoff main
git push --force-with-lease
```

## License

TrigIT is licensed under the GNU General Public License, version 3 or later (`GPL-3.0-or-later`); see [LICENSE](LICENSE). By contributing you agree your changes are licensed the same way.

[NOTICE](NOTICE) adds one term under GPL §7(b): modified versions must keep the attribution "Originally created by Jonathan Rikner" in their README and in the app's About window. Don't remove it.
