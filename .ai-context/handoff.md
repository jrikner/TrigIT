# TrigIT handoff — 2026-11-07 (evening)

Repo: `jrikner/TrigIT` (Swift package, macOS app). Work on a branch from `main`, one PR per ticket, squash-merge after the user says "Merge it". Run `git pull` first: `main` is at `cc8cae7` (PR #53) or later.

## Next up: the Start/Stop Actions redesign (3 tickets, all `ready-for-agent`)

Do them in this order; #55 assumes #54's rule.

1. **#54 – A timecode Stop no longer Ends a Song** (engine + Glossary + tests)
2. **#55 – Song detail: one page with Start and End sections** (UI)
3. **#56 – Song list shows Start and Stop Action counts** (UI)

The tickets hold the full spec. Decisions behind them (from a grilling session with the user):

| Decision | Chosen | Rejected |
|---|---|---|
| Song detail layout | One page, Start section then End section | Keep Timing/Actions tabs; three tabs |
| Names | Sections "Start" / "End"; lists "Start Actions" / "Stop Actions" (Glossary) | "When it starts / When it ends" |
| Telling sections apart | Symbol (`play.fill` / `stop.fill`) + position, **no colour** — colour is reserved for state | Tinted sections |
| Song list | Counts: "2 Start Actions, 1 Stop Action" | Stop-only marker; nothing |
| Empty Stop Actions | **One collapsed line** with end time, Stop Note, "No Stop Actions", Add | Full mirrored section (my recommendation, user overrode) |
| Manual buttons | In each section; labelled **"Send Start"** / **"Send Stop"** | Top header; "Fire / Fire Stop" (my recommendation, user overrode); icons only |
| Span switch | Top of page under the Song name | In the Start section |
| What Ends a Song | **Only** playing past the end time, or the Stop Note | Timecode Stop as an End (today's behaviour); per-Song option |
| After a timecode Stop inside a Song | Song **stays current**, is **re-armed** (restart inside it fires Start Actions again), sends **no** Stop Actions; a later Stop Note still Ends it | No current Song after Stop; no re-arm |
| Glossary | Update Ending / Stop / Stop Actions; DJ pull-up example uses a Stop Note | Leave it |

User's words on Stop: "If the timecode dies it doesn't count as an end. Only when passing an end note or getting an end MIDI trig does."

## How to check UI work (no screen control here)

The user declines computer-use screen access. What works:
- Capture a TrigIT window without screen control: `screencapture -x -o -l <CGWindowID>`. Get the ID with a tiny Swift script over `CGWindowListCopyWindowInfo` (owner "TrigIT", layer 0, height > 100). Sheets show inside the main window's capture.
- To reach a screen, add a **temporary** hook in `ContentView` `.onAppear` keyed on an env var (e.g. `TRIGIT_UI=show`) that sets `mode`/`section`, calls `model.replaceSet(...)` with an in-memory Set and sets `model.documentURL = nil` so nothing is saved, then launch `.build/debug/TrigIT` with the env var. Mark hook lines `// AUDIT-HOOK` and delete them before committing (`grep -rn AUDIT Sources` must be empty).
- Don't change the saved timecode source (`selectSource` persists to UserDefaults) in hooks.

## Build and install the app

- `scripts/build-app.sh` → `build/TrigIT.app` (version 1.0, build = commit count; `TRIGIT_VERSION=x.y` overrides). Then the user's copy: `ditto build/TrigIT.app ~/Applications/TrigIT.app` and `lsregister -f` it. Quit TrigIT with `osascript -e 'tell application id "com.trigit.TrigIT" to quit'` first — a kill counts as a crash and the next launch skips the welcome screen.
- Launch behaviour: a normal launch shows the welcome screen; after a crash or forced quit it reopens the last Set straight away (`TrigIT.quitCleanly` in UserDefaults). It still starts **Armed** every launch (user hasn't asked to change that).

## Conventions the user set

- Ask questions with the multi-question picker, **four per round**, recommended option first.
- When the user says "File it as tickets", file GitHub issues instead of building.
- `swift test` must pass (128 tests now); test the engine only through public inputs/outputs (CLAUDE.md).

## Still open elsewhere

- **#28** UI polish leftovers — only decisions and untested items remain: segmented controls / pop-ups at system size (recommend leaving), Action rows keep editable fields (recommend keeping), DMX Universe stepper (not needed), heavier small-size icon wave, separate welcome window, real hardware, macOS 13–15.
- **Playhead red flash** fires after every normal Stop too (Simulator, end of show), not only on lost timecode. Offered to split "stopped" (steady) from "lost" (flashing); user hasn't answered. Revisit after #54, since Stop semantics change there.
- Icon gotcha: `actool` renders SVG **strokes** badly (gaps fill in). The wave in `Resources/AppIcon.icon/Assets/wave.svg` is drawn as filled capsules on purpose; keep it that way.
