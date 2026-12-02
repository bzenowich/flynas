#!/usr/bin/env python3
"""h3bench.py: HTTP/3 throughput client for the storage-design §6 spike
(needs aioquic: python3 -m venv V && V/bin/pip install aioquic).

  h3bench.py get  HOST PORT PATH [N]        download N times, print MB/s
  h3bench.py put  HOST PORT PATH MBYTES [N] upload MBYTES (random bytes) N times

N requests run one after another on one QUIC connection (Drive's shape:
many 4 MB chunk PUTs or 8 MB tus PATCHes, not one huge body).

Prints one line: "<op> <bytes> <seconds> <MB/s>". Certificates are not
verified (the NAS is self-signed).
"""
import asyncio, os, ssl, sys, time
from aioquic.asyncio.client import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration


class Client(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.h3 = H3Connection(self._quic)
        self.waiters = {}
        self.got = {}
        self.status = {}

    def quic_event_received(self, ev):
        for e in self.h3.handle_event(ev):
            if isinstance(e, HeadersReceived):
                for k, v in e.headers:
                    if k == b":status":
                        self.status[e.stream_id] = int(v)
            elif isinstance(e, DataReceived):
                self.got[e.stream_id] = self.got.get(e.stream_id, 0) + len(e.data)
            if getattr(e, "stream_ended", False) and e.stream_id in self.waiters:
                self.waiters.pop(e.stream_id).set_result(True)

    async def request(self, method, host, path, body_len=0):
        sid = self._quic.get_next_available_stream_id()
        hdr = [(b":method", method.encode()), (b":scheme", b"https"), (b":authority", host.encode()),
               (b":path", path.encode())]
        if body_len:
            hdr.append((b"content-length", str(body_len).encode()))
        self.h3.send_headers(sid, hdr, end_stream=not body_len)
        fut = asyncio.get_event_loop().create_future()
        self.waiters[sid] = fut
        if body_len:
            piece = os.urandom(1 << 16)
            left = body_len
            while left:
                n = min(left, len(piece))
                left -= n
                self.h3.send_data(sid, piece[:n], end_stream=not left)
                self.transmit()
                # bounded send buffer: wait for flow control to drain it
                snd = self._quic._streams[sid].sender
                while len(snd._buffer) > (4 << 20):
                    await asyncio.sleep(0.001)
        self.transmit()
        await fut
        return self.status.get(sid), self.got.get(sid, 0)


async def main(op, host, port, path, *rest):
    cfg = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, verify_mode=ssl.CERT_NONE,
                            max_data=64 << 20, max_stream_data=32 << 20)
    async with connect(host, int(port), configuration=cfg, create_protocol=Client) as c:
        t, n, st = time.time(), 0, None
        if op == "get":
            for _ in range(int(rest[0]) if rest else 1):
                st, k = await c.request("GET", host, path)
                n += k
        else:
            for _ in range(int(rest[1]) if len(rest) > 1 else 1):
                st, _ = await c.request("PUT", host, path, int(rest[0]) << 20)
                n += int(rest[0]) << 20
        dt = time.time() - t
        print("%s %d %.2f %.1f status=%s" % (op, n, dt, n / dt / 1e6, st))


if __name__ == "__main__":
    asyncio.run(main(*sys.argv[1:]))
