#!/usr/bin/env python3
"""Checks the ICE servers the Coordinator hands out, for setup W.

Reads the JSON of GET /me/sites/{be_id}/ice-servers and, for every URL in
it, does what a WebRTC client does: a STUN Binding for stun: URLs, and an
authenticated TURN Allocate with the Coordinator's credentials for turn:
(UDP or TCP) and turns: URLs (TLS with SNI, checked against the stack's CA).
The STUN message code comes from reeframe-relay's test/turns_probe.py.

Exit code 0 means every URL worked and every relayed address is
--expect-relay-ip.

Usage: turn_probe.py --relay-dir ../ReeframeRelay --cafile tls/ca.pem \
         --expect-relay-ip 127.0.0.1 ice-servers.json
"""

import argparse
import hashlib
import json
import os
import socket
import ssl
import struct
import sys
from urllib.parse import parse_qs


def load_probe(relay_dir):
    # Import only: leave no __pycache__ in the relay checkout.
    sys.dont_write_bytecode = True
    sys.path.insert(0, os.path.join(os.path.abspath(relay_dir), "test"))
    import turns_probe  # noqa: E402

    return turns_probe


def parse_url(url):
    """turn:host:port?transport=udp -> (scheme, host, port, transport)."""
    scheme, _, rest = url.partition(":")
    rest, _, query = rest.partition("?")
    host, _, port = rest.rpartition(":")
    scheme = scheme.lower()
    default_transport = "tcp" if scheme in ("turns", "stuns") else "udp"
    transport = parse_qs(query).get("transport", [default_transport])[0].lower()
    return scheme, host.strip("[]"), int(port), transport


class UdpConn:
    def __init__(self, host, port):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.settimeout(3)
        self.addr = (socket.gethostbyname(host), port)

    def transact(self, tp, request):
        for _ in range(3):
            self.sock.sendto(request, self.addr)
            try:
                data, _ = self.sock.recvfrom(4096)
            except socket.timeout:
                continue
            return parse(tp, data, request)
        raise TimeoutError("no answer over UDP")

    def close(self):
        self.sock.close()


class StreamConn:
    def __init__(self, host, port, tls_context=None):
        raw = socket.create_connection((host, port), timeout=5)
        self.sock = tls_context.wrap_socket(raw, server_hostname=host) if tls_context else raw

    def transact(self, tp, request):
        return tp.transact(self.sock, request)

    def close(self):
        self.sock.close()


def parse(tp, data, request):
    msg_type, length, _ = struct.unpack("!HHI", data[:8])
    if data[8:20] != request[8:20]:
        raise ValueError("transaction ID mismatch")
    body = data[20 : 20 + length]
    attrs, offset = {}, 0
    while offset < len(body):
        attr_type, attr_len = struct.unpack_from("!HH", body, offset)
        attrs[attr_type] = body[offset + 4 : offset + 4 + attr_len]
        offset += 4 + attr_len + (-attr_len % 4)
    return msg_type, attrs


def stun_binding(tp, conn):
    msg_type, attrs = conn.transact(tp, tp.message(tp.BINDING_REQUEST, b"", os.urandom(12)))
    if msg_type != tp.BINDING_SUCCESS:
        raise RuntimeError(f"Binding failed: type 0x{msg_type:04x}")
    return tp.xor_address(attrs[tp.ATTR_XOR_MAPPED_ADDRESS])


def turn_allocate(tp, conn, username, password):
    requested = tp.attr(tp.ATTR_REQUESTED_TRANSPORT, bytes([tp.TRANSPORT_UDP, 0, 0, 0]))
    msg_type, attrs = conn.transact(tp, tp.message(tp.ALLOCATE_REQUEST, requested, os.urandom(12)))
    if msg_type != tp.ALLOCATE_ERROR or tp.ATTR_NONCE not in attrs:
        raise RuntimeError(f"expected a 401 challenge, got type 0x{msg_type:04x}")
    realm, nonce = attrs[tp.ATTR_REALM], attrs[tp.ATTR_NONCE]
    key = hashlib.md5(f"{username}:{realm.decode()}:{password}".encode()).digest()
    auth = (
        requested
        + tp.attr(tp.ATTR_USERNAME, username.encode())
        + tp.attr(tp.ATTR_REALM, realm)
        + tp.attr(tp.ATTR_NONCE, nonce)
    )
    msg_type, attrs = conn.transact(tp, tp.with_integrity(tp.ALLOCATE_REQUEST, auth, os.urandom(12), key))
    if msg_type != tp.ALLOCATE_SUCCESS:
        raise RuntimeError(f"Allocate failed: error {tp.error_code(attrs)}")
    return tp.xor_address(attrs[tp.ATTR_XOR_RELAYED_ADDRESS])


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--relay-dir", required=True)
    parser.add_argument("--cafile", required=True)
    parser.add_argument("--expect-relay-ip", required=True)
    parser.add_argument("ice_servers", help="JSON file from GET /me/sites/{be_id}/ice-servers")
    args = parser.parse_args()
    tp = load_probe(args.relay_dir)
    with open(args.ice_servers) as f:
        servers = json.load(f)["ice_servers"]
    tls_context = ssl.create_default_context(cafile=args.cafile)
    tls_context.minimum_version = ssl.TLSVersion.TLSv1_3
    # The stack's CA predates setup W and has no key usage extension, which
    # Python 3.13's strict mode wants. The chain and the name are still checked.
    tls_context.verify_flags &= ~getattr(ssl, "VERIFY_X509_STRICT", 0)

    failed = checked = 0
    for server in servers:
        urls = server["urls"] if isinstance(server["urls"], list) else [server["urls"]]
        for url in urls:
            checked += 1
            scheme, host, port, transport = parse_url(url)
            try:
                if transport == "udp":
                    conn = UdpConn(host, port)
                else:
                    conn = StreamConn(host, port, tls_context if scheme.endswith("s") else None)
                try:
                    if scheme.startswith("stun"):
                        ip, p = stun_binding(tp, conn)
                        print(f"ok    {url}: mapped address {ip}:{p}")
                    else:
                        ip, p = turn_allocate(tp, conn, server["username"], server["credential"])
                        if ip != args.expect_relay_ip:
                            raise RuntimeError(f"relayed address {ip}, expected {args.expect_relay_ip}")
                        print(f"ok    {url}: relayed address {ip}:{p}")
                finally:
                    conn.close()
            except Exception as e:  # noqa: BLE001
                failed += 1
                print(f"FAIL  {url}: {e}")
    if not checked:
        print("FAIL  the answer lists no ICE servers")
        return 1
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
