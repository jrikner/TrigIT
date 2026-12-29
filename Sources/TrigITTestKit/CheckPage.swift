// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

extension TestKit {
    private struct PageTest: Encodable {
        var number: Int, title: String, about: String, fps: Int, expected: [Expected]
    }

    /// The kit's one page: how to run the tests, and a check of the Fire Log.
    /// It works offline; the log never leaves the computer.
    public static func checkPage() throws -> String {
        let data = tests.map {
            PageTest(number: $0.number, title: $0.title, about: $0.about, fps: $0.rate.nominalFramesPerSecond, expected: $0.expected)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(data), as: UTF8.self)
        return page.replacingOccurrences(of: "/*TESTS*/[]", with: json)
    }

    private static let page = #"""
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>TrigIT test kit</title>
    <style>
    :root { color-scheme: light dark; --line: #8884; --ok: light-dark(#18713a, #5fd38a); --bad: light-dark(#b3261e, #ff8a80); }
    body { font: 16px/1.5 system-ui, sans-serif; max-width: 46rem; margin: 2rem auto; padding: 0 1rem; }
    h1 { margin-bottom: 0; } h2 { margin-top: 2.5rem; } li { margin: .4rem 0; }
    #drop { display: block; border: 2px dashed var(--line); border-radius: 12px; padding: 2rem; text-align: center; cursor: pointer; }
    #drop.over { border-color: currentColor; }
    #verdict { font-size: 1.25rem; font-weight: 600; margin: 1.5rem 0; }
    details { border: 1px solid var(--line); border-radius: 8px; padding: .6rem 1rem; margin: .6rem 0; }
    summary { cursor: pointer; font-weight: 600; }
    table { border-collapse: collapse; width: 100%; font-variant-numeric: tabular-nums; margin-top: .5rem; }
    td, th { text-align: left; padding: .25rem .5rem .25rem 0; border-top: 1px solid var(--line); vertical-align: top; }
    .ok { color: var(--ok); } .bad { color: var(--bad); }
    </style>
    </head>
    <body>
    <h1>TrigIT test kit</h1>
    <p>Play recorded LTC into TrigIT, then check that every Song fired when it should. It takes about 10 minutes.</p>
    <p><strong>LTC is a loud, harsh noise.</strong> Send it only to TrigIT's input, never to speakers or headphones.</p>

    <h2>1. Set up</h2>
    <ol>
    <li>Open <strong>TrigIT test kit.trigit</strong> in TrigIT.</li>
    <li>Cable the player's audio output to an input on TrigIT's audio interface. The player can be another computer, or a track in Ableton Live with Warp off.</li>
    <li>In <strong>Edit → Timecode</strong>, set Primary to <strong>LTC</strong> and that input. Set Backup to <strong>None</strong>.</li>
    <li>To see the messages arrive, set the Destination "OSC monitor" to something that receives OSC. This is optional.</li>
    <li><strong>Arm</strong> TrigIT.</li>
    </ol>

    <h2>2. Play</h2>
    <p>Play <strong>All tests.wav</strong> once, from start to end, without pausing. To repeat one test, play its file from <strong>One at a time</strong>, and wait 3 seconds between files.</p>

    <h2>3. Check</h2>
    <p>Export the log from <strong>Edit → Fire Log → Export…</strong>, then drop the CSV file here. The file stays on this computer.</p>
    <label id="drop">Drop the Fire Log here, or click to choose it<input id="file" type="file" accept=".csv,text/csv" hidden></label>
    <p id="verdict" role="status"></p>
    <div id="results"></div>

    <script>
    const tests = /*TESTS*/[];
    const $ = id => document.getElementById(id);

    function el(tag, text, className) {
      const e = document.createElement(tag);
      if (text !== undefined) e.textContent = text;
      if (className) e.className = className;
      return e;
    }

    // The CSV's rows. A quoted field may hold commas, quotes and line breaks.
    function parseCSV(text) {
      const rows = [[]];
      for (const m of text.replace(/^\uFEFF/, "").matchAll(/("(?:[^"]|"")*"|[^,\r\n]*)(,|\r?\n|$)/g)) {
        const field = m[1];
        rows[rows.length - 1].push(field[0] === '"' ? field.slice(1, -1).replace(/""/g, '"') : field);
        if (m[2] === "") break;
        if (m[2] !== ",") rows.push([]);
      }
      return rows.filter(r => r.length >= 4 && r[0] !== "time");
    }

    // One Fire Log row as an event to check, or null for a row that isn't one.
    function readEvent([, timecode, kind, detail]) {
      let m;
      if (kind === "Fired" && (m = detail.match(/^Fired (.+?)( by hand| by its Start Note)?( \(disarmed, nothing sent\))?$/)))
        return { kind, song: m[1], at: timecode, disarmed: !!m[3] };
      if (kind === "Ended" && (m = detail.match(/^(.+) ended \(/))) return { kind, song: m[1], at: timecode };
      if (kind === "Jump") return { kind, at: (detail.match(/(\d\d:\d\d:\d\d:\d\d)$/) || [])[1] };
      if (kind === "Stop" || kind === "Dropout") return { kind };
      return null;
    }

    // Splits the log into runs, one for each time a test was played.
    function findRuns(rows) {
      const runs = [];
      let run = null;
      for (const row of rows) {
        const event = readEvent(row);
        const begins = event && event.kind === "Fired" && event.song.match(/^Test (\d) begins$/);
        if (begins) runs.push(run = { test: tests.find(t => t.number === +begins[1]), events: [], sent: 0, failed: [], disarmed: false });
        if (!run) continue;
        if (event) { run.events.push(event); run.disarmed ||= !!event.disarmed; }
        else if (/^T\d Song/.test(row[3])) {
          if (row[2] === "Sent") run.sent++;
          if (row[2] === "Failed") run.failed.push(row[3]);
        }
      }
      return runs.filter(r => r.test);
    }

    const frames = (timecode, fps) => {
      const [h, m, s, f] = timecode.split(":").map(Number);
      return ((h * 60 + m) * 60 + s) * fps + f;
    };
    const same = (a, b) => a.kind === b.kind && (a.song || "") === (b.song || "");

    // Lines the events up with the expected lines (longest common
    // subsequence), so one missing line doesn't make every later one wrong.
    function compare(run) {
      const want = run.test.expected, got = run.events;
      const best = Array.from({ length: want.length + 1 }, () => Array(got.length + 1).fill(0));
      for (let i = want.length - 1; i >= 0; i--)
        for (let j = got.length - 1; j >= 0; j--)
          best[i][j] = same(want[i], got[j]) ? 1 + best[i + 1][j + 1] : Math.max(best[i + 1][j], best[i][j + 1]);
      const lines = [];
      let i = 0, j = 0;
      while (i < want.length || j < got.length) {
        if (i < want.length && j < got.length && same(want[i], got[j]) && best[i][j] === 1 + best[i + 1][j + 1]) {
          const w = want[i++], g = got[j++];
          const late = w.at ? frames(g.at || "0:0:0:0", run.test.fps) - frames(w.at, run.test.fps) : 0;
          const ok = late >= 0 && late <= w.late;
          lines.push({ ok, event: g, want: w, note: ok ? "OK" : `Wrong time: ${Math.abs(late)} frames ${late < 0 ? "early" : "late"}` });
        } else if (j >= got.length || (i < want.length && best[i + 1][j] >= best[i][j + 1])) {
          lines.push({ ok: false, event: null, want: want[i++], note: "Missing" });
        } else {
          const g = got[j++];
          // Once the test is over, the silence or the next file adds these.
          if (i === want.length && ["Stop", "Jump", "Dropout"].includes(g.kind)) continue;
          lines.push({ ok: false, event: g, want: null, note: "Should not have happened" });
        }
      }
      // One message for each time a Song (not the marker) fired or ended.
      const messages = want.filter(w => /^T\d Song/.test(w.song || "")).length;
      const problems = [];
      if (run.disarmed) problems.push("TrigIT was disarmed, so nothing was sent. Arm it and play the test again.");
      else if (run.sent + run.failed.length !== messages)
        problems.push(`Messages logged: ${run.sent + run.failed.length}. There should be ${messages}.`);
      // Not a failure: a computer with nothing listening on the port can refuse them.
      const note = run.failed.length ? `Messages that failed to send: ${run.failed.length}. That is normal if nothing receives OSC at the Destination. The first: ${run.failed[0]}` : "";
      return { lines, problems, note, ok: !problems.length && lines.every(l => l.ok) };
    }

    const name = e => e.kind + (e.song ? " " + e.song : "");

    function check(text) {
      $("results").replaceChildren();
      const runs = findRuns(parseCSV(text));
      if (!runs.length) {
        $("verdict").className = "bad";
        $("verdict").textContent = "No tests found in this file. Is it a Fire Log exported with the test kit's Set open?";
        return;
      }
      let failed = 0, missing = 0;
      for (const test of tests) {
        const played = runs.filter(r => r.test === test);
        if (!played.length) missing++;
        for (const [index, run] of (played.length ? played : [null]).entries()) {
          const result = run && compare(run);
          if (result && !result.ok) failed++;
          const box = el("details"), title = el("summary");
          title.append(`Test ${test.number}: ${test.title}${played.length > 1 ? ` (run ${index + 1})` : ""} – `,
                       el("span", !result ? "not played" : result.ok ? "passed" : "FAILED", !result ? "" : result.ok ? "ok" : "bad"));
          box.append(title, el("p", test.about));
          if (result) {
            box.open = !result.ok || !!result.note;
            for (const problem of result.problems) box.append(el("p", problem, "bad"));
            if (result.note) box.append(el("p", result.note));
            const table = el("table"), head = el("tr");
            for (const h of ["Event", "Expected at", "Logged at", "Result"]) head.append(el("th", h));
            table.append(head);
            for (const line of result.lines) {
              const row = el("tr");
              row.append(el("td", name(line.want || line.event)), el("td", (line.want && line.want.at) || "–"),
                         el("td", (line.event && line.event.at) || "–"), el("td", line.note, line.ok ? "ok" : "bad"));
              table.append(row);
            }
            box.append(table);
          }
          $("results").append(box);
        }
      }
      $("verdict").className = failed ? "bad" : missing ? "" : "ok";
      const notPlayed = missing ? ` ${missing} of ${tests.length} tests not played.` : "";
      $("verdict").textContent = failed ? `${failed} of ${runs.length} runs failed.${notPlayed}`
        : missing ? `Everything played passed.${notPlayed}` : `All ${tests.length} tests passed.`;
    }

    $("file").onchange = async e => { if (e.target.files[0]) check(await e.target.files[0].text()); e.target.value = ""; };
    addEventListener("dragover", e => { e.preventDefault(); $("drop").classList.add("over"); });
    addEventListener("dragleave", () => $("drop").classList.remove("over"));
    addEventListener("drop", async e => {
      e.preventDefault();
      $("drop").classList.remove("over");
      if (e.dataTransfer.files[0]) check(await e.dataTransfer.files[0].text());
    });
    </script>
    </body>
    </html>

    """#
}
