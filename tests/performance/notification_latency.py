# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
"""Run the isolated staging rehearsal with delayed PostgreSQL requests."""

import asyncio
import os
from pathlib import Path


async def copy(
    source: asyncio.StreamReader, destination: asyncio.StreamWriter, delay: bool
) -> None:
    try:
        while packet := await source.read(65536):
            if delay:
                await asyncio.sleep(0.001)
            destination.write(packet)
            await destination.drain()
    except ConnectionError:
        pass
    finally:
        destination.close()


async def relay(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    source, destination = await asyncio.open_connection("127.0.0.1", 55433)
    await asyncio.gather(copy(reader, destination, True), copy(source, writer, False))


async def main() -> int:
    async with await asyncio.start_server(relay, "127.0.0.1", 0) as listener:
        port = listener.sockets[0].getsockname()[1]
        child = await asyncio.create_subprocess_exec(
            "mix",
            "run",
            "--no-start",
            "profiles/notification_routed.exs",
            "--windows",
            "matched",
            "latency",
            "on",
            cwd=Path(__file__).resolve().parents[2] / "controller",
            env={
                **os.environ,
                "MIX_ENV": "test",
                "PGPORT": str(port),
                "PGHOST": "127.0.0.1",
            },
        )
        return await child.wait()


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
