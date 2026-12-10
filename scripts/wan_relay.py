#!/usr/bin/env python3
"""
wan_relay.py — one-way latency injector used as a stand-in for a cross-AZ /
cross-region replication link.

    standby --(primary_conninfo)--> wan_relay:15434 --> primary:15432

Every chunk of bytes is delivered after `--delay` seconds, per direction, in
order (single FIFO queue per direction). This is what makes the async case show
a realistic replica lag: with no delay on loopback the WAL sender is never
meaningfully behind, so "how many commits are lost" collapses to 0-3 rows and
teaches nothing.

Limitation: delay is applied per chunk, not per byte of bandwidth, so this
emulates latency, not a slow link (no bandwidth cap).
"""
import argparse
import asyncio
import time


async def pump(reader, queue, delay):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            await queue.put((time.monotonic() + delay, data))
    except (ConnectionResetError, BrokenPipeError, asyncio.IncompleteReadError):
        pass
    finally:
        await queue.put((time.monotonic() + delay, None))


async def drain(writer, queue, stats):
    while True:
        ts, data = await queue.get()
        wait = ts - time.monotonic()
        if wait > 0:
            await asyncio.sleep(wait)
        if data is None:
            break
        try:
            writer.write(data)
            await writer.drain()
            stats[0] += len(data)
        except (ConnectionResetError, BrokenPipeError):
            break
    try:
        writer.close()
    except Exception:  # noqa: BLE001
        pass


async def handle(creader, cwriter, host, port, delay):
    try:
        sreader, swriter = await asyncio.open_connection(host, port)
    except OSError:
        cwriter.close()
        return
    q_up, q_down = asyncio.Queue(), asyncio.Queue()
    stats = [0]
    await asyncio.gather(
        pump(creader, q_up, delay),
        drain(swriter, q_up, stats),
        pump(sreader, q_down, delay),
        drain(cwriter, q_down, stats),
    )


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--listen-host", default="127.0.0.1")
    ap.add_argument("--listen-port", type=int, default=15434)
    ap.add_argument("--target-host", default="127.0.0.1")
    ap.add_argument("--target-port", type=int, default=15432)
    ap.add_argument("--delay", type=float, default=0.02, help="one-way delay in seconds")
    args = ap.parse_args()

    server = await asyncio.start_server(
        lambda r, w: handle(r, w, args.target_host, args.target_port, args.delay),
        args.listen_host,
        args.listen_port,
    )
    print(f"relay {args.listen_host}:{args.listen_port} -> "
          f"{args.target_host}:{args.target_port} delay={args.delay}s", flush=True)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
