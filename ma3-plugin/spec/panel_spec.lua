-- SPDX-License-Identifier: GPL-3.0-or-later
-- Run the packaged plugin in a simulated MA station. The environment
-- intercepts every command, socket and Set write. No onPC or hardware.
local plan = require("trigit_plan")

local function station(settings)
    local file = assert(io.open("spec/fixtures/example.trigit", "rb"))
    local s = { now = 10, signals = {}, commands = {}, packets = {}, errors = {}, widgets = {}, incoming = {}, writes = 0, text = file:read("a") }
    file:close()
    local vars = { TrigITStartMacro = "1", TrigITSetPath = "memory.trigit", TrigITSetName = "memory.trigit", TrigITRate = "25" }
    for k, v in pairs(settings or {}) do vars["TrigIT" .. k] = v end
    s.vars = vars
    local function widget(parent)
        local object = { Parent = function() return parent end, Append = widget }
        s.widgets[#s.widgets + 1] = object
        return setmetatable(object, { __index = function(t, key)
            if type(key) == "number" then t[key] = widget(t); return t[key] end
        end })
    end
    local display = { W = 1600, H = 1000 }
    display.ScreenOverlay = widget(display)
    local slots = { { Time = 0 }, { Time = 0 }, Children = function(self) return self end }
    local lines = {
        { no = 1, name = "TrigIT Resolume", DestinationIP = "127.0.0.1", Port = 7000, SendCommand = true },
        EnableOutput = true, Children = function(self) return self end,
    }
    local udp = {
        settimeout = function(_, n) s.timeout = n; return true end, setoption = function() return true end,
        setsockname = function(_, ip, port) s.feedbackPort = port; return true end,
        receivefrom = function()
            if #s.incoming == 0 then return nil, "timeout" end
            return table.unpack(table.remove(s.incoming, 1))
        end,
        sendto = function(_, bytes, ip, port)
            s.packets[#s.packets + 1] = { bytes = bytes, ip = ip, port = port }
            return #bytes
        end,
        close = function() s.closed = true end,
    }
    local env = setmetatable({
        Time = function() return s.now end, GlobalVars = function() return vars end,
        GetVar = function(v, k) return v[k] end, SetVar = function(v, k, value) v[k] = value end,
        DataPool = function() return { Timecodes = { Children = function() return {} end } } end,
        Root = function() return { TimecodeSlots = slots, ShowData = { OSCBase = lines } } end,
        GetDisplayByIndex = function(n) if n == 1 then return display end end,
        GetFocusDisplay = function() return display end, IsObjectValid = function() return true end,
        Cmd = function(cmd) s.commands[#s.commands + 1] = cmd; return "OK" end,
        Printf = function() end, ErrPrintf = function(err) s.errors[#s.errors + 1] = err end,
        MessageBox = function(data)
            s.dialog = data
            if s.interrupt and data.title:find(s.interrupt, 1, true) then s.signals.TrigITDisarm() end
            if s.replies then return table.remove(s.replies, 1) or { result = 0 } end
            return s.reply or { result = 0 }
        end,
        PopupInput = function(data) return 1, data.items[s.selection or 1] end,
        require = function(name)
            assert.equal("socket", name)
            if s.noSocket then error("LuaSocket unavailable") end
            return { udp4 = function() return udp end }
        end,
        io = { open = function(path, mode)
            assert.equal("memory.trigit", path)
            return {
                read = function() return s.text end,
                write = function(_, text) assert.equal("wb", mode); s.text = text; s.writes = s.writes + 1; return true end,
                close = function() return true end,
            }
        end },
    }, { __index = _G })
    local main = assert(loadfile("dist/TrigIT.lua", "t", env))("TrigIT", "TrigIT", s.signals, {})
    local run = coroutine.create(main)
    function s:step(primary, backup, elapsed)
        self.now = self.now + (elapsed or 0.04)
        if primary then slots[1].Time = primary * 16777216 end
        if backup then slots[2].Time = backup * 16777216 end
        local ok, why = coroutine.resume(run)
        assert(ok, tostring(why))
    end
    function s:command(text) main(nil, text) end
    function s:tap(action) self.signals["TrigIT" .. action](); self:step() end
    function s:listen()
        self.replies = {
            { result = 2, inputs = { Destination = "Resolume" } },
            { result = 1, inputs = { ["  Sender IPv4"] = "127.0.0.1", [" Feedback port"] = "7001", Destination = "Resolume" } },
        }
        self:tap("Record")
        self.replies = nil
    end
    function s:shows(text)
        for _, object in ipairs(self.widgets) do
            if (object.Text or ""):find(text, 1, true) then return true end
        end
        return false
    end
    s:step()
    return s
end

describe("packaged native MA panel", function()
    it("renders current Song, countdown, GO and a synchronous emergency disarm", function()
        local s = station()
        s:step(3599)
        assert.is_true(s:shows("Intro starts in 0:01"))
        s:step(3600)
        assert.is_true(s:shows("Intro"))
        assert.is_true(s:shows("DISARM"))
        assert.same({}, s.commands)
        s:tap("Arm")
        s:tap("Go")
        assert.same({ 'SendOSC 1 "/composition/columns/1/connect,i,1"' }, s.commands)
        s:command("go Intro")
        s:tap("Disarm")
        s:command("go Intro")
        s:step()
        assert.equal(1, #s.commands)
        assert.matches("Arm first", s.errors[1])
    end)

    it("mutes automatic and manual Actions and prevents live Bridge in Rehearsal", function()
        local s = station()
        s:tap("Rehearsal")
        s:tap("Arm")
        s:step(3600)
        s:command("fire Intro")
        s:step(3600.04)
        assert.is_true(s:shows("TEST ARMED"))
        assert.is_true(s:shows("(muted)"))
        assert.same({}, s.commands)
        s:tap("Disarm")
        s.reply = { result = 1, inputs = { ["Receiver IP"] = "127.0.0.1" } }
        s:tap("Bridge")
        s:tap("Arm")
        s:step(3601)
        assert.same({}, s.packets)
        assert.matches("Rehearsal mutes Bridge", s.errors[1])
    end)

    it("checks OSC routing without sending and protects settings and Set changes under Show Lock", function()
        local s = station({ ShowLock = "Yes" })
        local original = s.text
        s:step(100)
        s:tap("Diagnostics")
        assert.matches("SendCommand true", s.dialog.message)
        assert.matches("Primary", s.dialog.message)
        for _, action in ipairs({ "Settings", "Set", "Import", "Rehearsal", "Bridge" }) do
            s:tap(action)
            assert.matches("Show Lock", s.dialog.title)
        end
        s:command("record 8")
        assert.equal(original, s.text)
        assert.same({}, s.commands)
        s:tap("Arm")
        s:command("go Intro")
        s:step()
        assert.equal(1, #s.commands)
    end)

    it("records a column at the offset Playhead, rejects stale readings and never sends on capture", function()
        local s = station()
        s.reply = { result = 1, selectors = { ["   Timecode slot"] = 1, ["  Backup slot"] = 3, [" Frame rate"] = 2, Mode = 1 },
            inputs = { ["Offset frames"] = "+2", ["Bridge computer IP"] = "" } }
        s:tap("Settings")
        s:step(100, 100)
        s:command("record 27")
        local set = plan.readSet(s.text)
        assert.equal("00:01:40:02", set.songs[3].start)
        assert.equal("/composition/columns/27/connect", set.songs[3].startActions[1].osc.address)
        s:step(101, 101)
        s.reply = { result = 1, inputs = { [" Column"] = "32", Destination = "Resolume" } }
        s:tap("Record")
        assert.equal("00:01:41:02", plan.readSet(s.text).songs[4].start)
        s:step(nil, nil, 1)
        s:command("record 28")
        assert.equal(4, #plan.readSet(s.text).songs)
        assert.matches("moving timecode", s.errors[1])
        assert.same({}, s.commands)
    end)

    it("drops queued commands when a different show takes over", function()
        local s = station()
        s:tap("Arm")
        s:command("go Intro")
        s.vars.TrigITRun = "different-show"
        s:step(3600)
        assert.same({}, s.commands)
        assert.is_true(s:shows("TrigIT stopped"))
    end)

    it("rejects a conflicting recording without modifying the Set", function()
        local s = station()
        s:step(3600)
        local before = s.text
        s:command("record 17")
        assert.equal(before, s.text)
        assert.matches("overlaps", s.errors[1])
    end)

    it("listens only on explicit request and applies a reviewed take once", function()
        local s = station()
        assert.is_nil(s.feedbackPort)
        s:listen()
        assert.equal(7001, s.feedbackPort)
        assert.equal(0, s.timeout)
        local bytes = "/composition/columns/7/connect\0\0,i\0\0\0\0\0\1"
        s.incoming = { { bytes, "127.0.0.2" } }
        s:step(99)
        s.incoming = { { bytes, "127.0.0.1" } }
        s:step(100)
        assert.is_true(s:shows("Review · 1"))
        s:command("arm")
        assert.matches("before arming", s.errors[1])
        assert.equal(0, s.writes)
        s:tap("Record")
        assert.is_true(s.closed)
        assert.matches("Column 7", s.dialog.message)
        assert.equal(0, s.writes)
        s.reply = { result = 1 }
        s:tap("Record")
        assert.equal(1, s.writes)
        assert.equal("00:01:40:00", plan.readSet(s.text).songs[3].start)
        assert.same({}, s.commands)
    end)

    it("never starts while locked, armed or bridging and discards on DISARM", function()
        local locked = station({ ShowLock = "Yes" })
        locked:listen()
        assert.is_nil(locked.feedbackPort)
        local bridge = station({ Mode = "Bridge" })
        bridge:listen()
        assert.is_nil(bridge.feedbackPort)
        local s = station()
        s:tap("Arm")
        s:listen()
        assert.is_nil(s.feedbackPort)
        s:tap("Disarm")
        s:listen()
        s.incoming = { { "/composition/columns/7/connect\0\0,T\0\0", "127.0.0.1" } }
        s:step(100)
        assert.is_true(s:shows("Review · 1"))
        s:tap("Disarm")
        assert.is_true(s.closed)
        assert.is_false(s:shows("Review · 1"))
        assert.equal(0, s.writes)
        assert.same({}, s.commands)
    end)

    it("does not revive a listener or apply stale edits after panic interrupts a dialog", function()
        local s = station()
        s.interrupt = "Record OSC feedback"
        s:listen()
        assert.is_nil(s.feedbackPort)
        s.interrupt = nil
        s:listen()
        s.incoming = { { "/composition/columns/7/connect\0\0,T\0\0", "127.0.0.1" } }
        s:step(100)
        s.interrupt = "review"
        s.reply = { result = 1 }
        s:tap("Record")
        assert.is_true(s.closed)
        assert.equal(0, s.writes)
    end)

    it("reports unavailable LuaSocket and leaves manual recording usable", function()
        local s = station()
        s.noSocket = true
        s:listen()
        assert.matches("LuaSocket", s.dialog.message)
        assert.is_nil(s.feedbackPort)
        s:step(100)
        s:command("record 17")
        assert.equal(1, s.writes)
    end)

    it("forwards the active offset slot only after Bridge starts and stops on panic", function()
        local s = station({ Mode = "Bridge", BridgeTo = "127.0.0.1", BackupSlot = 2, Offset = 1 })
        s:step(100, 100)
        assert.same({}, s.packets)
        s:tap("Arm")
        s:step(101, 101)
        assert.equal(1, #s.packets)
        assert.equal(6454, s.packets[1].port)
        assert.equal(1, s.packets[1].bytes:byte(15))
        s:step(nil, 102, 0.4)
        assert.equal(2, #s.packets)
        assert.is_true(s:shows("running on backup"))
        s:command("panic")
        s:step(103, 103)
        assert.equal(2, #s.packets)
        assert.is_true(s.closed)
        assert.same({}, s.commands)
    end)
end)
