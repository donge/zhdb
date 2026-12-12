#!/usr/bin/env python3
"""Primary -> replica propagation check over the simple-query protocol."""
import socket, struct, sys, time

PP, RP = int(sys.argv[1]), int(sys.argv[2])

class C:
    def __init__(self, port):
        self.s = socket.create_connection(("127.0.0.1", port), timeout=10)
        b = struct.pack("!I", 196608) + b"user\0postgres\0database\0postgres\0\0"
        self.s.sendall(struct.pack("!I", len(b) + 4) + b)
        self._ready()
    def _n(self, n):
        d = b""
        while len(d) < n:
            c = self.s.recv(n - len(d))
            if not c: raise ConnectionError("closed")
            d += c
        return d
    def _msg(self):
        t = self._n(1); ln = struct.unpack("!I", self._n(4))[0]
        return t, self._n(ln - 4)
    def _ready(self):
        self.rows = []; self.err = None
        while True:
            t, p = self._msg()
            if t == b"E": self.err = p.decode(errors="replace")
            elif t == b"D":
                n = struct.unpack("!h", p[:2])[0]; i = 2; vals = []
                for _ in range(n):
                    l = struct.unpack("!i", p[i:i+4])[0]; i += 4
                    vals.append(None if l < 0 else p[i:i+l].decode()); i += max(l, 0)
                self.rows.append(vals)
            elif t == b"Z": return
    def q(self, sql):
        d = sql.encode() + b"\0"
        self.s.sendall(b"Q" + struct.pack("!I", len(d) + 4) + d)
        self._ready()
        return self.rows, self.err

p = C(PP); r = C(RP)
p.q("CREATE TABLE rep(a int)")
p.q("INSERT INTO rep VALUES (1),(2)")
time.sleep(0.6)
rows, err = r.q("SELECT COUNT(*) FROM rep")
print("after_first_insert replica_count=", rows, "err=", err)
p.q("INSERT INTO rep VALUES (3)")
time.sleep(0.6)
rows2, err2 = r.q("SELECT COUNT(*) FROM rep")
print("after_second_insert replica_count=", rows2, "err=", err2)
ok = rows == [["2"]] and rows2 == [["3"]]
print("[PASS]" if ok else "[FAIL]")
sys.exit(0 if ok else 1)
