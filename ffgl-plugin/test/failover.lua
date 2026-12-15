-- SPDX-License-Identifier: GPL-3.0-or-later
-- Deterministic two-source test at the decoder/engine boundary. No sockets.
local root = arg[0]:match("^(.*[/\\])") or ""
package.path = root .. "../src/?.lua;" .. root .. "../../ma3-plugin/src/?.lua;" .. package.path
local host = require("host")
local json = require("json")

local sent = 0
function host.send()
    sent = sent + 1
    return true
end

local function packet(origin, seconds, frames, at)
    host.packet("Art-Net\0\0\x97\0\x0e\0\0" .. string.char(frames, seconds, 0, 0, 1), at, origin)
end

local previous
local function status()
    local _, _, _, _, _, _, current = host.status(false)
    if current then previous = json.decode(current) end
    return previous
end

host.start(0)
host.setCues({ "00:00:00:00", "00:00:02:00" }, { "/a", "/b" }, "7000")
for _, pair in ipairs({ { "artnet", "dante" }, { "dante", "artnet" } }) do
    local primary, backup = table.unpack(pair)
    host.setArmed(false)
    host.options(primary .. "First", 0, false, false, false)
    host.setArmed(true)
    sent = 0
    packet(primary, 0, 0, 0)
    assert(status().liveSource == primary and sent == 1)
    packet(backup, 0, 5, 0.2)
    assert(status().liveSource == primary and status().artnetHealthy and status().danteHealthy)
    assert(status().playhead == "00:00:00:00")
    -- Losing the preferred source switches inside the same Song.
    host.tick(0.27)
    packet(backup, 0, 7, 0.28)
    assert(status().liveSource == backup and status().playhead == "00:00:00:07" and sent == 1)
    -- Restoring the preferred source alone cannot switch back.
    packet(primary, 2, 0, 0.3)
    assert(status().liveSource == backup and sent == 1)
    packet(backup, 2, 0, 0.32)
    assert(status().liveSource == backup and sent == 2)
    host.tick(0.6)
    packet(primary, 2, 8, 0.61)
    assert(status().liveSource == primary and sent == 2)
    host.tick(3)
    assert(status().signal == "stopped" and sent == 2)
    print(primary .. " -> " .. backup .. " -> " .. primary .. " without duplicate sends")
end
