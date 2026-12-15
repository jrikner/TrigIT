-- SPDX-License-Identifier: GPL-3.0-or-later
-- Receive only Resolume column presses. A take is always in memory. Socket
-- construction is injected by the MA adapter and never happens on startup.
local edit = require("setedit")
local plan = require("trigit_plan")

local M = { MAX_RECORDS = 256, MAX_PACKET = 8192, MAX_PER_POLL = 8 }

-- A single OSC 1.0 argument. Match both the address and the padded type
-- tag exactly. No incoming command text is ever copied to an Action.
local function press(bytes)
    local zero = bytes:find("\0", 1, true)
    if not zero then return end
    local digits = bytes:sub(1, zero - 1):match("^/composition/columns/(%d+)/connect$")
    if not digits or #digits > 10 then return end
    local column = tonumber(digits)
    if column < 1 or column > 2147483647 then return end
    local padded = (zero + 3) // 4 * 4
    if bytes:sub(zero, padded) ~= ("\0"):rep(padded - zero + 1) then return end
    local fields = bytes:sub(padded + 1)
    if fields == ",T\0\0" then return column end
    if #fields ~= 8 then return end
    local tag = fields:sub(1, 4)
    if tag == ",i\0\0" and string.unpack(">i4", fields, 5) > 0 then return column end
    if tag == ",f\0\0" then
        local value = string.unpack(">f", fields, 5)
        if value > 0 and value < math.huge then return column end
    end
end

function M.columns(packet)
    if type(packet) ~= "string" or #packet > M.MAX_PACKET then return {} end
    local columns, seen, left = {}, {}, 64
    local function read(bytes, depth)
        left = left - 1
        if left < 0 or depth > 4 or #bytes == 0 or #bytes % 4 ~= 0 then return false end
        if bytes:sub(1, 8) == "#bundle\0" then
            if #bytes < 16 then return false end
            local at = 17 -- skip the bundle timestamp, record against the live slot
            while at <= #bytes do
                local length = string.unpack(">I4", bytes, at)
                at = at + 4
                if length == 0 or length % 4 ~= 0 or length > #bytes - at + 1 then return false end
                if not read(bytes:sub(at, at + length - 1), depth + 1) then return false end
                at = at + length
            end
        else
            local column = press(bytes)
            if column and not seen[column] then
                seen[column] = true
                columns[#columns + 1] = column
            end
        end
        return true
    end
    return read(packet, 0) and columns or {}
end

local Take = {}
Take.__index = Take

function Take:stop()
    if self.socket then
        pcall(self.socket.close, self.socket)
        self.socket = nil
    end
end

function M.listen(socket, sender, port, destination)
    local octets = { (sender or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") }
    for i = 1, 4 do
        local value = tonumber(octets[i])
        if not value or value > 255 or tostring(value) ~= octets[i] or (i == 1 and (value == 0 or value >= 224)) then
            return nil, "Specify the exact sender IPv4 address."
        end
    end
    port = math.tointeger(tonumber(port))
    if not port or port < 1024 or port > 65535 or port == 6454 or port == 4321 then
        return nil, "Choose a dedicated UDP port from 1024 to 65535, excluding 4321 and 6454."
    end
    if not destination or not destination.usesOSC then return nil, "Choose an existing OSC Destination." end
    if destination.port == port then return nil, "Use a different port for feedback and outgoing OSC." end
    if not socket or not (socket.udp4 or socket.udp) then return nil, "LuaSocket UDP is unavailable here." end
    local take = setmetatable({ sender = sender, port = port, destination = destination.name, records = {}, seen = {} }, Take)
    local ok, why = pcall(function()
        local udp = assert((socket.udp4 or socket.udp)())
        take.socket = udp
        assert(udp:settimeout(0))
        assert(udp:setsockname("0.0.0.0", port))
    end)
    if not ok then
        take:stop()
        return nil, ("Cannot listen on UDP %d. %s"):format(port, tostring(why))
    end
    return take
end

-- Drain packets while the slot is stopped so old presses are never reused.
function Take:poll(position)
    if not self.socket then return end
    for _ = 1, M.MAX_PER_POLL do
        local ok, data, sender = pcall(self.socket.receivefrom, self.socket, M.MAX_PACKET + 1)
        if not ok or not data then
            if not ok or sender ~= "timeout" then
                self.problem = "Feedback stopped. " .. tostring(ok and sender or data)
                self:stop()
            end
            return
        end
        if position and sender == self.sender then
            for _, column in ipairs(M.columns(data)) do
                local key = position .. "/" .. column
                if not self.seen[key] then
                    self.seen[key] = true
                    self.records[#self.records + 1] = { position = position, column = column }
                    if #self.records == M.MAX_RECORDS then
                        self.problem = "Take full. Review before recording more."
                        return self:stop()
                    end
                end
            end
        end
    end
end

-- Build the entire proposed edit on a copy. Walk backwards so each new
-- Song can end before the next. Simultaneous presses share a Start list.
function Take:stage(set, rate)
    if self.socket then return nil, "Stop recording first." end
    if #self.records == 0 then return nil, "No column presses recorded." end
    local copy, why = plan.readSet(edit.encode(set))
    if not copy then return nil, why end
    local times, groups = {}, {}
    for _, row in ipairs(self.records) do
        if not groups[row.position] then
            times[#times + 1] = row.position
            groups[row.position] = {}
        end
        table.insert(groups[row.position], row.column)
    end
    table.sort(times)
    local first = #copy.songs + 1
    for i = #times, 1, -1 do
        local at, columns = times[i], groups[times[i]]
        local song, problem = edit.record(copy, at, columns[1], self.destination, rate)
        if not song then return nil, at .. " " .. problem end
        for j = 2, #columns do
            local action, err = edit.addAction(copy, song.id, self.destination, "osc",
                ("/composition/columns/%d/connect"):format(columns[j]), "1", "start")
            if not action then return nil, err end
        end
        if #columns > 1 then song.name = ("Columns %s @ %s"):format(table.concat(columns, ", "), at) end
    end
    for i = 0, #times // 2 - 1 do
        local a, b = first + i, #copy.songs - i
        copy.songs[a], copy.songs[b] = copy.songs[b], copy.songs[a]
    end
    return copy
end

return M
