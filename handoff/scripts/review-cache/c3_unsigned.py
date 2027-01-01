"""Server: what a client without the key can make it hold on disk, and for how long."""
import os, sys, time
sys.path.insert(0, os.path.dirname(__file__))
from cachelib import *
s = Server()
try:
    junk = os.urandom(1 << 20) * 32
    conns = {}
    for label, announce in [('64 MiB announced', (64 << 20) + 64), ('2 GiB announced', (2 << 30) + 64)]:
        c = s.connect(600)
        c.sendall(b'P' + (label[:1].replace(' ', '0').lower().replace('6', '6').replace('2', '2') * 64).encode() + announce.to_bytes(4, 'little') + bytes(64) + junk)
        conns[label] = c
    start = time.time(); seen = {}; last = None
    while time.time() - start < 290:
        held = s.unlinked_bytes() >> 20
        if held != last:
            print(f'{time.time() - start:6.1f}s: server holds {held} MiB in files without a name; names in the cache directory: {s.entries()}', flush=True)
            last = held
        if held == 0 and time.time() - start > 2: break
        time.sleep(0.5)
    print('server alive:', s.proc.poll() is None)
finally:
    s.stop()
