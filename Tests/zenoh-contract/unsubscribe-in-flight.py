#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Run unsubscribe-in-flight with a slow path from the backend to the router.

Usage: unsubscribe-in-flight.py ROUTER-PORT PROGRAM

The backend connects through a relay that holds what it sends for 50 ms. The
router's frames and the test publisher are not delayed. The relay also counts
connections: a second one means that zenoh-pico dropped the session.
"""

import asyncio
import os
import sys

DELAY = 0.05
TIMEOUT = 60


async def relay(reader, writer, delay):
    loop = asyncio.get_running_loop()
    queue = asyncio.Queue()

    async def receive():
        try:
            while data := await reader.read(65536):
                queue.put_nowait((loop.time() + delay, data))
        finally:
            queue.put_nowait(None)

    receiver = asyncio.create_task(receive())
    while item := await queue.get():
        await asyncio.sleep(item[0] - loop.time())
        writer.write(item[1])
        await writer.drain()
    writer.close()
    await receiver


async def main() -> int:
    port, program = int(sys.argv[1]), sys.argv[2]
    connections = 0

    async def accept(reader, writer):
        nonlocal connections
        connections += 1
        router_reader, router_writer = await asyncio.open_connection("127.0.0.1", port)
        await asyncio.gather(relay(reader, router_writer, DELAY), relay(router_reader, writer, 0),
                             return_exceptions=True)

    server = await asyncio.start_server(accept, "127.0.0.1", 0)
    slow = f"tcp/127.0.0.1:{server.sockets[0].getsockname()[1]}"
    process = await asyncio.create_subprocess_exec(
        program, f"tcp/127.0.0.1:{port}", env={**os.environ, "AXOLOTY_ZENOH_CONTRACT_ROUTER": slow})
    try:
        status = await asyncio.wait_for(process.wait(), TIMEOUT)
    except asyncio.TimeoutError:
        process.kill()
        print(f"unsubscribe with frames in flight: no result in {TIMEOUT} s", file=sys.stderr)
        return 1
    if status != 0 or connections != 1:
        print(f"unsubscribe with frames in flight: exit {status}, {connections} connections, expected 0 and 1",
              file=sys.stderr)
        return 1
    print("unsubscribe with frames in flight: no frame lost, one connection")
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
