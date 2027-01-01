# Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.
"""Run each synchronous publish experiment through a fresh pressure relay."""
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

relay = Path(__file__).resolve().parents[1] / "embedded/tcp-relay.py"


def command(path, mode):
    with socket.socket(socket.AF_UNIX) as control:
        control.settimeout(3)
        control.connect(path)
        control.sendall(json.dumps({"mode": mode}).encode() + b"\n")
        state = json.loads(control.makefile().readline())
        assert state["mode"] == mode, state
        return state


def run(path, mode):
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        address = f"127.0.0.1:{reservation.getsockname()[1]}"
    proxy = subprocess.Popen([sys.executable, relay, "--control", path, "--zenoh", "--backpressure",
                              "--listen", address, "--target", f"127.0.0.1:{sys.argv[1]}"], stdout=subprocess.PIPE)
    try:
        assert json.loads(proxy.stdout.readline())["event"] == "ready"
        binary = sys.argv[2] if mode == "control" else sys.argv[3]
        with subprocess.Popen([binary, "tcp/" + address, mode], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as client:
            assert client.stdout.readline().strip() == "ready"
            before = command(path, "pressure")
            client.stdin.write("p")
            client.stdin.flush()
            # Also resume promptly after a failure to observe the stream
            # before the executor attempts its next keep-alive.
            if mode == "early-resume":
                print(client.stdout.readline().strip(), flush=True)
            else:
                time.sleep(9)
            after = command(path, "up")
            client.stdin.write("u")
            output, _ = client.communicate(timeout=18)
            print(f"pause_ms={after['monotonicMs'] - before['monotonicMs']} "
                  f"rcvbuf={before['receiveBuffer']} queued={after['queued']} refused={after['refused']}", output, flush=True)
            assert client.returncode == 0 and after["queued"] and after["queued"] > 0
            assert after["opened"] == 1 and not after["closed"]
    finally:
        proxy.terminate()
        proxy.wait(timeout=5)


for case in ("control", "timeout", "early-resume"):
    with tempfile.TemporaryDirectory() as directory:
        run(directory + "/relay", case)
