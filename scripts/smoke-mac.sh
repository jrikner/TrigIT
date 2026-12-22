#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs build/TrigIT.app as a person would and checks what no unit test can:
# opening a .trigit file, one copy at a time, and quitting while Armed.
# For CI only: it kills TrigIT and changes its saved state.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${CI:-}" == true ]] || { echo "This kills TrigIT and changes its saved state, so it runs in CI only." >&2; exit 1; }

APP="$PWD/build/TrigIT.app"
LOGS="$HOME/Library/Logs/TrigIT"
WORK="$(mktemp -d)"
HELPER="$WORK/helper"
cat > "$HELPER.swift" <<'SWIFT'
import AppKit
let app = NSWorkspace.shared.runningApplications.first { $0.executableURL?.lastPathComponent == "TrigIT" }
if CommandLine.arguments[1] == "quit" {
    print(app?.terminate() == true ? "asked" : "not asked") // as ⌘Q does
} else {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    print(windows.filter { window in
        let height = (window[kCGWindowBounds as String] as? [String: CGFloat])?["Height"] ?? 0
        return window[kCGWindowOwnerPID as String] as? pid_t == app?.processIdentifier
            && window[kCGWindowLayer as String] as? Int == 0 && height >= 600
    }.count)
}
SWIFT
swiftc -o "$HELPER" "$HELPER.swift"
for name in One Two Three; do
    printf '{"format":"TrigIT Set","version":1,"set":{"id":"1","name":"%s","stopTime":2,"destinations":[],"songs":[]}}' "$name" > "$WORK/$name.trigit"
done

fail() {
    echo "FAILED: $1" >&2
    cat "$LOGS"/* 2>/dev/null | tail -40 >&2
    screencapture -x build/smoke-mac.png || true
    exit 1
}
logged() { cat "$LOGS"/* 2>/dev/null | grep -cF "$1" || true; }
# Waits up to 30 s for `text` to be in the log `count` times.
wait_logged() {
    for _ in $(seq 60); do [[ "$(logged "$1")" -ge "$2" ]] && return; sleep 0.5; done
    fail "the log doesn't say \"$1\" $2 time(s)"
}
running() { pgrep -x TrigIT | wc -l | tr -d ' '; }
wait_running() {
    for _ in $(seq 40); do [[ "$(running)" == "$1" ]] && return; sleep 0.5; done
    fail "$(running) copies of TrigIT run, not $1"
}

echo "A Set opened from the Finder starts TrigIT with it"
open -a "$APP" "$WORK/One.trigit"
wait_logged "Opened One.trigit" 1

echo "Another one opens in the same window"
open -a "$APP" "$WORK/Two.trigit"
wait_logged "Opened Two.trigit" 1
sleep 2
[[ "$("$HELPER" windows)" == 1 ]] || fail "$("$HELPER" windows) windows are open, not 1"

echo "A second copy ends itself"
first="$(pgrep -x TrigIT)"
"$APP/Contents/MacOS/TrigIT" & second=$!
for _ in $(seq 20); do kill -0 $second 2>/dev/null || break; sleep 0.5; done
kill -0 $second 2>/dev/null && fail "the second copy is still running"
wait $second || fail "the second copy ended with an error"
[[ "$(pgrep -x TrigIT)" == "$first" ]] || fail "the first copy didn't survive"

echo "Disarmed, it quits when asked"
"$HELPER" quit
wait_running 0

echo "Killed, it comes back Armed"
open -a "$APP" "$WORK/One.trigit"
wait_logged "Opened One.trigit" 2
sleep 1
pkill -9 -x TrigIT
wait_running 0
armed="$(logged "Armed")"
open -a "$APP"
wait_logged "Opened One.trigit" 3
wait_logged "Armed" $((armed + 1))

echo "Armed, it asks before it opens another Set, and before it quits"
open -a "$APP" "$WORK/Three.trigit"
sleep 3
[[ "$(logged "Opened Three.trigit")" == 0 ]] || fail "it opened a Set without asking"
pkill -9 -x TrigIT # the question is still open; start over
wait_running 0
open -a "$APP"
wait_logged "Opened One.trigit" 4
sleep 2
"$HELPER" quit
sleep 3
screencapture -x build/smoke-mac.png || true
[[ "$(running)" == 1 ]] || fail "it quit while Armed without asking"
pkill -9 -x TrigIT
echo "All passed"
