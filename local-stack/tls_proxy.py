#!/usr/bin/env python3
"""Terminates TLS in front of the Coordinator's plain HTTP API.

The backend only talks to a Coordinator over https://, so the local stack
puts this proxy on https://localhost:8444 with a certificate from its own
test CA. It copies bytes both ways, which covers API requests and the
WebSocket control channel at /control/ws.

Usage: tls_proxy.py --listen 127.0.0.1:8444 --upstream 127.0.0.1:8443 \
         --cert server.pem --key server.key
"""

import argparse
import asyncio
import ssl
import sys


def host_port(value):
    host, _, port = value.rpartition(":")
    return host, int(port)


async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except (ConnectionError, ssl.SSLError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def handle(client_reader, client_writer, upstream):
    try:
        up_reader, up_writer = await asyncio.open_connection(*upstream)
    except OSError as e:
        print(f"upstream {upstream[0]}:{upstream[1]} unreachable: {e}", flush=True)
        client_writer.close()
        return
    await asyncio.gather(pipe(client_reader, up_writer), pipe(up_reader, client_writer))


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen", required=True, type=host_port)
    parser.add_argument("--upstream", required=True, type=host_port)
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    args = parser.parse_args()

    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_2
    tls.load_cert_chain(args.cert, args.key)

    server = await asyncio.start_server(
        lambda r, w: handle(r, w, args.upstream), *args.listen, ssl=tls
    )
    print(f"listening on {args.listen[0]}:{args.listen[1]}", flush=True)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
