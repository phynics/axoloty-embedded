#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

"""Private bench TCP relay. Control it via a Unix socket in a private directory.

It is the one network fault adapter of the embedded checks. The modes are:

  up                forward both directions.
  down              close every stream and refuse new ones.
  blackhole         accept and discard. An upstream connection is still opened.
  silent-handshake  accept TCP, open no upstream connection, discard what the
                    device sends and never answer. Needs no live stream.
  silent-session    stop answering on the established stream and discard both
                    directions. A retry gets a silent handshake. Needs a live
                    stream in up mode.
  impair            discard a share of the batches and delay the rest.
  pressure          stop reading one device stream (--backpressure).
  cut-refresh       cut inside the next leased refresh batch (--zenoh).

Leaving a silent mode closes every stream that was silenced, because its
discarded batches cannot be replayed. A device that closes its own stream
during the silence counts in `deviceClosed`. Only that is detection by the
device: a stream that the release closed proves nothing.
"""

import argparse
import asyncio
import contextvars
import itertools
import json
import os
import random
import re
import socket
import time


SILENT = ("silent-handshake", "silent-session")
stream = contextvars.ContextVar("stream", default=0)


class Relay:
    def __init__(self, args):
        self.args = args
        self.cut = None
        self.connections = set()
        self.pressure_stream = None
        self.isolated = set()
        self.live = {}
        self.silenced = {}
        self.ended = set()
        self.streams = itertools.count(1)
        self.discards = []
        self.peers = set()
        self.rng = random.Random(args.seed)
        self.log = open(args.log, "a", encoding="utf8") if args.log else None
        self.state = dict(mode=args.initial_mode, loss=0, latencyMs=0, seed=args.seed, zenoh=args.zenoh,
                          opened=0, refused=0, closed=0, isolated=0, forwarded=0, discarded=0, delayed=0,
                          silentAccepted=0, deviceClosed=0, released=0)
        if args.backpressure:
            self.state["backpressure"] = True

    def pressure(self, mode):
        # Stop the asyncio transport itself. Stopping just forward() lets
        # StreamReader keep draining the kernel socket into its own buffer.
        if mode == "pressure":
            if not self.args.backpressure or self.state["mode"] != "up" or len(self.connections) != 1:
                raise ValueError("pressure requires one live --backpressure connection in up mode")
            stream = self.pressure_stream
            if stream is None or not stream.transport.is_reading():
                raise ValueError("device stream not ready")
            sock = stream.get_extra_info("socket")
            self.state.update(receiveBuffer=sock.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF), queued=None)
            stream.transport.pause_reading()
        elif self.state["mode"] == "pressure":
            if mode != "up":
                raise ValueError("restore the paused stream first")
            stream = self.pressure_stream
            if stream is not None:
                import array
                import fcntl
                import termios

                try:
                    queued = array.array("i", [0])
                    fcntl.ioctl(stream.get_extra_info("socket"), termios.FIONREAD, queued)
                    self.state["queued"] = queued[0]
                except OSError:
                    # Keep queued unknown. The validator will fail the observation.
                    self.state["queued"] = None
                finally:
                    stream.transport.resume_reading()

    def silent(self):
        return self.state["mode"] == "blackhole" or self.state["mode"] in SILENT

    def trace(self, event, **fields):
        # Timing and counts only. Never a peer, a socket name or payload bytes.
        if self.args.trace:
            print(json.dumps(dict(trace=event, stream=stream.get(), mode=self.state["mode"],
                                  us=time.monotonic_ns() // 1000, **fields)), flush=True)

    def snapshot(self, event):
        result = dict(self.state, event=event, active=len(self.connections), cutArmed=self.cut is not None,
                      monotonicMs=time.monotonic_ns() // 1000000)
        if self.log:
            print(json.dumps(result), file=self.log, flush=True)
        self.trace(event, active=result["active"], forwarded=result["forwarded"],
                   discarded=result["discarded"], refused=result["refused"])
        return result

    async def control(self, reader, writer):
        try:
            request = json.loads(await asyncio.wait_for(reader.readline(), 3))
            mode = request["mode"]
            if mode == "cut-refresh":
                if not self.args.zenoh or self.state["mode"] != "up" or len(self.connections) != 1 or self.cut:
                    raise ValueError("a refresh cut requires one active Zenoh stream in up mode")
                self.cut = asyncio.get_running_loop().create_future()
                self.snapshot("armed")
                try:
                    await asyncio.wait_for(self.cut, 12)
                except asyncio.TimeoutError:
                    raise ValueError("no leased refresh observed") from None
                finally:
                    self.cut = None
                mode = "down"
            elif self.cut and mode != "status":
                raise ValueError("refresh cut pending")
            if mode not in ("up", "down", "blackhole", "impair", "status", "pressure") + SILENT:
                raise ValueError("invalid control")
            previous = self.state["mode"]
            if mode == "silent-handshake" and self.connections:
                raise ValueError("silent-handshake requires no live stream, use down first")
            if mode == "silent-session" and (previous != "up" or not self.connections):
                raise ValueError("silent-session requires a live stream in up mode")
            if mode != "status":
                loss = request["loss"] if mode == "impair" else 0
                delay = request["latencyMs"] if mode == "impair" else 0
                if not (0 <= loss <= 100 and 0 <= delay <= 60000):
                    raise ValueError("invalid impairment")
                if loss and not self.args.zenoh:
                    raise ValueError("random loss needs --zenoh batch framing")
                if mode in ("impair", "blackhole") + SILENT:
                    self.discards.clear()
                    self.rng.seed(self.args.seed)
                self.pressure(mode)
                self.state.update(mode=mode, loss=loss, latencyMs=delay)
                if mode == "silent-session":
                    self.silenced.update(self.live)
                if mode != "blackhole" and mode not in SILENT:
                    # Release any half-open connections before acknowledging
                    # restoration. A healthy pair stays connected across "up".
                    # A silenced stream lost batches and cannot continue.
                    closing = list(self.connections if mode == "down" else self.isolated | set(self.silenced))
                    # A stream whose device side already ended was not released by this command.
                    self.state["released"] += sum(1 for number in self.silenced.values() if number not in self.ended)
                    self.silenced.clear()
                    for task in closing:
                        task.cancel()
                    await asyncio.gather(*closing, return_exceptions=True)
            response = self.snapshot(mode)
            response.update(previous=previous, peers=sorted(self.peers))
            if mode == "up":
                response["droppedRequests"] = self.discards
                self.discards = []
        except (KeyError, ValueError, TypeError, asyncio.TimeoutError) as error:
            response = {"error": str(error)}
        writer.write(json.dumps(response).encode() + b"\n")
        writer.close()

    def discard(self, data, from_device):
        self.state["discarded"] += 1
        self.trace("device-discard" if from_device else "router-discard", size=len(data))
        if from_device and self.args.zenoh:
            # Only the sweep's nonce and sequence are retained. A full window
            # holds fewer than 4,000 requests at the device's maximum rate.
            for match in re.finditer(rb"AX107(.{8})", data, re.DOTALL):
                if len(self.discards) < 8192:
                    self.discards.append(match[1].hex())
                else:
                    self.state["overflow"] = True

    async def receive(self, reader, from_device, first):
        # Report the first bytes and the end of each side of each stream. The
        # device side ending during a silence is the device's own detection.
        side = "device" if from_device else "router"
        try:
            if self.args.zenoh:
                # Zenoh's TCP transport prefixes each batch with a little-endian u16.
                prefix = await reader.readexactly(2)
                if first:
                    self.trace(side + "-prefix")
                return prefix + await reader.readexactly(int.from_bytes(prefix, "little"))
            data = await reader.read(16384)
            if data:
                if first:
                    self.trace(side + "-prefix")
                return data
            ended = side + "-eof"
        except asyncio.IncompleteReadError:
            ended = side + "-eof"
        except OSError:
            ended = side + "-read-error"
        self.trace(ended)
        if from_device:
            self.ended.add(stream.get())
            if self.state["mode"] in SILENT:
                self.state["deviceClosed"] += 1
        return None

    async def forward(self, reader, writer, from_device):
        first = True
        while True:
            data = await self.receive(reader, from_device, first)
            first = False
            if data is None:
                return
            if self.silent() or self.rng.random() * 100 < self.state["loss"]:
                self.discard(data, from_device)
                continue
            if self.state["latencyMs"]:
                await asyncio.sleep(self.state["latencyMs"] / 1000)
                self.state["delayed"] += 1
                if self.silent():
                    self.discard(data, from_device)
                    continue
            if writer is None:  # no upstream: a refused blackhole connect or a silent handshake
                return
            # The two-board fixture publishes one unfragmented leased IoSource.
            # Cut inside its envelope, after forwarding the original length.
            if (from_device and self.cut and not self.cut.done()
                    and b"leaseMs" in data and b"ownerEpoch" in data):
                sent = data.index(b"ownerEpoch") + 1
                writer.write(data[:sent])
                await writer.drain()
                self.state.update(cutBatchBytes=len(data), cutPrefixBytes=sent)
                self.discard(data, from_device)
                self.snapshot("cut-refresh")
                self.cut.set_result(None)
                return
            writer.write(data)
            await writer.drain()
            self.state["forwarded"] += 1

    async def isolate(self, pending):
        # EOF on one side (e.g. a router lease expiry) must not signal
        # disconnect on the other. Its pump keeps draining and discarding
        # until that side also closes or a control command releases it.
        self.isolated.add(asyncio.current_task())
        self.state["isolated"] += 1
        await asyncio.wait(pending)

    async def connect(self, client, downstream):
        if (self.state["mode"] in ("down", "pressure") or len(self.connections) >= 32
                or (self.args.backpressure and self.connections)):
            downstream.close()
            self.state["refused"] += 1
            return
        self.connections.add(asyncio.current_task())
        stream.set(next(self.streams))
        self.live[asyncio.current_task()] = stream.get()
        self.trace("accept")
        upstream = None
        tasks = []
        try:
            if self.state["mode"] in SILENT:
                # The router never sees this attempt, so nothing can answer it.
                self.state["silentAccepted"] += 1
                self.silenced[asyncio.current_task()] = stream.get()
                tasks = [asyncio.create_task(self.forward(client, None, True))]
                await self.isolate(tasks)
                return
            server, upstream = await asyncio.wait_for(asyncio.open_connection(*self.args.target), 5)
            if self.args.backpressure:
                self.pressure_stream = downstream
            self.state["opened"] += 1
            host, port = upstream.get_extra_info("sockname")[:2]
            if len(self.peers) < 1024:
                self.peers.add(f"{host}:{port}")
            self.snapshot("connected")
            tasks = [asyncio.create_task(self.forward(client, upstream, True)),
                     asyncio.create_task(self.forward(server, downstream, False))]
            _, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            # A router that gives up on a silenced stream must not close the
            # device side for it, and the router must not learn that the
            # device closed.
            if pending and self.silent():
                await self.isolate(pending)
        except (OSError, asyncio.TimeoutError):
            self.snapshot("connect-failed")
            if self.state["mode"] == "blackhole":
                tasks = [asyncio.create_task(self.forward(client, None, True))]
                await self.isolate(tasks)
        finally:
            self.isolated.discard(asyncio.current_task())
            self.silenced.pop(asyncio.current_task(), None)
            self.ended.discard(self.live.pop(asyncio.current_task(), None))
            if self.pressure_stream is downstream:
                self.pressure_stream = None
            downstream.close()
            if upstream:
                upstream.close()
                self.state["closed"] += 1
            for task in tasks:
                task.cancel()
            self.connections.discard(asyncio.current_task())
            await asyncio.gather(*tasks, return_exceptions=True)
            self.snapshot("closed")


async def serve(args):
    if os.path.lexists(args.control):
        raise SystemExit("control path exists, choose a fresh path")
    relay = Relay(args)
    server = await asyncio.start_server(relay.connect, *args.listen, start_serving=False)
    if args.backpressure:
        # Set this before the handshake so accepted sockets inherit the
        # small window. Linux reports the actual buffer (often 2304 B).
        for listener in server.sockets:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024)
    await server.start_serving()
    # Bind ourselves. start_unix_server(path=...) can unlink a live socket.
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.bind(args.control)
        os.chmod(args.control, 0o600)
        try:
            control = await asyncio.start_unix_server(relay.control, sock=sock)
            async with server, control:
                print(json.dumps(relay.snapshot("ready")), flush=True)
                await server.serve_forever()
        finally:
            os.unlink(args.control)


def address(value):
    host, port = value.rsplit(":", 1)
    if host in ("", "0.0.0.0", "::") or not 1 <= int(port) <= 65535:
        raise ValueError("name a specific interface address and port")
    return host, int(port)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--listen", type=address)
    parser.add_argument("--target", type=address)
    parser.add_argument("--control", required=True)
    parser.add_argument("--log")
    parser.add_argument("--seed", type=int, default=107)
    parser.add_argument("--zenoh", action="store_true", help="frame and impair whole Zenoh batches")
    parser.add_argument("--backpressure", action="store_true", help="single-device Linux TCP pressure diagnostic")
    parser.add_argument("--loss", type=float, default=0, help="percent of batches to discard")
    parser.add_argument("--latency-ms", type=int, default=0)
    parser.add_argument("--initial-mode", default="up", choices=["up", "down", "silent-handshake"],
                        help="the mode before the first control command")
    parser.add_argument("--trace", action="store_true",
                        help="print one JSON line per stream event: times and counts, no peers or payloads")
    parser.add_argument("mode", nargs="?", choices=["cut-refresh", "status", "up", "down", "blackhole", "impair",
                                                    "pressure", "silent-handshake", "silent-session"])
    args = parser.parse_args()
    if args.backpressure and (not args.zenoh or os.uname().sysname != "Linux"):
        parser.error("--backpressure requires --zenoh on Linux")
    if args.mode:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(15 if args.mode == "cut-refresh" else 5)
            client.connect(args.control)
            request = dict(mode=args.mode, loss=args.loss, latencyMs=args.latency_ms)
            client.sendall(json.dumps(request).encode() + b"\n")
            reply = json.loads(client.makefile().readline())
            print(json.dumps(reply))
            if "error" in reply:
                raise SystemExit(1)
    elif args.listen and args.target:
        os.umask(0o077)
        asyncio.run(serve(args))
    else:
        parser.error("specify --listen and --target, or a control command")


if __name__ == "__main__":
    main()
