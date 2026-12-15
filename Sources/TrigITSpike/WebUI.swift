// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import TrigITEngine

// The Windows UI (issue #1, ADR 0004): a page in the browser, served by the
// app on 127.0.0.1. The page only reads; timecode and firing never wait on it.

extension SpikeSession {
    /// What the page shows, polled as JSON.
    public struct Status: Encodable, Equatable {
        public struct SongRow: Encodable, Equatable {
            public var name: String
            public var start: String?
            public var end: String?
            public var current: Bool
        }

        public struct FireRow: Encodable, Equatable {
            public var at: Double
            public var timecode: String
            public var song: String
            public var ended: Bool
            public var framesLate: Int?
            public var failed: Bool
            public var sent: Int
            public var skipped: Int
            public var suppressed: Int
        }

        public var set: String
        public var playhead: String?
        public var frameRate: String?
        public var following: String
        public var input: String?
        public var alert: String?
        public var signalLost: Bool
        public var stopped: Bool
        public var songs: [SongRow]
        /// Newest first.
        public var recentFires: [FireRow]
        public var fired: Int
        public var missed: Int
        public var doubleFires: Int
        public var dryRun: Bool
        public var sent: Int
        public var skipped: Int
        public var suppressed: Int
        public var failedSends: Int
    }

    /// Only take the snapshot under the session lock. Format timecodes and
    /// build the Song rows on the HTTP thread after releasing it. Copy the
    /// last 20 fires so the next fire never has to copy the entire log.
    public func statusSnapshot(sources: [SpikeOptions.Source] = []) -> () -> Status {
        let recent = Array(fires.suffix(20))
        return { [engine, startedAt, songsFired, missedFires, doubleFires, dryRun,
                  sentCount, skippedActions, suppressedSends, failedSends] in
            let current = engine.currentSongID
            let input = engine.liveSource == .primary ? sources.first : sources.dropFirst().first
            let alertText: String? = switch engine.alert {
            case .primaryLostRunningOnBackup: "Primary timecode lost, following the Backup"
            case .allTimecodeLost: "All timecode lost"
            case nil: nil
            }
            return Status(
                set: engine.set.name,
                playhead: engine.playhead.map { "\($0)" },
                frameRate: engine.frameRate.map { "\($0.rawValue) fps" },
                following: engine.liveSource.rawValue,
                input: input.map { $0 == .ltc ? "LTC" : "Art-Net" },
                alert: alertText,
                signalLost: engine.alert == .allTimecodeLost,
                stopped: engine.isStopped,
                songs: engine.set.songs.map {
                    .init(name: $0.name, start: $0.hasSpan ? "\($0.start)" : nil, end: $0.hasSpan ? "\($0.end)" : nil,
                          current: $0.id == current)
                },
                recentFires: recent.reversed().map {
                    .init(at: $0.time - startedAt, timecode: "\($0.timecode)", song: $0.songName, ended: $0.ended,
                          framesLate: $0.framesLate, failed: $0.failures > 0, sent: $0.sends,
                          skipped: $0.skipped, suppressed: $0.suppressed)
                },
                fired: songsFired,
                missed: missedFires,
                doubleFires: doubleFires,
                dryRun: dryRun,
                sent: sentCount,
                skipped: skippedActions,
                suppressed: suppressedSends,
                failedSends: failedSends)
        }
    }

    public func status() -> Status { statusSnapshot()() }
}

/// Answers one HTTP/1.1 request. The caller owns the socket: it reads the
/// request, writes the response and closes the connection.
public enum WebUI {
    /// `status` is called only for /status, so the caller's lock is held only then.
    public static func respond(to request: [UInt8], status: () -> SpikeSession.Status) -> [UInt8] {
        let firstLine = String(decoding: request.prefix { $0 != 13 && $0 != 10 }, as: UTF8.self)
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else {
            return response(405, "text/plain", Array("Only GET".utf8))
        }
        switch parts[1].split(separator: "?").first ?? "" {
        case "/":
            return response(200, "text/html; charset=utf-8", Array(page.utf8))
        case "/status":
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let body = (try? encoder.encode(status())) ?? Data("{}".utf8)
            return response(200, "application/json", Array(body))
        default:
            return response(404, "text/plain", Array("Not found".utf8))
        }
    }

    static func response(_ code: Int, _ type: String, _ body: [UInt8]) -> [UInt8] {
        let reason = [200: "OK", 404: "Not Found", 405: "Method Not Allowed"][code] ?? ""
        let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Array(head.utf8) + body
    }

    // ponytail: polls /status 10 times a second; switch to Server-Sent Events if that ever shows up in a profile.
    static let page = #"""
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>TrigIT</title>
    <style>
      :root {
        color-scheme: light dark;
        --bg: #141516; --fg: #f5f6f7; --dim: #adb1b7; --line: #36393c;
        --ok: #58df9d; --warn: #ffbc57; --bad: #ff7779;
        --mono: ui-monospace, Consolas, monospace;
      }
      @media (prefers-color-scheme: light) {
        :root { --bg: #fafafa; --fg: #17191c; --dim: #575d65; --line: #d7d9de;
                --ok: #087448; --warn: #915100; --bad: #be2431; }
      }
      * { box-sizing: border-box; }
      body { margin: 0; font: 15px/1.45 "Segoe UI", system-ui, sans-serif; background: var(--bg); color: var(--fg); }
      header, main { width: min(100% - 2rem, 84rem); margin: auto; }
      header { display: flex; align-items: center; gap: .75rem; padding: 1rem 0; border-bottom: 1px solid var(--line); }
      h1 { font-size: 1.15rem; margin: 0; letter-spacing: -.04em; }
      #set { overflow: hidden; white-space: nowrap; text-overflow: ellipsis; color: var(--dim); }
      #mode { margin-left: auto; flex-shrink: 0; font-weight: 650; }
      #alert:not(:empty) { padding: .8rem 1rem; text-align: center; color: white; background: #ad1d2b; font-weight: 600; }
      main { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1fr); gap: 2rem; padding: 2rem 0; }
      #monitor { container-type: inline-size; }
      #playhead { font: bold 6vw/1.2 var(--mono); font-size: 14cqw; letter-spacing: -.02em; }
      #signal { display: flex; justify-content: space-between; gap: .5rem; color: var(--dim); font-size: .9rem; }
      #source { text-transform: capitalize; }
      #current { font-size: clamp(1.35rem, 5cqw, 2rem); font-weight: 650; margin: .25rem 0 1.5rem; overflow-wrap: anywhere; }
      #counts { border-block: 1px solid var(--line); display: grid; grid-template-columns: repeat(3, 1fr);
                gap: .8rem; padding: 1rem 0; color: var(--dim); font-size: .85rem; }
      #counts b { display: block; color: var(--fg); font-size: 1.45rem; font-variant-numeric: tabular-nums; }
      h2 { font-size: .78rem; text-transform: uppercase; letter-spacing: .08em; color: var(--dim); margin: 0 0 .5rem; }
      section + section { margin-top: 2rem; }
      table { width: 100%; border-collapse: collapse; }
      td { padding: .65rem .5rem; border-bottom: 1px solid var(--line); overflow-wrap: anywhere; }
      td.tc { font: .9rem var(--mono); white-space: nowrap; overflow-wrap: normal; }
      .end::before { content: " – "; }
      td:last-child { text-align: right; }
      tr.current { font-weight: 600; background: color-mix(in srgb, currentColor 9%, transparent); }
      tr.current td:first-child { box-shadow: inset 3px 0 currentColor; }
      .dim, .tc { color: var(--dim); }
      .ok { color: var(--ok); }
      .warn, #counts .warn { color: var(--warn); }
      .bad, #counts .bad { color: var(--bad); }
      @media (max-width: 860px) {
        main { grid-template-columns: minmax(0, 1fr); padding: 1.25rem 0; gap: 1.5rem; }
        #playhead { font-size: min(14cqw, 5rem); }
      }
      @media (max-width: 520px) {
        header { flex-wrap: wrap; }
        #set { order: 3; width: 100%; }
        td { padding: .6rem .25rem; font-size: .88rem; }
        td.tc { font-size: .78rem; line-height: 1.45; }
        .end { display: block; }
        .end::before { content: ""; }
      }
    </style>
    </head>
    <body>
    <header><h1>TrigIT</h1><span id="set"></span><span id="mode">Connecting…</span></header>
    <div id="alert" role="alert"></div>
    <main>
      <div id="monitor">
        <div id="signal"><strong id="rate">Waiting for timecode</strong><span id="source"></span></div>
        <div id="playhead" class="dim">--:--:--:--</div>
        <div id="current">—</div>
        <div id="counts">
          <div><b id="fired">0</b>Fired</div>
          <div><b id="missed">0</b>Missed</div>
          <div><b id="double">0</b>Double fires</div>
          <div><b id="sent">0</b><span id="sendLabel">OSC sent</span></div>
          <div><b id="skipped">0</b>Skipped</div>
          <div><b id="failed">0</b>Failed sends</div>
        </div>
      </div>
      <div>
        <section><h2>Songs</h2><table aria-label="Songs"><tbody id="songs"></tbody></table></section>
        <section><h2>Recent fires</h2><table aria-label="Recent fires"><tbody id="fires"></tbody></table></section>
      </div>
    </main>
    <script>
    const $ = id => document.getElementById(id);
    function show(id, text, style = "") {
      const el = $(id);
      if (el.textContent !== String(text)) el.textContent = text;
      if (el.className !== style) el.className = style;
    }
    function cell(row, text, style = "") {
      const td = row.insertCell();
      td.textContent = text;
      td.className = style;
      return td;
    }
    function renderSongs(songs) {
      const table = $("songs");
      table.replaceChildren();
      if (!songs.length) cell(table.insertRow(), "No Songs in this Set", "dim");
      for (const song of songs) {
        const row = table.insertRow();
        if (song.current) {
          row.className = "current";
          row.setAttribute("aria-current", "true");
        }
        cell(row, song.name);
        const time = cell(row, song.start || "No timecode", "tc");
        if (song.start) {
          const end = document.createElement("span");
          end.className = "end";
          end.textContent = song.end;
          time.append(end);
        }
      }
    }
    function renderFires(fires) {
      const table = $("fires");
      table.replaceChildren();
      if (!fires.length) cell(table.insertRow(), "None yet", "dim");
      for (const f of fires) {
        const row = table.insertRow();
        cell(row, f.timecode, "tc");
        cell(row, (f.ended ? "Ended " : "Fired ") + f.song);
        const notes = [];
        if (f.sent) notes.push(f.sent + " sent");
        if (f.suppressed) notes.push(f.suppressed + " suppressed");
        if (f.skipped) notes.push(f.skipped + " skipped");
        if (f.framesLate > 0) notes.push(f.framesLate + (f.framesLate === 1 ? " frame late" : " frames late"));
        if (f.failed) notes.push("Send failed");
        cell(row, notes.join(" · ") || "—", f.failed ? "bad" : f.skipped || f.framesLate > 0 ? "warn" : "dim");
      }
    }
    let lastSongs, lastFires;
    function render(s) {
      const current = s.songs.find(song => song.current);
      const lost = s.signalLost;
      show("set", s.set);
      show("mode", s.dryRun ? "Dry run · OSC off" : "OSC enabled", s.dryRun ? "warn" : "bad");
      show("source", s.following + (s.input ? " · " + s.input : " source"));
      show("playhead", s.playhead || "--:--:--:--", lost ? "bad" : s.stopped || !s.playhead ? "dim" : current ? "ok" : "warn");
      show("rate", lost ? "Signal lost" : s.stopped ? "Stopped" : s.frameRate || "Waiting for timecode");
      show("current", current ? current.name : s.playhead ? "Between Songs" : "—");
      show("alert", s.alert || "");
      show("fired", s.fired);
      show("missed", s.missed, s.missed ? "bad" : "");
      show("double", s.doubleFires, s.doubleFires ? "bad" : "");
      show("sent", s.dryRun ? s.suppressed : s.sent);
      show("sendLabel", s.dryRun ? "OSC suppressed" : "OSC sent");
      show("skipped", s.skipped, s.skipped ? "warn" : "");
      show("failed", s.failedSends, s.failedSends ? "bad" : "");
      const songs = JSON.stringify(s.songs), fires = JSON.stringify(s.recentFires);
      if (songs !== lastSongs) renderSongs(s.songs);
      if (fires !== lastFires) renderFires(s.recentFires);
      lastSongs = songs;
      lastFires = fires;
    }
    async function poll() {
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(), 1500);
      try {
        const r = await fetch("/status", {cache: "no-store", signal: controller.signal});
        if (!r.ok) throw new Error();
        render(await r.json());
      } catch {
        show("alert", "Not connected to TrigIT. Retrying…");
        show("mode", "Offline", "bad");
        show("source", "");
        show("rate", "Last known counts and fires");
        show("playhead", "--:--:--:--", "dim");
        show("current", "—");
        const current = $("songs").querySelector(".current");
        current?.removeAttribute("aria-current");
        current?.classList.remove("current");
        lastSongs = undefined;
      } finally {
        clearTimeout(timeout);
        setTimeout(poll, 100);
      }
    }
    poll();
    </script>
    </body>
    </html>
    """#
}
