#!/usr/bin/env python3
"""Extended-protocol Describe probe: ParameterDescription and result OIDs.

Usage: tests/pg_describe_probe.py [port]
"""
import socket
import struct
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 5432


def msg(tag, payload=b""):
    return tag + struct.pack("!I", len(payload) + 4) + payload


def recv(s):
    hdr = b""
    while len(hdr) < 5:
        chunk = s.recv(5 - len(hdr))
        if not chunk:
            raise EOFError
        hdr += chunk
    length = struct.unpack("!I", hdr[1:5])[0]
    body = b""
    while len(body) < length - 4:
        body += s.recv(length - 4 - len(body))
    return hdr[:1], body


def connect():
    s = socket.create_connection(("127.0.0.1", PORT), timeout=10)
    params = b"user\x00zhdb\x00database\x00postgres\x00\x00"
    s.sendall(struct.pack("!I", len(params) + 8) + struct.pack("!I", 196608) + params)
    while True:
        tag, _ = recv(s)
        if tag == b"Z":
            return s


def describe(s, sql, oids):
    payload = b"\x00" + sql.encode() + b"\x00"
    payload += struct.pack("!H", len(oids))
    for oid in oids:
        payload += struct.pack("!I", oid)
    s.sendall(msg(b"P", payload))
    s.sendall(msg(b"D", b"S\x00"))
    s.sendall(msg(b"S"))
    tags = []
    param_oids = []
    row_oids = []
    while True:
        tag, body = recv(s)
        tags.append(tag)
        if tag == b"t":
            n = struct.unpack("!H", body[:2])[0]
            for i in range(n):
                param_oids.append(struct.unpack("!I", body[2 + i * 4:6 + i * 4])[0])
        elif tag == b"T":
            n = struct.unpack("!H", body[:2])[0]
            off = 2
            for _ in range(n):
                end = body.index(0, off)
                off = end + 1
                row_oids.append(struct.unpack("!I", body[off + 6:off + 10])[0])
                off += 18
        elif tag == b"Z":
            break
    return tags, param_oids, row_oids


def simple(s, sql):
    s.sendall(msg(b"Q", sql.encode() + b"\x00"))
    err = None
    while True:
        tag, body = recv(s)
        if tag == b"E":
            err = body
        elif tag == b"Z":
            break
    if err is not None:
        raise AssertionError(err)


def main():
    s = connect()
    tags, params, rows = describe(s, "select $1::int", [23])
    assert tags[:4] == [b"1", b"t", b"T", b"Z"], tags
    assert params == [23], params
    assert rows == [23], rows

    cases = [
        ("select 1", [23]),
        ("select 1::bigint", [20]),
        ("select count(*) from pg_class", [20]),
        ("select true", [16]),
        ("select now()", [1184]),
    ]
    for sql, want in cases:
        _, _, got = describe(s, sql, [])
        assert got == want, (sql, got, want)

    simple(s, "drop table if exists oid_probe")
    simple(
        s,
        "create table oid_probe (i2 smallint, i8 bigint, u uuid, by bytea, d date, "
        "j json, js jsonb, tz timestamptz, n numeric, tm time, b bool, v varchar(20))",
    )
    table_cases = [
        ("select i2 from oid_probe", [21]),
        ("select i8 from oid_probe", [20]),
        ("select u from oid_probe", [2950]),
        ("select by from oid_probe", [17]),
        ("select d from oid_probe", [1082]),
        ("select j from oid_probe", [114]),
        ("select js from oid_probe", [3802]),
        ("select tz from oid_probe", [1184]),
        ("select n from oid_probe", [1700]),
        ("select tm from oid_probe", [1083]),
        ("select b from oid_probe", [16]),
        ("select v from oid_probe", [1043]),
        ("select * from oid_probe", [21, 20, 2950, 17, 1082, 114, 3802, 1184, 1700, 1083, 16, 1043]),
    ]
    for sql, want in table_cases:
        _, _, got = describe(s, sql, [])
        assert got == want, (sql, got, want)
    simple(s, "drop table oid_probe")

    s.close()
    print("describe probe: ParameterDescription and result OIDs ok")


if __name__ == "__main__":
    main()
