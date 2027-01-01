#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

"""Exercise real streams and the same command interface as the outage runners."""

import asyncio
import json
from pathlib import Path
import sys
import tempfile

SCRIPT = str(Path(__file__).with_name("tcp-relay.py"))


async def echo(reader, writer):
    while data := await reader.read(4096):
        writer.write(data)
        await writer.drain()
    writer.close()


async def test(directory, pressure=False):
    upstream = asyncio.Queue()
    received = bytearray()

    async def connected(reader, writer):
        upstream.put_nowait(writer)
        try:
            while data := await reader.read(4096):
                received.extend(data)
                writer.write(data)
                await writer.drain()
        except ConnectionError:
            pass
        finally:
            writer.close()

    server = await asyncio.start_server(connected, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    # Let the OS choose a spare loopback port for this test.
    reservation = await asyncio.start_server(echo, "127.0.0.1", 0)
    listen = reservation.sockets[0].getsockname()[1]
    reservation.close()
    await reservation.wait_closed()
    cli = (sys.executable, SCRIPT, "--control", f"{directory}/control")
    relay = await asyncio.create_subprocess_exec(
        *cli, "--zenoh", *(["--backpressure"] if pressure else []),
        "--listen", f"127.0.0.1:{listen}", "--target", f"127.0.0.1:{port}",
        stdout=asyncio.subprocess.PIPE)

    async def command(*args):
        task = await asyncio.create_subprocess_exec(*cli, *args, stdout=asyncio.subprocess.PIPE)
        out, _ = await task.communicate()
        assert task.returncode == 0, out
        return json.loads(out)

    async def connect():
        return await asyncio.open_connection("127.0.0.1", listen)

    try:
        assert json.loads(await relay.stdout.readline())["event"] == "ready"
        reader, writer = await connect()
        await upstream.get()
        packet = b"\x0d\x00AX107" + bytes(range(8))
        writer.write(packet[:1])
        await writer.drain()
        await asyncio.sleep(.02)
        writer.write(packet[1:] + packet)
        assert await reader.readexactly(2 * len(packet)) == packet * 2
        if pressure:
            before = await command("pressure")
            assert before["queued"] is None and before["receiveBuffer"] > 0
            writer.write(packet * 4)
            await writer.drain()
            assert (await command("status"))["mode"] == "pressure"
            after = await command("up")
            assert after["queued"] > 0 and after["forwarded"] == before["forwarded"]
            assert await reader.readexactly(4 * len(packet)) == packet * 4
            writer.close()
            await writer.wait_closed()
            return
        await command("blackhole")
        writer.write(packet)
        await writer.drain()
        await asyncio.sleep(.05)
        result = await command("up")
        assert result["droppedRequests"] == ["0001020304050607"]
        await command("impair", "--loss", "10", "--latency-ms", "1")
        writer.write(packet * 50)
        await writer.drain()
        for _ in range(10):
            status = await command("status")
            if status["delayed"] + status["discarded"] >= 51:
                break
        assert status["delayed"] > 0 and status["discarded"] > 1
        assert (await command("down"))["active"] == 0
        await reader.read()
        writer.close()
        denied, denied_writer = await connect()
        assert await denied.read() == b""
        denied_writer.close()
        assert (await command("up"))["refused"] == 1
        reader, writer = await connect()
        writer.write(packet)
        assert await reader.readexactly(len(packet)) == packet

        # A lease expiry closes the router side during a blackhole. Prove
        # the client sees no EOF and its later requests still get counted.
        router = await upstream.get()
        before = await command("blackhole")
        router.close()
        await router.wait_closed()
        for _ in range(10):
            if (await command("status"))["isolated"] > before["isolated"]:
                break
        else:
            raise AssertionError("relay never isolated the surviving client")
        writer.write(packet)
        await writer.drain()
        try:
            await asyncio.wait_for(reader.read(1), .15)
            raise AssertionError("router EOF or data reached client during blackhole")
        except asyncio.TimeoutError:
            pass
        result = await command("up")
        assert result["droppedRequests"] == ["0001020304050607"]
        assert await reader.read() == b""
        writer.close()

        reader, writer = await connect()
        await upstream.get()
        cut = asyncio.create_task(command("cut-refresh"))
        for _ in range(20):
            if (await command("status"))["cutArmed"]:
                break
        else:
            raise AssertionError("cut never armed")
        writer.write(packet)
        assert await reader.readexactly(len(packet)) == packet
        body = b"leaseMs-ownerEpoch-123"
        frame = len(body).to_bytes(2, "little") + body
        writer.write(frame)
        await writer.drain()
        result = await cut
        assert result["mode"] == "down" and result["active"] == 0
        assert result["cutBatchBytes"] == len(frame)
        assert result["cutPrefixBytes"] == frame.index(b"ownerEpoch") + 1
        assert await reader.read() == b""
        assert received.endswith(packet + frame[:result["cutPrefixBytes"]])
        writer.close()
    finally:
        if relay.returncode is None:
            relay.terminate()
        await relay.wait()
        server.close()
        await server.wait_closed()


async def silent(directory):
    """The two silent modes of the #231 bench: no answer to a handshake, no answer on a session."""
    upstream = asyncio.Queue()

    async def connected(reader, writer):
        upstream.put_nowait(writer)
        try:
            while data := await reader.read(4096):
                writer.write(data)
                await writer.drain()
        except ConnectionError:
            pass
        finally:
            writer.close()

    server = await asyncio.start_server(connected, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reservation = await asyncio.start_server(echo, "127.0.0.1", 0)
    listen = reservation.sockets[0].getsockname()[1]
    reservation.close()
    await reservation.wait_closed()
    cli = (sys.executable, SCRIPT, "--control", f"{directory}/control")
    relay = await asyncio.create_subprocess_exec(
        *cli, "--zenoh", "--trace", "--initial-mode", "silent-handshake",
        "--listen", f"127.0.0.1:{listen}", "--target", f"127.0.0.1:{port}",
        stdout=asyncio.subprocess.PIPE)
    lines = []

    async def read_trace():
        while line := await relay.stdout.readline():
            lines.append(line.decode())

    async def command(*args, fails=False):
        task = await asyncio.create_subprocess_exec(*cli, *args, stdout=asyncio.subprocess.PIPE)
        out, _ = await task.communicate()
        assert (task.returncode != 0) == fails, out
        return json.loads(out)

    async def quiet(reader):
        try:
            data = await asyncio.wait_for(reader.read(1), .15)
            raise AssertionError(f"the relay answered or closed a silenced stream: {data!r}")
        except asyncio.TimeoutError:
            pass

    async def until(check, name):
        for _ in range(40):
            status = await command("status")
            if check(status):
                return status
            await asyncio.sleep(.02)
        raise AssertionError(name)

    packet = b"\x0d\x00AX107" + bytes(range(8))
    try:
        # With --trace the ready event comes first as a trace row, then as the usual summary.
        assert json.loads(await relay.stdout.readline())["trace"] == "ready"
        assert json.loads(await relay.stdout.readline())["mode"] == "silent-handshake"
        tracing = asyncio.create_task(read_trace())
        # A session needs a live stream in up mode.
        assert "error" in await command("silent-session", fails=True)

        # Handshake: TCP is accepted, the router sees nothing and nobody answers.
        reader, writer = await asyncio.open_connection("127.0.0.1", listen)
        writer.write(packet)
        await writer.drain()
        await until(lambda s: s["discarded"] == 1, "no discarded handshake")
        await quiet(reader)
        assert upstream.empty()
        assert "error" in await command("silent-handshake", fails=True)
        # The device gives up by itself. That is the detection to measure.
        writer.close()
        await writer.wait_closed()
        status = await until(lambda s: s["deviceClosed"] == 1, "device close not counted")
        assert status["silentAccepted"] == 1 and status["opened"] == 0
        # Its retry is accepted and silenced too. The release closes that one.
        reader, writer = await asyncio.open_connection("127.0.0.1", listen)
        await until(lambda s: s["silentAccepted"] == 2, "no second accept")
        released = await command("up")
        assert released["released"] == 1 and released["deviceClosed"] == 1 and released["active"] == 0
        assert released["droppedRequests"] == ["0001020304050607"]
        assert await reader.read() == b""
        writer.close()
        assert upstream.empty()

        # Session: an established stream goes silent in both directions.
        reader, writer = await asyncio.open_connection("127.0.0.1", listen)
        router = await upstream.get()
        writer.write(packet)
        assert await reader.readexactly(len(packet)) == packet
        before = await command("silent-session")
        assert before["previous"] == "up" and before["active"] == 1
        writer.write(packet)
        await writer.drain()
        router.write(packet)
        await router.drain()
        await until(lambda s: s["discarded"] == before["discarded"] + 2, "directions not discarded")
        await quiet(reader)
        # The router gives up first. The device must not see that.
        router.close()
        await router.wait_closed()
        await until(lambda s: s["isolated"] > before["isolated"], "router close not isolated")
        await quiet(reader)
        # A retry during the silence reaches no router.
        retry_reader, retry = await asyncio.open_connection("127.0.0.1", listen)
        retry.write(packet)
        await retry.drain()
        await until(lambda s: s["silentAccepted"] == 3, "retry not silenced")
        await quiet(retry_reader)
        assert upstream.empty()
        released = await command("up")
        assert released["released"] == 3 and released["deviceClosed"] == 1 and released["active"] == 0
        assert await reader.read() == b"" and await retry_reader.read() == b""
        writer.close()
        retry.close()

        # Service returns for the next connection.
        reader, writer = await asyncio.open_connection("127.0.0.1", listen)
        await upstream.get()
        writer.write(packet)
        assert await reader.readexactly(len(packet)) == packet
        writer.close()
        await until(lambda s: s["active"] == 0, "stream not closed")
    finally:
        if relay.returncode is None:
            relay.terminate()
        await relay.wait()
        server.close()
        await server.wait_closed()
    await tracing
    text = "".join(lines)
    assert "AX107" not in text and "127.0.0.1" not in text and str(port) not in text
    rows = [json.loads(line) for line in lines]
    assert all(set(row) <= {"trace", "stream", "mode", "us", "size", "active", "forwarded", "discarded", "refused"}
               for row in rows)
    assert all(a["us"] <= b["us"] for a, b in zip(rows, rows[1:]))
    first = [row["trace"] for row in rows if row["stream"] == 1]
    assert first[:4] == ["accept", "device-prefix", "device-discard", "device-eof"], first
    assert next(row for row in rows if row["trace"] == "device-discard")["size"] == len(packet)
    session = [row["trace"] for row in rows if row["stream"] == 3]
    assert session.index("router-eof") < session.index("closed") and "device-eof" not in session
    assert {"device-discard", "router-discard", "router-prefix"} <= set(session)


with tempfile.TemporaryDirectory() as scratch:
    asyncio.run(asyncio.wait_for(test(scratch), 20))
with tempfile.TemporaryDirectory() as scratch:
    asyncio.run(asyncio.wait_for(silent(scratch), 30))
if sys.platform.startswith("linux"):
    with tempfile.TemporaryDirectory() as scratch:
        asyncio.run(asyncio.wait_for(test(scratch, pressure=True), 20))
print("TCP relay loopback tests passed")
