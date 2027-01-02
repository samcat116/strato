"""Observe TCP backend removal in a disposable lab. Never mutates Strato."""
import argparse
import asyncio
import json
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
            return "reply", line.rstrip(b"\n").decode()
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
            print(json.dumps(dict(flow=flow, start=started, connect=type(error).__name__)), flush=True)
            if flow != "new":
                return
        else:
            try:
                while time.monotonic() < end:
                    sent = time.time()
                    event, backend = await exchange(reader, writer, args.timeout)
                    print(json.dumps(dict(flow=flow, start=started, sent=sent, at=time.time(),
                                          event=event, backend=backend)), flush=True)
                    if flow == "new" or event != "reply":
                        break
                    await asyncio.sleep(0.25)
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
    if args.mode == "serve":
        if not args.label or not args.label.isalnum():
            parser.error("serve requires an alphanumeric --label")
        server = await asyncio.start_server(
            lambda r, w: echo(r, w, args.label), args.host, args.port
        )
        async with server:
            await server.serve_forever()
    else:
        end = time.monotonic() + args.seconds
        await asyncio.gather(*(probe(args, flow, end) for flow in [*range(12), "new"]))


if __name__ == "__main__":
    asyncio.run(main())
