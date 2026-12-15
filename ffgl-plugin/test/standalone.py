# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the same helper handoff a native app uses. No live ports."""
import contextlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import urllib.request

binary = sys.argv[1]
fixture = Path(__file__).resolve().parents[2] / "ma3-plugin/spec/fixtures/example.trigit"
args = [binary, "--artnet-port", "0", "--port", "0", "--stdin-control", "--no-browser"]
http = urllib.request.build_opener(urllib.request.ProxyHandler({}))


@contextlib.contextmanager
def session(*extra):
    with subprocess.Popen([*args, *extra], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as host:
        try:
            line = host.stdout.readline().strip()
            assert line.startswith("READY http://127.0.0.1:"), line
            url = line.split()[1]

            def query(endpoint, data=None):
                req = urllib.request.Request(url + "api/" + endpoint,
                                             json.dumps(data).encode() if data else None,
                                             {"X-TrigIT": "1", "Content-Type": "application/json"})
                with http.open(req, timeout=3) as res:
                    return json.load(res)

            yield query
            host.stdin.write("quit\n")
            host.stdin.flush()
            assert host.wait(timeout=4) == 0
        finally:
            if host.poll() is None:
                host.kill()


with tempfile.TemporaryDirectory() as name:
    folder = Path(name)
    original, returned = folder / "Show å 1.trigit", folder / "Edited Set.trigit"
    original.write_bytes(fixture.read_bytes())
    common = ["--return-set", str(returned)]
    with session(*common) as api:
        assert not api("access")["enabled"] and api("status")["source"] == "empty"
    assert not returned.exists()
    with session("--set", str(original), "--rehearsal", *common) as api:
        status = api("status")
        assert status["source"] == "file" and not status["armed"] and status["options"]["rehearsal"]
        doc = api("set")["document"]
        assert doc == json.loads(original.read_bytes())
        doc["set"]["name"] = "Edited ✓"
        assert api("command", {"op": "apply", "document": doc, "revision": status["revision"]})["ok"]
        assert api("status")["source"] == "dashboard"
    assert json.loads(returned.read_bytes()) == doc and original.read_bytes() == fixture.read_bytes()
    failed = subprocess.run([*args, *common], input=b"", capture_output=True, timeout=6)
    assert failed.returncode and not failed.stdout and json.loads(returned.read_bytes()) == doc
    eof = subprocess.run([*args, str(original)], input=b"", capture_output=True, timeout=6)
    assert not eof.returncode and eof.stdout.startswith(b"READY ")
    original.write_bytes(b"{}")
    failed = subprocess.run([*args, str(original)], input=b"", capture_output=True, timeout=6)
    assert failed.returncode and not failed.stdout
print("Passed standalone startup, rehearsal, return copy, EOF shutdown and invalid Set checks.")
