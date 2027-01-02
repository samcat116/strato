"""Exercise the lab probe against disposable loopback TCP sockets on Linux."""
import asyncio
import socket
import struct
import unittest

from lb_tcp import echo, exchange


class TCPTests(unittest.IsolatedAsyncioTestCase):
    async def test_outcomes(self):
        async def backend(reader, writer):
            # Select a behavior only after the initial ping reaches the peer.
            await reader.readline()
            writer.write(b"A\n")
            await writer.drain()
            await reader.readline()
            if mode == "reset":
                writer.get_extra_info("socket").setsockopt(
                    socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)
                )
            elif mode == "timeout":
                await reader.read()
            writer.close()

        for mode in ("reset", "timeout", "eof", "reply"):
            handler = backend if mode != "reply" else lambda r, w: echo(r, w, "A")
            async with await asyncio.start_server(handler, "127.0.0.1", 0) as server:
                reader, writer = await asyncio.open_connection(*server.sockets[0].getsockname())
                try:
                    self.assertEqual(await exchange(reader, writer, 1), ("reply", "A"))
                    result = await exchange(reader, writer, 0.1 if mode == "timeout" else 1)
                    self.assertEqual(result, (mode, "A" if mode == "reply" else None))
                finally:
                    writer.close()
