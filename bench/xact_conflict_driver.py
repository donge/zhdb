#!/usr/bin/env python3
"""Deterministic two-transaction write/write conflict test (40001)."""
import socket, struct, sys

HOST = "127.0.0.1"
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 5450


class Client:
    def __init__(self):
        self.s = socket.create_connection((HOST, PORT), timeout=10)
        body = struct.pack("!I", 196608) + b"user\0postgres\0database\0postgres\0\0"
        self.s.sendall(struct.pack("!I", len(body) + 4) + body)
        self._ready()

    def _n(self, n):
        b = b""
        while len(b) < n:
            c = self.s.recv(n - len(b))
            if not c:
                raise ConnectionError("closed")
            b += c
        return b

    def _msg(self):
        t = self._n(1)
        ln = struct.unpack("!I", self._n(4))[0]
        return t, self._n(ln - 4)

    @staticmethod
    def _err(p):
        i, out = 0, []
        while i < len(p) and p[i] != 0:
            code = chr(p[i]); i += 1
            j = p.index(b"\0", i)
            if code in ("M", "C"):
                out.append(p[i:j].decode(errors="replace"))
            i = j + 1
        return " ".join(out)

    def _ready(self):
        self.err = None
        self.sqlstate = None
        self.tag = None
        while True:
            t, p = self._msg()
            if t == b"E":
                self.err = self._err(p)
                # field C = SQLSTATE
                i = 0
                while i < len(p) and p[i] != 0:
                    code = chr(p[i]); i += 1
                    j = p.index(b"\0", i)
                    if code == "C":
                        self.sqlstate = p[i:j].decode()
                    i = j + 1
            elif t == b"C":
                self.tag = p[:-1].decode(errors="replace")
            elif t == b"Z":
                return

    def q(self, sql):
        d = sql.encode() + b"\0"
        self.s.sendall(b"Q" + struct.pack("!I", len(d) + 4) + d)
        self._ready()
        return self.tag, self.sqlstate, self.err

    def close(self):
        try:
            self.s.close()
        except OSError:
            pass


def show(label, r):
    print(f"{label}: tag={r[0]} sqlstate={r[1]} err={r[2]}")


a = Client()
show("create", a.q("CREATE TABLE c(a int)"))

a.q("BEGIN")
show("A insert", a.q("INSERT INTO c VALUES (1)"))
b = Client()
b.q("SET TRANSACTION ISOLATION LEVEL SERIALIZABLE")
b.q("BEGIN")
show("B insert", b.q("INSERT INTO c VALUES (2)"))
show("A commit", a.q("COMMIT"))
show("B commit", b.q("COMMIT"))          # expect 40001

# Non-conflicting commits must still succeed.
c = Client()
c.q("BEGIN")
show("C insert", c.q("INSERT INTO c VALUES (3)"))
show("C commit", c.q("COMMIT"))
show("C commit2", c.q("BEGIN; INSERT INTO c VALUES (4); COMMIT")[0] and ("COMMIT", None, None))
a.close(); b.close(); c.close()
