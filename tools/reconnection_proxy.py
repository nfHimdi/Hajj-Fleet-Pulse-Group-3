"""Group 3: local-only TCP relay for a controlled WebSocket outage.

The simulator and PostgreSQL keep running. Only the test client's relay
is interrupted. No data is fabricated or replayed by this tool.
"""
import asyncio
from contextlib import suppress
from datetime import datetime

HOST = '127.0.0.1'
LISTEN_PORT = 8765
SIM_PORT = 8080
BEFORE_OUTAGE = 15
OUTAGE_SECONDS = 25
AFTER_OUTAGE = 90


def log(message):
    print(f'{datetime.now():%H:%M:%S} PROXY {message}', flush=True)


async def pump(reader, writer):
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()


async def main():
    active = set()
    first = asyncio.Event()
    server = None

    async def relay(reader, writer):
        task = asyncio.current_task()
        active.add(task)
        upstream = None
        pumps = []
        try:
            source, upstream = await asyncio.open_connection(HOST, SIM_PORT)
            log('Client connected to simulator')
            first.set()
            pumps = [asyncio.create_task(pump(reader, upstream)),
                     asyncio.create_task(pump(source, writer))]
            await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
        except OSError as exc:
            log(f'Relay connection failed: {type(exc).__name__}')
        finally:
            for p in pumps:
                p.cancel()
            if pumps:
                await asyncio.gather(*pumps, return_exceptions=True)
            for w in (writer, upstream):
                if w is not None:
                    w.close()
                    with suppress(OSError, asyncio.TimeoutError):
                        await asyncio.wait_for(w.wait_closed(), timeout=2)
            active.discard(task)

    async def close_relay():
        if server is not None:
            server.close()
        tasks = list(active)
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        if server is not None:
            await server.wait_closed()

    try:
        server = await asyncio.start_server(relay, HOST, LISTEN_PORT)
        log(f'Ready: {HOST}:{LISTEN_PORT} -> {HOST}:{SIM_PORT}')
        log('Waiting for test client...')
        await first.wait()
        await asyncio.sleep(BEFORE_OUTAGE)
        log('OUTAGE START: closing relay and existing connections')
        await close_relay()
        await asyncio.sleep(OUTAGE_SECONDS)
        server = await asyncio.start_server(relay, HOST, LISTEN_PORT)
        log('OUTAGE END: relay listening again')
        await asyncio.sleep(AFTER_OUTAGE)
        log('Test relay finished')
    finally:
        await close_relay()


if __name__ == '__main__':
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        log('Stopped by user')
