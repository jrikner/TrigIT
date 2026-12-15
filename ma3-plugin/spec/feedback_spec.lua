-- SPDX-License-Identifier: GPL-3.0-or-later
-- OSC 1.0 wire examples. No network I/O.
local feedback = require("feedback")
local edit = require("setedit")

local function message(n, tag, value)
    local path = ("/composition/columns/%s/connect"):format(n)
    local address = path .. ("\0"):rep(4 - #path % 4)
    return address .. "," .. tag .. "\0\0" .. (value or "")
end
local function bundle(...)
    local data = { "#bundle\0", string.pack(">I8", 1) }
    for _, item in ipairs({ ... }) do data[#data + 1] = string.pack(">I4", #item) .. item end
    return table.concat(data)
end
local function column(n) return message(n, "i", string.pack(">i4", 1)) end
local sender = "192.168.10.1"

local function rig()
    local session = { closed = false, queue = {}, reads = 0 }
    local set = edit.newSet("Test")
    local destination = assert(edit.putDestination(set, "Resolume", sender, 7000))
    local udp = {
        settimeout = function(_, value) session.timeout = value; return true end,
        setsockname = function(_, ip, port) session.host, session.port = ip, port; return true end,
        receivefrom = function()
            session.reads = session.reads + 1
            if #session.queue == 0 then return nil, "timeout" end
            return table.unpack(table.remove(session.queue, 1))
        end,
        close = function() session.closed = true end,
    }
    local socket = { udp4 = function() return udp end }
    session.socket, session.destination, session.udp, session.set = socket, destination, udp, set
    function session:listen()
        return assert(feedback.listen(self.socket, sender, 7001, self.destination))
    end
    return session
end

describe("OSC feedback capture", function()
    it("reads only positive presses in bounded OSC messages and nested bundles", function()
        local a, b, c = column(1), message(24, "f", string.pack(">f", 0.1)), message(300, "T")
        assert.same({ 1, 24, 300 }, feedback.columns(bundle(a, bundle(b, c), a)))
        for _, invalid in ipairs({
            message(1, "i", string.pack(">i4", 0)), message(2, "i", string.pack(">i4", -1)),
            message(3, "f", string.pack(">f", -0.5)), message(4, "f", string.pack(">f", math.huge)),
            message(5, "f", string.pack(">f", 0/0)), message(6, "F"), message(0, "T"), column(2147483648),
            column("1xyz"), column("12/exec"), a .. "test", a:sub(1, -2), a:gsub("columns", "targets"),
            bundle(a) .. string.pack(">I4", 0xffffffff), bundle(a) .. string.pack(">I4", 0),
            bundle(bundle(bundle(bundle(bundle(a))))), ("x"):rep(feedback.MAX_PACKET + 1),
            "/cmd\0\0\0\0,s\0\0evil\0\0\0\0",
        }) do assert.same({}, feedback.columns(invalid)) end
    end)

    it("rejects unsafe configuration and closes a failed bind", function()
        local s = rig()
        for _, ip in ipairs({ "", "0.0.0.0", "224.1.1.1", "255.255.255.255", "127.0.0.1234", "1.02.3.4", "*" }) do
            assert.is_nil(feedback.listen(s.socket, ip, 7001, s.destination))
        end
        for _, port in ipairs({ "abc", 100, 65536, 6454, 4321, 7000, 1234.5 }) do
            assert.is_nil(feedback.listen(s.socket, sender, port, s.destination))
        end
        assert.is_nil(feedback.listen(s.socket, sender, 7001, nil))
        assert.is_nil(feedback.listen(nil, sender, 7001, s.destination))
        assert.is_nil(s.host)
        s.udp.setsockname = function() return nil, "busy" end
        assert.is_nil(feedback.listen(s.socket, sender, 7001, s.destination))
        assert.is_true(s.closed)
    end)

    it("filters by sender and live frame, deduplicates presses and groups simultaneous columns", function()
        local s = rig()
        local take = s:listen()
        assert.same({ 0, "0.0.0.0", 7001 }, { s.timeout, s.host, s.port })
        s.queue = { { column(1), sender } }
        take:poll(nil)
        s.queue = { { column(2), "192.168.10.2" }, { bundle(column(3), column(4)), sender }, { column(3), sender } }
        take:poll("01:00:00:01")
        s.queue = { { column(5), sender } }
        take:poll("01:00:00:03")
        assert.equal(3, #take.records)
        assert.is_nil(take:stage(s.set, "25"))
        take:stop()
        local result = assert(take:stage(s.set, "25"))
        assert.equal(0, #s.set.songs)
        assert.equal(2, #result.songs)
        assert.equal("01:00:00:02", result.songs[1]["end"])
        assert.equal(2, #result.songs[1].startActions)
        assert.equal("/composition/columns/4/connect", result.songs[1].startActions[2].osc.address)
        assert.equal("/composition/columns/5/connect", result.songs[2].startActions[1].osc.address)
        assert(edit.putSong(s.set, nil, "Existing", "01:00:00:00", "01:00:00:02"))
        local original = edit.encode(s.set)
        assert.is_nil(take:stage(s.set, "25"))
        assert.equal(original, edit.encode(s.set))
    end)

    it("limits work and closes a full take or a failed socket", function()
        local s = rig()
        local take = s:listen()
        for n = 1, feedback.MAX_RECORDS + 2 do s.queue[n] = { column(n), sender } end
        take:poll("00:00:00:01")
        assert.equal(feedback.MAX_PER_POLL, s.reads)
        for _ = 1, feedback.MAX_RECORDS do take:poll("00:00:00:01") end
        assert.equal(feedback.MAX_RECORDS, #take.records)
        assert.is_true(s.closed)
        local bad = rig()
        local broken = bad:listen()
        bad.udp.receivefrom = function() error("socket error") end
        broken:poll("00:00:00:02")
        assert.is_true(bad.closed)
        assert.matches("socket error", broken.problem)
    end)
end)
