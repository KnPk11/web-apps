#!/usr/bin/env python3
# Public logins may delete a file only from the address that uploaded it.
# Copyparty calls this before each delete. The volume flag must be
# xbd: c,c3,j,<this script>. c3 captures stdout. c alone does not, and this
# script exits 0, so without c3 the reject below would be ignored and a
# public login could delete every file. A private login is owner and is allowed
# through. Any other result blocks the delete.
import json
import os
import sqlite3
import sys

ROOT = "/opt/web-apps-private/copyparty/media-drop"
DB = os.path.join(ROOT, ".hist/up2k.db")


def reject(msg):
    print(json.dumps({"rc": 1, "rejectmsg": msg}))
    raise SystemExit(0)


def main():
    if len(sys.argv) < 2:
        reject("delete blocked")
    try:
        job = json.loads(sys.argv[1])
    except json.JSONDecodeError:
        reject("delete blocked")
    if job.get("user") != "pub":
        return
    path = job.get("ap") or ""
    ip = job.get("ip") or ""
    if not path or not ip or not os.path.isfile(DB):
        reject("public logins can only delete a file from the address that uploaded it")
    rel = os.path.relpath(os.path.dirname(path), ROOT)
    if rel == ".":
        rel = ""
    fn = os.path.basename(path)
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    try:
        rows = con.execute(
            "SELECT ip FROM up WHERE rd=? AND fn=?",
            (rel, fn),
        ).fetchall()
    finally:
        con.close()
    if any((row[0] or "") == ip for row in rows):
        return
    reject("public logins can only delete a file from the address that uploaded it")


if __name__ == "__main__":
    main()
