#!/usr/bin/env python3
"""Concurrent JOIN + information_schema stress probe (issue #37).

Usage: python3 tests/pg_concurrency_probe.py [port]

Read paths that build join statistics or virtual information_schema tables
must not mutate shared engine state under a shared lock.  Run several clients
at once and fail if any query errors.
"""
import os
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import pg_catalog_test as pg  # noqa: E402

pg.PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 5432

JOIN = (
    "SELECT adp.id, ae.path, ae.method, app.url_prefix, upp.parser "
    "FROM adp INNER JOIN abz ON adp.id = abz.data_property_id "
    "AND abz.url_parser_id != 0 INNER JOIN ae ON abz.endpoint_id = ae.id "
    "INNER JOIN upp ON upp.id = abz.url_parser_id "
    "LEFT JOIN app ON adp.app_id = app.id WHERE adp.deleted_at IS NULL"
)
META = (
    "SELECT column_name, data_type FROM information_schema.columns "
    "WHERE table_name IN ('adp','abz','ae','upp','app') ORDER BY column_name"
)

errors = []


def worker():
    try:
        sock = pg.connect()
        for _ in range(30):
            for sql in (JOIN, META):
                cols, rows = pg.query(sock, sql)
                if cols is None:
                    errors.append(rows)
                    return
        sock.close()
    except Exception as exc:  # noqa: BLE001
        errors.append(repr(exc))


def main():
    sock = pg.connect()
    for sql in (
        "DROP TABLE IF EXISTS adp, abz, ae, upp, app",
        "CREATE TABLE adp(id int primary key, app_id int, deleted_at text)",
        "CREATE TABLE abz(id int primary key, data_property_id int, endpoint_id int, url_parser_id int)",
        "CREATE TABLE ae(id int primary key, path text, method text)",
        "CREATE TABLE upp(id int primary key, parser text)",
        "CREATE TABLE app(id int primary key, url_prefix text)",
        "INSERT INTO adp VALUES (1,1,NULL),(2,2,'x')",
        "INSERT INTO abz VALUES (1,1,1,1),(2,1,2,1),(3,2,1,2)",
        "INSERT INTO ae VALUES (1,'/a','GET'),(2,'/b','POST')",
        "INSERT INTO upp VALUES (1,'p1'),(2,'p2')",
        "INSERT INTO app VALUES (1,'/app'),(2,'/app2')",
    ):
        cols, rows = pg.query(sock, sql)
        if cols is None:
            raise SystemExit(f"setup failed: {rows}")
    threads = [threading.Thread(target=worker) for _ in range(8)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if errors:
        raise SystemExit(f"concurrency errors: {errors[:3]}")
    cols, rows = pg.query(sock, "SELECT COUNT(*) FROM adp")
    if cols is None or rows != [["2"]]:
        raise SystemExit(f"server unhealthy after stress: {rows}")
    sock.close()
    print("concurrency probe: 8 clients x 60 JOIN/info_schema queries ok")


if __name__ == "__main__":
    main()
