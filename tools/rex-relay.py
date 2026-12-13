#!/usr/bin/env python3
"""Dev-only relay: TCP 127.0.0.1:<port> -> the local Rex server's Unix socket.

URLSession cannot open Unix sockets, so trike-cli talks to the server through this relay
on the Mac. While it runs, any local process can fully control Rex through the port.
Stop it when you are done.

Usage: python3 tools/rex-relay.py [port]     (default 7297)
"""

import asyncio
import os
import sys

SOCK = os.path.expanduser("~/Library/Application Support/rex/server.sock")
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 7297


async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    finally:
        writer.close()


async def handle(client_reader, client_writer):
    try:
        server_reader, server_writer = await asyncio.open_unix_connection(SOCK)
    except OSError as e:
        print(f"cannot reach {SOCK}: {e}", file=sys.stderr, flush=True)
        client_writer.close()
        return
    await asyncio.gather(
        pipe(client_reader, server_writer),
        pipe(server_reader, client_writer),
        return_exceptions=True,
    )


async def main():
    server = await asyncio.start_server(handle, "127.0.0.1", PORT)
    print(f"relaying 127.0.0.1:{PORT} -> {SOCK}", file=sys.stderr, flush=True)
    async with server:
        await server.serve_forever()


asyncio.run(main())
