"""Observe TCP backend removal in a disposable lab. Never mutates Strato."""
import argparse
import asyncio
import json
import math
import signal
import time
from contextlib import suppress


async def echo(reader, writer, label):
    try:
        while await reader.readline():
            writer.write(label.encode() + b"\n")
            await writer.drain()
    except ConnectionError:
        pass
    finally:
        writer.close()


async def exchange(reader, writer, timeout):
    try:
        async with asyncio.timeout(timeout):
            writer.write(b"ping\n")
            await writer.drain()
            line = await reader.readline()
            if not line:
                return "eof", None
            if not line.endswith(b"\n"):
                return "truncated", None
            label = line[:-1]
            if not label.isalnum():
                return "invalid", None
            return "reply", label.decode("ascii")
    except ValueError:  # StreamReader line limit exceeded.
        return "invalid", None
    except ConnectionResetError:
        return "reset", None
    except TimeoutError:
        return "timeout", None
    except OSError as error:
        return type(error).__name__, None


async def probe(args, flow, end):
    # Each established flow keeps one socket. Never reconnect a failed one.
    while time.monotonic() < end:
        started = time.time()
        try:
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(args.host, args.port), args.timeout
            )
        except OSError as error:
            result = dict(flow=flow, start=started, at=time.time(), connect=type(error).__name__)
            print(json.dumps(result), flush=True)
            if flow != "new":
                return
        else:
            try:
                # Record every connection started in the sampling window,
                # even when the handshake finishes after it closes.
                while True:
                    sent = time.time()
                    event, backend = await exchange(reader, writer, args.timeout)
                    print(json.dumps(dict(flow=flow, start=started, sent=sent, at=time.time(),
                                          event=event, backend=backend)), flush=True)
                    if flow == "new" or event != "reply":
                        break
                    await asyncio.sleep(0.25)
                    if time.monotonic() >= end:
                        break
            finally:
                writer.close()
                with suppress(ConnectionError, TimeoutError):
                    await asyncio.wait_for(writer.wait_closed(), args.timeout)
            if flow != "new":
                return
        await asyncio.sleep(0.25)


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["serve", "probe"])
    parser.add_argument("host")
    parser.add_argument("port", type=int)
    parser.add_argument("--label")
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--timeout", type=float, default=8)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("port must be between 1 and 65535")
    if args.seconds <= 0 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("seconds and timeout must be positive and finite")
    if args.mode == "serve":
        if not args.label or not args.label.isascii() or not args.label.isalnum():
            parser.error("serve requires an ASCII alphanumeric --label")
        server = await asyncio.start_server(
            lambda r, w: echo(r, w, args.label), args.host, args.port
        )
        # In the Linux fixture SIGUSR1 models a graceful application shutdown.
        # Stop listening but leave accepted sockets alive until clients finish.
        stopped = asyncio.Event()
        loop = asyncio.get_running_loop()
        loop.add_signal_handler(signal.SIGUSR1, stopped.set)
        async with server:
            await stopped.wait()
            server.close()
            print("Listener closed", flush=True)
            # Python 3.11 wait_closed may return before accepted sockets finish.
            await asyncio.Event().wait()
    else:
        end = time.monotonic() + args.seconds
        await asyncio.gather(*(probe(args, flow, end) for flow in [*range(12), "new"]))


if __name__ == "__main__":
    asyncio.run(main())
