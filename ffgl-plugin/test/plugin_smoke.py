# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the built macOS bundle in the offscreen FFGL host on an idle test Mac."""
import json
from pathlib import Path
import socket
import struct
import subprocess
import time
from urllib import error, request

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build"
FIXTURE = ROOT.parent / "ma3-plugin/spec/fixtures/example.trigit"
LOOP = "127.0.0.1"
BASE = "http://127.0.0.1:7318"
http = request.build_opener(request.ProxyHandler({}))


def api(path="status", data=None, expected=200):
    body = json.dumps(data).encode() if data is not None else None
    r = request.Request(BASE + "/api/" + path, body, {"X-TrigIT": "1", "Content-Type": "application/json"})
    try:
        response = http.open(r, timeout=3)
    except error.HTTPError as e:
        response = e
    with response:
        payload = json.load(response)
        assert response.status == expected, (response.status, data, payload)
        return payload


def wait_for(predicate):
    end = time.monotonic() + 2
    while time.monotonic() < end:
        state = api()
        if predicate(state):
            return state
        time.sleep(0.02)
    raise AssertionError(state)


def command(op, expected=200, **values):
    return api("command", {"op": op, "revision": api()["revision"], **values}, expected)


def send_ltc(group):
    # Synthetic 25 fps LTC, 48 kHz, stereo 24-bit native Dante multicast.
    # TTL zero keeps these test packets on this host.
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
        sender.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(LOOP))
        sender.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 0)
        sender.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_LOOP, 1)
        high = False
        start = time.monotonic()
        for frame in range(16):
            word = (0xbffc << 64) | (1 << 48) | ((frame // 10) << 8) | (frame % 10)
            block = bytearray()
            for bit in range(80):
                for edge in (True, bool(word & (1 << bit))):
                    high ^= edge
                    block += bytes([64 if high else 192, 0, 0, 0, 0, 0]) * 12
            for part in range(40):
                offset = frame * 1920 + part * 48
                packet = struct.pack(">BII", 2, 1, offset) + block[part * 288:(part + 1) * 288]
                sender.sendto(packet, (group, 4321))
                time.sleep(max(0, start + (offset + 48) / 48000 - time.monotonic()))


def smoke(host):
    def read_until(marker):
        for line in host.stdout:
            if marker in line:
                return line.strip()
        raise AssertionError("Offscreen host exited before " + marker)

    def simulate(value, expected):
        host.stdin.write(value + "\n")
        host.stdin.flush()
        result = read_until("Host arm=")
        assert expected in result, result

    read_until("Serving empty Set")
    assert api()["source"] == "empty" and not api()["armed"]
    assert not api("access")["enabled"]
    for path in ("index.html", "dashboard.js", "dashboard.css"):
        url = BASE + "/" + ("" if path == "index.html" else path)
        with http.open(url, timeout=2) as res:
            assert res.read() == (ROOT / "web" / path).read_bytes(), "Rebuild web assets: " + path
    print("Serving real web files, local only")

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver:
        receiver.bind((LOOP, 0))
        receiver.settimeout(0.3)
        port = receiver.getsockname()[1]
        document = json.loads(FIXTURE.read_text())
        document["set"]["destinations"][0].update(host=LOOP, port=port)
        command("apply", document=document)
        assert api("set")["document"] == document
        command("options", options={"locked": True})
        command("restore", 409)
        command("options", 409, options={"locked": False, "offset": 1})
        command("options", options={"locked": False})
        command("options", options={"rehearsal": True, "offset": 2})
        command("arm", armed=True)
        simulate("read", "arm=1 changed=1")
        command("go", id="10")
        receiver.sendto(b"Art-Net\0\0\x97\0\x0e\0\0" + bytes([23, 59, 59, 0, 1]), (LOOP, 6454))
        wait_for(lambda s: s["current"] == "10" and s["playhead"] == "01:00:00:00")
        assert "Rehearsal" in api()["history"][0]["message"]
        try:
            raise AssertionError(("Rehearsal emitted output", receiver.recv(512)))
        except socket.timeout:
            pass
        api("command", {"op": "arm", "armed": False})
        simulate("read", "arm=0 changed=1")
        simulate("1", "arm=0")
        assert not api()["armed"]
        simulate("0", "arm=0")
        simulate("1", "arm=1")
        wait_for(lambda s: s["armed"])
        simulate("0", "arm=0")
        wait_for(lambda s: not s["armed"])
        print("Lock, manual GO, rehearsal silence, +2 frames and FFGL arm edges passed")

        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reserve:
            reserve.bind((LOOP, 0))
            feedback = reserve.getsockname()[1]
            command("options", 409, options={"recordPort": feedback})
        command("options", options={"rehearsal": False, "offset": 0, "recordPort": feedback})
        command("arm", 409, armed=True)
        receiver.sendto(b"Art-Net\0\0\x97\0\x0e\0\0" + bytes([5, 0, 0, 1, 1]), (LOOP, 6454))
        wait_for(lambda s: s["playhead"] == "01:00:00:05")
        address = b"/composition/columns/4/connect"
        receiver.sendto(address + bytes(4 - len(address) % 4) + b",i\0\0" + struct.pack(">i", 1), (LOOP, feedback))
        wait_for(lambda s: s["recordings"] == [{"column": 4, "timecode": "01:00:00:05"}])
        command("options", options={"recordPort": 0})
        command("clearRecordings")
        assert not api()["recordings"]
        print("Recording, busy port rejection and arming interlock passed")

        group = "239.255.213.187"
        command("options", options={"source": "artnetFirst", "group": group, "interface": LOOP})
        command("arm", armed=True)
        receiver.sendto(b"Art-Net\0\0\x97\0\x0e\0\0" + bytes([0, 0, 0, 1, 1]), (LOOP, 6454))
        assert receiver.recv(512).startswith(b"/composition/columns/1/connect\0")
        send_ltc(group)
        state = wait_for(lambda s: s["liveSource"] == "dante" and s["danteHealthy"])
        assert state["frameRate"] == "25" and state["current"] == "10", state
        try:
            raise AssertionError(("Duplicate on failover", receiver.recv(512)))
        except socket.timeout:
            pass
        command("go", id="10")
        assert receiver.recv(512).startswith(b"/composition/columns/1/connect\0")
        command("arm", armed=False)
        command("restore")
        assert api()["source"] == "empty"
        print("Art-Net to loopback Dante LTC failover, no duplicate, manual delivery and restore passed")


if __name__ == "__main__":
    with socket.socket() as guard:
        guard.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        guard.bind((LOOP, 7318))
        guard.listen()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as guard:
        guard.bind(("0.0.0.0", 6454))
    with subprocess.Popen([BUILD / "ffgl-test", BUILD / "TrigIT.bundle/Contents/MacOS/TrigIT",
                           FIXTURE, "--serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as host:
        try:
            smoke(host)
        finally:
            host.communicate("\n", timeout=10)
        assert host.returncode == 0
