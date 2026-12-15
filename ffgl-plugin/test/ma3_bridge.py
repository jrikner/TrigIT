# SPDX-License-Identifier: GPL-3.0-or-later
"""Optional integration check. Run with Lua 5.4 and LuaSocket on PATH.
Make a take with the console's OSC receiver, then play the resulting Set
through the companion, using the console's ArtTimeCode encoder. Loopback only.
"""
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import urllib.request

root = Path(__file__).resolve().parents[2]
host = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else root / "ffgl-plugin/build/TrigITDashboard"
http = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def udp():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("127.0.0.1", 0))
    sock.settimeout(1)
    return sock


def lua(script, *args):
    command = ["lua", "-", *map(str, args)]
    code = "package.path='src/?.lua;'..package.path\n" + script
    subprocess.run(command, input=code, cwd=root / "ma3-plugin", text=True, check=True, timeout=5)


with tempfile.TemporaryDirectory() as folder, udp() as receiver:
    fixture = Path(folder) / "Recorded.trigit"
    with udp() as feedback, udp() as bridge:
        feedback_port, clock_port = feedback.getsockname()[1], bridge.getsockname()[1]
    lua(r"""
local socket, feedback, edit = require('socket'), require('feedback'), require('setedit')
local set = edit.newSet('Recorded on desk')
local destination = assert(edit.putDestination(set, 'Resolume', '127.0.0.1', tonumber(arg[1])))
local take = assert(feedback.listen(socket, '127.0.0.1', arg[2], destination))
local sender = assert(socket.udp4())
local function press(column)
    local address = '/composition/columns/' .. column .. '/connect'
    local bytes = address .. ('\0'):rep(4 - #address % 4) .. ',i\0\0' .. string.pack('>i4', 1)
    assert(sender:sendto(bytes, '127.0.0.1', tonumber(arg[2])))
end
press(9)
assert(#socket.select({ take.socket }, {}, 1) == 1)
take:poll(nil)
press(13)
press(13)
press(14)
socket.sleep(0.02)
take:poll('01:00:00:00')
take:stop()
assert(#take.records == 2 and #set.songs == 0)
local saved = assert(take:stage(set, '25'))
assert(#saved.songs == 1 and #saved.songs[1].startActions == 2)
local file = assert(io.open(arg[3], 'wb'))
assert(file:write(edit.encode(saved)))
file:close()
""", receiver.getsockname()[1], feedback_port, fixture)
    with subprocess.Popen([host, "--stdin-control", "--no-browser", "--set", fixture,
                           "--port", "0", "--artnet-port", str(clock_port)],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
        try:
            ready = process.stdout.readline()
            assert ready.startswith("READY http://127.0.0.1:"), ready
            url = ready.split()[1] + "api/"

            def api(path, body=None):
                req = urllib.request.Request(url + path, json.dumps(body).encode() if body else None,
                                             {"X-TrigIT": "1", "Content-Type": "application/json"})
                with http.open(req, timeout=3) as res:
                    return json.load(res)

            assert api("set")["document"] == json.loads(fixture.read_bytes())
            assert api("command", {"op": "arm", "armed": True, "revision": api("status")["revision"]})["ok"]
            lua(r"""
local socket, artnet = require('socket'), require('artnet')
local udp = assert(socket.udp4())
for _, time in ipairs({'00:59:59:23', '00:59:59:24', '01:00:00:00', '01:00:00:01'}) do
    assert(udp:sendto(artnet.timecode(time, '25'), '127.0.0.1', tonumber(arg[1])))
    socket.sleep(0.04)
end
""", clock_port)
            assert api("command", {"op": "arm", "armed": False})["ok"]
            for column in (13, 14):
                assert receiver.recv(512).split(b"\0")[0] == f"/composition/columns/{column}/connect".encode()
            receiver.settimeout(0.1)
            try:
                raise AssertionError("Unexpected additional output " + repr(receiver.recv(512)))
            except socket.timeout:
                pass
            process.stdin.close()
            assert process.wait(timeout=4) == 0
        finally:
            if process.poll() is None:
                process.kill()
print("Passed OSC feedback, Set transfer and two simultaneous Actions from grandMA3 Bridge timecode.")
