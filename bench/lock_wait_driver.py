#!/usr/bin/env python3
"""Deterministic two-connection lock-wait test (no psql, no shell piping).

Speaks the PostgreSQL simple-query protocol directly so statement delivery and
timing are under our control.
"""
import socket, struct, sys, threading, time

HOST = "127.0.0.1"
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 5441


class Client:
    def __init__(self):
        self.s = socket.create_connection((HOST, PORT), timeout=10)
        body = struct.pack("!I", 196608) + b"user\0postgres\0database\0postgres\0\0"
        self.s.sendall(struct.pack("!I", len(body) + 4) + body)
        self._until_ready()
        self.last_error = None
        self.last_tag = None

    def _recv_n(self, n):
        buf = b""
        while len(buf) < n:
            chunk = self.s.recv(n - len(buf))
            if not chunk:
                raise ConnectionError("server closed")
            buf += chunk
        return buf

    def _msg(self):
        t = self._recv_n(1)
        ln = struct.unpack("!I", self._recv_n(4))[0]
        return t, self._recv_n(ln - 4)

    def _until_ready(self):
        while True:
            t, p = self._msg()
            if t == b"E":
                self.last_error = self._err(p)
            elif t == b"C":
                self.last_tag = p[:-1].decode(errors="replace")
            elif t == b"Z":
                return

    @staticmethod
    def _err(p):
        out = []
        i = 0
        while i < len(p) and p[i] != 0:
            code = chr(p[i]); i += 1
            j = p.index(b"\0", i)
            val = p[i:j].decode(errors="replace"); i = j + 1
            if code == "M":
                out.append(val)
        return "; ".join(out)

    def q(self, sql):
        self.last_error = None
        self.last_tag = None
        data = sql.encode() + b"\0"
        self.s.sendall(b"Q" + struct.pack("!I", len(data) + 4) + data)
        self._until_ready()
        return self.last_tag, self.last_error

    def close(self):
        try:
            self.s.close()
        except OSError:
            pass


def main():
    a = Client()
    print("create:", a.q("CREATE TABLE t(a int)")[0])

    print("A:", a.q("BEGIN")[0])
    print("A:", a.q("LOCK TABLE t IN EXCLUSIVE MODE")[0])

    # NOWAIT must fail immediately while A holds the lock.
    c = Client()
    c.q("BEGIN")
    tag, err = c.q("LOCK TABLE t IN SHARE MODE NOWAIT")
    print("NOWAIT:", tag, "|", err)
    c.q("ROLLBACK"); c.close()

    res = {}

    def waiter():
        b = Client()
        b.q("BEGIN")
        t0 = time.time()
        tag, err = b.q("LOCK TABLE t IN SHARE MODE")
        res["ms"] = (time.time() - t0) * 1000
        res["tag"] = tag
        res["err"] = err
        b.q("COMMIT")
        b.close()

    th = threading.Thread(target=waiter)
    t_commit = None
    th.start()
    time.sleep(1.5)
    t_commit = time.time()
    print("A:", a.q("COMMIT")[0])
    th.join(10)
    if "ms" not in res:
        print("WAITER: did not finish")
    else:
        print(f"WAITER: tag={res['tag']} err={res['err']} blocked_ms={res['ms']:.0f}")

    # After A's commit the lock must be free again.
    print("AFTER:", a.q("BEGIN; LOCK TABLE t IN EXCLUSIVE MODE; COMMIT")[0])
    a.close()


if __name__ == "__main__":
    main()
