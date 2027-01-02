"""Exercise the lab probe against disposable loopback TCP sockets on Linux."""
import asyncio
import io
import json
import signal
import socket
import sys
from pathlib import Path
import struct
import unittest

from contextlib import redirect_stdout
from types import SimpleNamespace
from unittest.mock import patch

from lb_tcp import echo, exchange, probe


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
            elif mode == "invalid":
                writer.write(b"\xff\n")
            elif mode == "truncated":
                writer.write(b"A")
            elif mode == "timeout":
                await reader.read()
            writer.close()

        for mode in ("reset", "timeout", "eof", "invalid", "truncated", "reply"):
            handler = backend if mode != "reply" else lambda r, w: echo(r, w, "A")
            async with await asyncio.start_server(handler, "127.0.0.1", 0) as server:
                reader, writer = await asyncio.open_connection(*server.sockets[0].getsockname())
                try:
                    self.assertEqual(await exchange(reader, writer, 1), ("reply", "A"))
                    result = await exchange(reader, writer, 0.1 if mode == "timeout" else 1)
                    self.assertEqual(result, (mode, "A" if mode == "reply" else None))
                finally:
                    writer.close()

    async def test_late_handshake_still_records_the_result(self):
        async with await asyncio.start_server(
            lambda r, w: echo(r, w, "A"), "127.0.0.1", 0
        ) as server:
            host, port = server.sockets[0].getsockname()
            args = SimpleNamespace(host=host, port=port, timeout=1)
            output = io.StringIO()
            with patch("lb_tcp.time") as clock, redirect_stdout(output):
                clock.monotonic.side_effect = [0, 2]
                clock.time.side_effect = [10, 12, 13]
                await probe(args, "new", end=1)
            self.assertEqual(json.loads(output.getvalue()), dict(
                flow="new", start=10, sent=12, at=13, event="reply", backend="A"
            ))

    async def test_quiesce_listener(self):
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        process = await asyncio.create_subprocess_exec(
            sys.executable, str(Path(__file__).with_name("lb_tcp.py")), "serve",
            "127.0.0.1", str(port), "--label", "A", stdout=asyncio.subprocess.PIPE,
        )
        try:
            async with asyncio.timeout(5):
                while True:
                    try:
                        reader, writer = await asyncio.open_connection("127.0.0.1", port)
                        break
                    except ConnectionRefusedError:
                        await asyncio.sleep(0.02)
                try:
                    self.assertEqual(await exchange(reader, writer, 1), ("reply", "A"))
                    process.send_signal(signal.SIGUSR1)
                    self.assertEqual(await process.stdout.readline(), b"Listener closed\n")
                    with self.assertRaises(ConnectionRefusedError):
                        await asyncio.open_connection("127.0.0.1", port)
                    self.assertEqual(await exchange(reader, writer, 1), ("reply", "A"))
                finally:
                    writer.close()
                    await writer.wait_closed()
        finally:
            if process.returncode is None:
                process.terminate()
            await process.wait()
