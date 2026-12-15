-- SPDX-License-Identifier: GPL-3.0-or-later
-- The text after `Plugin <n>` (#98), as in `Plugin TrigIT "fire Intro"`.
-- parse(text) returns { verb = ..., song = ... }, or nil and what it accepts.
-- Pure Lua, no MA calls.

local M = {}

M.USAGE = 'TrigIT accepts: "open", "start", "arm", "disarm", "toggle", "fire <Song>", "go <Song>", "stop", "record <column>", "panic", "screen <n>", "quit"'

local PLAIN = { open = true, start = true, arm = true, disarm = true, toggle = true, stop = true, quit = true, panic = true }

function M.parse(text)
    text = (text or ""):match("^%s*(.-)%s*$")
    if text == "" then return { verb = "open" } end
    local verb, rest = text:match("^(%S+)%s*(.*)$")
    verb = verb:lower()
    if verb == "record" then
        local column = rest:match("^%d+$") and math.tointeger(tonumber(rest))
        if not column or column < 1 or column > 2147483647 then return nil, 'record needs a positive column number' end
        return { verb = verb, column = column }
    end
    if verb == "go" then verb = "fire" end
    if verb == "fire" then
        local song = rest:match('^"(.*)"$') or rest
        if song == "" then return nil, 'fire needs a Song name, as in "fire Intro"' end
        return { verb = "fire", song = song }
    end
    if verb == "screen" then
        local n = tonumber(rest:match("^%d+$"))
        if not n or n < 1 then return nil, 'screen needs a screen number, as in "screen 2"' end
        return { verb = "screen", screen = n }
    end
    if PLAIN[verb] and rest == "" then return { verb = verb } end
    return nil, ('"%s" is not a TrigIT command. %s'):format(text, M.USAGE)
end

return M
