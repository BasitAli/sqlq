"""sqlq: read-only SQL for agents against named Postgres databases.

Runs as a throwaway systemd unit (see module.nix) that alone receives the
decrypted config as the `sqlq` credential, so the caller never sees a password.

Read-only is enforced in three layers, outermost first:
  1. the DB user in CONFIG should itself be read-only (the real guarantee);
  2. every query runs in BEGIN READ ONLY;
  3. queries go over the extended protocol (pipeline mode), which allows ONE statement per
     call, so neither `COMMIT; DELETE ...` nor `SET TRANSACTION READ WRITE; DELETE ...` can
     escape layer 2 (the SET alone succeeds, but nothing can run after it).
Limits are SET LOCAL, not connection `options`: RDS Proxy rejects command-line options.
The transaction is never committed: the connection is closed, so the server rolls back.
"""
import argparse
import csv
import json
import logging.handlers
import os
import sys
import time
import tomllib

import psycopg

CONFIG = os.path.join(os.environ.get("CREDENTIALS_DIRECTORY", "/nonexistent"), "sqlq")
LIMITS = "SET LOCAL statement_timeout = '60s'"
# One journal line per query: `journalctl -t sqlq`. The socket path, not /dev/log, which a
# PrivateDevices unit may not have. SQL text only, never params or credentials.
journal = logging.getLogger("sqlq")
try:
    _h = logging.handlers.SysLogHandler(address="/run/systemd/journal/dev-log")
    _h.setFormatter(logging.Formatter("sqlq: %(message)s"))
    journal.addHandler(_h)
except OSError:
    pass  # no journal (e.g. outside systemd): querying still works
journal.setLevel(logging.INFO)


def load():
    try:
        with open(CONFIG, "rb") as f:
            return tomllib.load(f)
    except OSError as e:
        sys.exit(f"sqlq: cannot read {CONFIG}: {e.strerror}")


def cmd_list(dbs, _):
    for name, p in dbs.items():
        print(f"{name}\t{p.get('user')}@{p.get('host')}:{p.get('port', 5432)}/{p.get('dbname')}\t{p.get('description', '')}")


def cmd_query(dbs, a):
    if a.db not in dbs:
        sys.exit(f"sqlq: unknown database {a.db!r}; run `sqlq list`")
    sql = sys.stdin.read() if a.sql == "-" else a.sql
    t0, outcome = time.monotonic(), "error"
    try:
        outcome = run_query(dbs[a.db], sql, a)
    finally:
        ms = int((time.monotonic() - t0) * 1000)
        caller = os.environ.get("SQLQ_CALLER", "?")
        journal.info("caller=%s db=%s %s ms=%d sql=%s", caller, a.db, outcome, ms, " ".join(sql.split()))
    if outcome.startswith("error"):
        sys.exit(1)


def run_query(db, sql, a):
    params = {k: v for k, v in db.items() if k != "description"}
    secret = params.get("password")
    params.setdefault("connect_timeout", 10)
    params["application_name"] = "sqlq"
    try:
        conn = psycopg.connect(**params)
        try:
            conn.read_only = True
            cur = conn.cursor()
            with conn.pipeline():
                cur.execute(LIMITS)
                cur.execute(sql)
            if cur.description is None:
                print(cur.statusmessage)
                return f"status={cur.statusmessage!r}"
            # ponytail: client-side cursor buffers the whole result; statement_timeout bounds it
            rows = cur.fetchmany(a.max_rows + 1)
            cols = [d.name for d in cur.description]
        finally:
            conn.close()  # never committed: server rolls back
    except psycopg.Error as e:
        msg = str(e).strip()
        msg = msg.replace(secret, "***") if secret else msg
        print("sqlq: " + msg, file=sys.stderr)
        return "error=" + repr(msg.splitlines()[0] if msg else type(e).__name__)
    truncated = len(rows) > a.max_rows
    rows = rows[: a.max_rows]
    if a.json:
        json.dump([dict(zip(cols, r)) for r in rows], sys.stdout, default=str, indent=1)
        print()
    else:
        w = csv.writer(sys.stdout, lineterminator="\n")
        w.writerow(cols)
        w.writerows(rows)
    if truncated:
        print(f"sqlq: truncated at {a.max_rows} rows; add LIMIT or raise --max-rows", file=sys.stderr)
    return f"rows={len(rows)}" + (" truncated" if truncated else "")


def main():
    p = argparse.ArgumentParser(prog="sqlq", description="Read-only SQL against configured Postgres databases.")
    sub = p.add_subparsers(required=True)
    sub.add_parser("list", help="list configured databases").set_defaults(fn=cmd_list)
    q = sub.add_parser("query", help="run one read-only SQL statement")
    q.add_argument("db")
    q.add_argument("sql", help="the statement, or - to read it from stdin")
    q.add_argument("--json", action="store_true", help="JSON array of objects instead of CSV")
    q.add_argument("--max-rows", type=int, default=1000)
    q.set_defaults(fn=cmd_query)
    # handled by the shell wrapper (module.nix) before this script runs
    sub.add_parser("edit", help="add/change databases (humans only; asks for your sudo password)").set_defaults(
        fn=lambda *_: sys.exit("sqlq: run `sqlq edit` from your own terminal"))
    a = p.parse_args()
    a.fn(load(), a)


if __name__ == "__main__":
    main()
