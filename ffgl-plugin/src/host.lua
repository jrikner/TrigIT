-- SPDX-License-Identifier: GPL-3.0-or-later
-- The Show Engine inside an FFGL plugin. It follows Art-Net and decoded
-- Dante LTC and turns Actions into OSC datagrams. The C++ core owns
-- the sockets and the clock, and sets host.send(address, port, bytes).
-- The engine, timecode and json modules are ma3-plugin/src's, unchanged.

local json = require("json")
local engine = require("engine")
local timecode = require("timecode")

local host = {}
host.send = function() return false end

local RATES = { [0] = "24", "25", "29.97 DF", "30" }
-- Monitoring must work even when no file or Cue has been entered yet.
local state = {
    engine = engine.new(), armed = false, names = {}, message = "No Set loaded",
    revision = 0, armRevision = 0, history = {}, dirty = true,
    primary = "artnet", offset = 0, lastSeen = {}, healthy = {},
    sent = {}, sentIDs = {},
}

-- A run can include many more Songs than fit in the rolling Fire Log.
local function resetSent()
    state.sent, state.sentIDs, state.sentJSON = {}, {}, nil
end

-- Keep history separate from the FFGL log, which the render thread drains.
local function clipped(text)
    if #text > 512 then text = text:sub(1, utf8.offset(text, 0, 513) - 1) .. "…" end
    return utf8.len(text) and text or "(invalid UTF-8)"
end

local function report(message, kind, song, event)
    message = clipped(message)
    state.message, state.dirty = message, true
    table.insert(state.history, 1, {
        timecode = state.engine.playhead or "", song = clipped(song or ""), kind = kind or "info", message = message,
        revision = state.revision, songID = event and tostring(event.song) or "", reason = event and event.reason or "",
    })
    state.history[65] = nil
    state.historyChanged = true
    if host.log then host.log(message) end
end

-- The timecode ("hh:mm:ss:ff") and frame rate of an ArtTimeCode packet, as
-- Sources/TrigITProtocols/ArtNetTimecode.swift reads it; nil for anything else.
function host.artTimecode(bytes)
    if #bytes < 19 or bytes:sub(1, 10) ~= "Art-Net\0\0\x97" then return nil end
    local f, s, m, h, kind = bytes:byte(15, 19)
    local rate = RATES[kind]
    local info = rate and timecode.RATES[rate]
    if not info or h > 23 or m > 59 or s > 59 or f >= info.nominal then return nil end
    -- Drop-frame has no frames 0 and 1 at the start of a minute, except each tenth.
    if info.dropFrame and s == 0 and f < 2 and m % 10 ~= 0 then return nil end
    return ("%02d:%02d:%02d:%02d"):format(h, m, s, f), rate
end

local function padded(text)
    return text .. ("\0"):rep(4 - #text % 4)
end

-- The OSC 1.0 packet for a Set's OSC message, as OSCMessage.encoded() in
-- Sources/TrigITProtocols/OSC.swift; nil and a reason if it can't be encoded.
function host.osc(message)
    local address = type(message) == "table" and message.address
    if type(address) ~= "string" or not address:match("^/[^%s%z]*$") then return nil, "invalid OSC address" end
    if message.arguments ~= nil and type(message.arguments) ~= "table" then return nil, "invalid OSC arguments" end
    local tags, values = { "," }, {}
    for _, argument in ipairs(message.arguments or {}) do
        if type(argument) ~= "table" then return nil, "invalid OSC argument" end
        if type(argument.int) == "number" and math.tointeger(argument.int)
            and argument.int >= -2147483648 and argument.int <= 2147483647 then
            tags[#tags + 1], values[#values + 1] = "i", (">i4"):pack(argument.int)
        elseif type(argument.float) == "number" and math.abs(argument.float) <= 3.4028234663852886e38 then
            tags[#tags + 1], values[#values + 1] = "f", (">f"):pack(argument.float)
        elseif type(argument.string) == "string" and not argument.string:find("%z") then
            tags[#tags + 1], values[#values + 1] = "s", padded(argument.string)
        else
            return nil, "invalid or out-of-range OSC argument"
        end
    end
    return padded(address) .. padded(table.concat(tags)) .. table.concat(values)
end

local function send(event)
    local song, action, destination = state.names[event.song] or "?", event.action, event.destination
    local what = ("%s to %s"):format(song, clipped(tostring(destination.name)))
    if action.type ~= "osc" then
        report(what .. " not sent: the FFGL plugin sends OSC only", "error", song, event)
        return
    end
    local bytes, reason = host.osc(action.osc)
    if bytes and destination.usesOSC == false then bytes, reason = nil, "OSC is off for this Destination" end
    if bytes and state.rehearsal then
        report("Rehearsal, " .. what .. ": " .. action.osc.address, "info", song, event)
        return true
    end
    if bytes and (type(destination.port) ~= "number" or not math.tointeger(destination.port)
        or not host.send(tostring(destination.host), destination.port, bytes)) then
        bytes, reason = nil, "could not send to " .. tostring(destination.host)
    end
    if not bytes then
        report(what .. " not sent: " .. reason, "error", song, event)
        return false
    end
    if event.reason ~= "ending" and not state.sent[event.song] then
        state.sent[event.song] = true
        state.sentIDs[#state.sentIDs + 1] = tostring(event.song)
        state.sentJSON = nil
    end
    report(what .. ": " .. action.osc.address, event.reason == "manualFire" and "manual" or "sent", song, event)
    return true
end

local function apply(events)
    local sent = false
    if #events > 0 then state.dirty = true end
    for _, event in ipairs(events) do
        if event.kind == "send" then
            if send(event) then sent = true end
        elseif event.kind == "missingDestination" then
            local song = state.names[event.song] or "?"
            report(song .. ": an Action has no Destination", "error", song, event)
        elseif event.kind == "currentSongChanged" then
            state.song = event.song
        elseif event.kind == "alertChanged" then
            state.alert = event.alert
        elseif event.kind == "liveSourceChanged" then
            local input = event.role == "primary" and state.primary or state.backup
            report("Timecode switched to " .. (input == "dante" and "Dante LTC" or "Art-Net"))
        elseif event.kind == "stopped" then
            resetSent()
            report("Timecode stopped")
        end
    end
    return sent
end

local function revise()
    resetSent()
    state.revision = state.revision + 1
    state.dirty = true
    state.newSet = ('{"revision":%d,"document":%s}'):format(state.revision, state.document)
end

-- Keep the original file JSON, including nulls and unsupported Action metadata.
-- Rebuild the /set response only when the effective source or document changes.
local function install(set, source, text)
    text = text or json.encode({ format = "TrigIT Set", version = 1, set = set })
    if source ~= state.source or text ~= state.document then
        state.source, state.document = source, text
        revise()
    end
    local skipped = 0
    state.names = {}
    for _, song in ipairs(set.songs or {}) do
        state.names[song.id] = clipped(song.name)
        for _, list in ipairs({ song.startActions or {}, song.stopActions or {} }) do
            for _, action in ipairs(list) do
                if action.type ~= "osc" then skipped = skipped + 1 end
            end
        end
    end
    state.active = set
    state.engine:updateSet(set)
    -- Editing away the active span must never run its Stop Actions afterwards.
    local active = state.engine:song(state.song)
    if not active or not active.start then
        state.song, state.engine.currentSong, state.engine.timecodeSong = nil, nil, nil
    end
    if source == "empty" then return end
    local what = source == "cues" and "the Cues" or tostring(set.name)
    local message = ("Loaded %s: %d Songs"):format(what, #(set.songs or {}))
    if skipped > 0 then message = message .. (", %d Actions are not OSC and will not be sent"):format(skipped) end
    if state.message ~= message or source == "dashboard" then report(message) end
end

local function validTime(text)
    if type(text) ~= "string" then return false end
    local h, m, s, f = text:match("^(%d%d):(%d%d):(%d%d):(%d%d)$")
    return h and tonumber(h) < 24 and tonumber(m) < 60 and tonumber(s) < 60 and tonumber(f) < 30
end

-- The last timecode before `start`, as a string that sorts just below it.
local function before(start)
    local h, m, s, f = start:match("^(%d+):(%d+):(%d+):(%d+)$")
    local seconds, frames = (h * 60 + m) * 60 + s, tonumber(f)
    if frames > 0 then return start:sub(1, 9) .. ("%02d"):format(frames - 1) end
    seconds = math.max(seconds - 1, 0)
    return ("%02d:%02d:%02d:29"):format(seconds // 3600, seconds // 60 % 60, seconds % 60)
end

-- A Cue's OSC message: a column number launches that Resolume column; text
-- starting "/" is an OSC address, then its arguments, separated by spaces.
local function cueMessage(target)
    local column = math.tointeger(tonumber(target))
    if column and column > 0 then
        return { address = ("/composition/columns/%d/connect"):format(column), arguments = { { int = 1 } } }
    end
    local address, rest = target:match("^(/%S*)%s*(.*)$")
    if not address then return nil end
    local arguments = {}
    for word in rest:gmatch("%S+") do
        local number = tonumber(word)
        if number and math.abs(number) == math.huge then return nil end
        arguments[#arguments + 1] = math.type(number) == "integer" and { int = number }
            or number and { float = number } or { string = word }
    end
    return { address = address, arguments = arguments }
end

-- The Set the Cues typed into the plugin's parameters make: each Cue is a
-- Song from its time to the next Cue's, with one OSC Action to this computer.
-- nil if no Cue is filled in; a problem with one is returned as text.
local function cueSet()
    local byStart, starts, problem = {}, {}, nil
    for index, cue in ipairs(state.cues or {}) do
        local time, target = cue.time:match("^%s*(.-)%s*$"):gsub("[;.]", ":"), cue.target:match("^%s*(.-)%s*$")
        if time ~= "" or target ~= "" then
            local message = cueMessage(target)
            if not state.cuePort or state.cuePort < 1 or state.cuePort > 65535 then
                return nil, "Cue OSC port must be 1 to 65535"
            elseif not validTime(time) then
                problem = problem or ("Cue %d: the time must be hh:mm:ss:ff"):format(index)
            elseif not message or not utf8.len(target) then
                problem = problem or ("Cue %d: give a column number or an OSC address"):format(index)
            else
                if not byStart[time] then
                    byStart[time] = { id = tostring(index), name = "Cue " .. index, start = time, startActions = {}, stopActions = {} }
                    starts[#starts + 1] = time
                end
                local actions = byStart[time].startActions
                actions[#actions + 1] = { id = tostring(index), destination = "1", type = "osc", osc = message }
            end
        end
    end
    if #starts == 0 then return nil, problem end
    table.sort(starts)
    local songs = {}
    for i, start in ipairs(starts) do
        songs[i] = byStart[start]
        songs[i]["end"] = starts[i + 1] and before(starts[i + 1]) or "23:59:59:29"
    end
    return {
        id = "1", name = "FFGL Cues", songs = songs, stopTime = engine.DEFAULT_STOP_TIME,
        destinations = { { id = "1", name = "Resolume", host = "127.0.0.1", port = state.cuePort, usesOSC = true } },
    }, problem
end

-- The Cues are the Set if any is filled in; otherwise the file is.
local function rebuild()
    if state.locked then
        report("Show locked. FFGL edits held until unlock.")
        return
    end
    if state.source == "dashboard" then return end
    local set, problem = cueSet()
    if set then
        install(set, "cues")
    elseif not problem and state.fileSet then
        install(state.fileSet, "file", state.fileText)
    else
        install({ id = "1", name = "Untitled Set", songs = {}, destinations = {}, stopTime = engine.DEFAULT_STOP_TIME }, "empty")
        local message = state.fileError or "No Set loaded"
        if not problem and state.message ~= message then report(message, state.fileError and "error") end
    end
    if problem then report(problem, "error") end
end

function host.start(seed)
    state.revision = seed
    rebuild()
end

-- Validate the shapes the engine relies on before replacing its live Set.
-- A bad file must never leave the previous file's Actions armed.
local function readSet(text)
    local document = json.decode(text)
    assert(document.format == "TrigIT Set" and document.version == 1)
    local set = document.set
    if set.songs == nil then set.songs = {} end
    if set.destinations == nil then set.destinations = {} end
    assert(type(set.songs) == "table" and type(set.destinations) == "table")
    assert(set.stopTime == nil or type(set.stopTime) == "number")
    for _, destination in ipairs(set.destinations) do
        assert(type(destination) == "table" and destination.id)
    end
    for _, song in ipairs(set.songs) do
        assert(type(song) == "table" and song.id)
        if song.name == nil then song.name = "" end
        assert(type(song.name) == "string")
        if song.start or song["end"] then assert(validTime(song.start) and validTime(song["end"])) end
        for _, list in ipairs({ song.startActions or {}, song.stopActions or {} }) do
            assert(type(list) == "table")
            for _, action in ipairs(list) do assert(type(action) == "table") end
        end
    end
    return set
end

function host.load(text, errorMessage)
    state.fileSet, state.fileError, state.fileText = nil, errorMessage, nil
    if text then
        local ok, set = pcall(readSet, text)
        if ok then state.fileSet, state.fileText = set, text else state.fileError = "Not a TrigIT Set file" end
    end
    rebuild()
end

-- The Cue parameters: lists of times and targets, and Resolume's OSC port.
function host.setCues(times, targets, port)
    state.cues, state.cuePort = {}, math.tointeger(tonumber(port))
    for index, time in ipairs(times) do state.cues[index] = { time = time, target = targets[index] or "" } end
    rebuild()
end

function host.setArmed(armed)
    if armed and state.recording then
        state.armRevision = state.armRevision + 1
        report("Stop recording before arming.", "error")
        return state.message
    end
    if not armed then resetSent() end
    state.armed = armed
    apply(state.engine:setArmed(armed))
end

-- ShowTools validates the settings and owns any corresponding sockets. A
-- source/offset change starts fresh, without relocating an armed playhead.
function host.options(source, offset, rehearsal, locked, recording, cleared)
    local primary = (source == "artnet" or source == "artnetFirst") and "artnet" or "dante"
    local backup = source == "artnetFirst" and "dante" or source == "danteFirst" and "artnet" or nil
    if state.primary ~= primary or state.backup ~= backup or state.offset ~= offset then
        state.engine, state.song, state.alert = engine.new(state.active), nil, nil
        state.primary, state.backup, state.offset = primary, backup, offset
        state.lastSeen, state.healthy = {}, {}
    end
    local unlocking = state.locked and not locked
    state.locked, state.rehearsal, state.recording = locked, rehearsal, recording
    if unlocking then rebuild() end
    revise()
    report(cleared and "Recordings cleared" or rehearsal and "Rehearsal, OSC muted"
        or recording and "Recording column triggers" or locked and "Show locked" or "Settings updated")
end

-- Only the engine thread checks the current revision and Armed state. Both
-- may have changed since the browser fetched its snapshot or queued this request.
function host.command(op, revision, value)
    if op == "disarm" then
        host.setArmed(false)
        state.armRevision = state.armRevision + 1
        report("Disarmed from dashboard")
        return
    end
    if revision ~= state.revision then return "The Set has changed. Refresh before continuing." end
    if op == "arm" then
        local problem = host.setArmed(true)
        if problem then return problem end
        state.armRevision = state.armRevision + 1
        report("Armed from dashboard")
    elseif op == "go" then
        if not state.armed then return "Arm before pressing GO." end
        local song = state.engine:song(value)
        if not song then return "Unknown Song." end
        if #(song.startActions or {}) == 0 then return "This Song has no Start Actions." end
        if not apply(state.engine:fire(value)) then return "No OSC sent. Check the fire log." end
    elseif state.armed then
        return "Disarm before changing the Set."
    elseif state.locked then
        return "Unlock the show before changing the Set."
    elseif op == "apply" then
        local ok, set = pcall(readSet, value)
        if not ok then return "Invalid Set or timecode. Use hh:mm:ss:ff with frames 00 to 29." end
        for _, song in ipairs(set.songs) do
            if song.start and song.start > song["end"] then return "Song ends before it starts." end
            for _, list in ipairs({ song.startActions or {}, song.stopActions or {} }) do
                for _, action in ipairs(list) do
                    if action.type == "osc" then
                        local bytes, reason = host.osc(action.osc)
                        if not bytes then return reason end
                        if #bytes > 65507 then return "OSC message is too large for UDP." end
                    end
                end
            end
        end
        install(set, "dashboard", value)
    elseif op == "restore" then
        if state.source == "dashboard" then
            state.source = nil
            rebuild()
        end
    else
        return "Unknown command."
    end
end

-- The native Dante decoder supplies frames in the same shape as Art-Net.
-- Use the shared engine's sticky failover to avoid entering a Song twice.
function host.packet(bytes, now, origin)
    local position, rate = host.artTimecode(bytes)
    if not position then return end
    origin = origin or "artnet"
    if not state.healthy[origin] then state.dirty = true end
    state.lastSeen[origin], state.healthy[origin] = now, true
    if origin ~= state.primary and origin ~= state.backup then return end
    if state.offset ~= 0 then
        position = timecode.fromIndex(timecode.index(position, rate) + state.offset, rate)
    end
    apply(state.engine:handle({ timecode = position, frameRate = rate, timestamp = now },
        origin == state.primary and "primary" or "backup"))
end

function host.tick(now)
    for origin, at in pairs(state.lastSeen) do
        if now - at > engine.SOURCE_LOSS_TIME then
            state.lastSeen[origin], state.healthy[origin], state.dirty = nil, nil, true
        end
    end
    apply(state.engine:tick(now))
end

local function dashboardStatus(unavailable, notice, signal)
    local running = state.engine
    local upcoming, countdown
    for _, song in ipairs(running.set.songs) do
        if song.start and song.start > (running.playhead or "") and (not upcoming or song.start < upcoming.start) then upcoming = song end
    end
    if running.playhead and upcoming then
        local rate = running.frameRate
        local remaining = timecode.index(upcoming.start, rate) - timecode.index(running.playhead, rate)
        countdown = timecode.fromIndex(math.max(0, remaining), rate)
    end
    local fields = json.encode({
        revision = state.revision, liveSource = running.liveSource == "primary" and state.primary or state.backup,
        artnetHealthy = state.healthy.artnet or false, danteHealthy = state.healthy.dante or false,
        source = state.source, signal = signal, playhead = running.playhead or "", frameRate = running.frameRate or "",
        current = state.song or "", next = upcoming and upcoming.id or "", countdown = countdown or "",
        armed = state.armed, message = notice or state.message,
    })
    state.sentJSON = state.sentJSON or json.encode(state.sentIDs)
    return '{"sentIDs":' .. state.sentJSON .. ',' .. fields:sub(2)
end

-- High-rate DMX on the Art-Net socket must not re-encode JSON. Publish a
-- snapshot only on a real event, and send the document once per revision.
function host.status(unavailable, notice)
    local running = state.engine
    local signal = unavailable and "unavailable" or running.isStopped and "stopped"
        or running.alert == "allTimecodeLost" and "lost" or running.playhead and "live" or "waiting"
    local snapshot, document, history
    if state.dirty or state.notice ~= notice or state.unavailable ~= unavailable then
        snapshot, document = dashboardStatus(unavailable, notice, signal), state.newSet
        if state.historyChanged then
            history, state.historyChanged = json.encode(state.history), false
        end
        state.notice, state.unavailable, state.dirty, state.newSet = notice, unavailable, false, nil
    end
    return running.playhead or "", state.song and state.names[state.song] or "",
        state.armed, state.alert or "", state.message, state.armRevision, snapshot, document, history, signal == "live"
end

function host.configuration()
    return state.revision, state.armed
end

return host
