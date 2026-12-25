#!/usr/bin/env python3
"""Host agent: python3 agent.py <relay-host> <device-id> <relay-port> <secret-file>"""
import asyncio, os, secrets, sys

RELAY, DEVICE = sys.argv[1], sys.argv[2]
RPORT, SECRET_FILE = int(sys.argv[3]), sys.argv[4]
if not os.path.exists(SECRET_FILE):
    with os.fdopen(os.open(SECRET_FILE, os.O_WRONLY | os.O_CREAT, 0o600), "w") as f:
        f.write(secrets.token_hex(24))
SECRET = open(SECRET_FILE).read().strip()
tasks = set()

async def pipe(r, w):
    try:
        while data := await r.read(65536):
            w.write(data)
            await w.drain()
    except OSError:
        pass
    finally:
        w.close()

async def serve(cid, port):
    if port not in ("9997", "8080", "9999"):
        return
    try:
        lr, lw = await asyncio.open_connection("127.0.0.1", int(port))
        rr, rw = await asyncio.open_connection(RELAY, RPORT)
    except OSError as e:
        print("Connection failed:", e)
        return
    rw.write(f"DATA {cid}\n".encode())
    await asyncio.gather(pipe(rr, lw), pipe(lr, rw))

async def main():
    while True:
        try:
            r, w = await asyncio.open_connection(RELAY, RPORT)
            w.write(f"HOST {DEVICE} {SECRET}\n".encode())
            print("Registering with relay as", DEVICE)
            while line := await asyncio.wait_for(r.readline(), 90):
                parts = line.decode().split()
                if parts[0] == "OPEN":
                    t = asyncio.create_task(serve(parts[1], parts[2]))
                    tasks.add(t)
                    t.add_done_callback(tasks.discard)
            w.close()
            print("Relay closed the connection")
        except (OSError, asyncio.TimeoutError) as e:
            print("Relay unreachable:", e)
        await asyncio.sleep(3)

asyncio.run(main())
