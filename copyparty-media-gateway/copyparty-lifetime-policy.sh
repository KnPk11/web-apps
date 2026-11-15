#!/usr/bin/env python3
# The autodelete control is one folder lifetime for every file. Only the
# private login (owner, which Caddy gives to private and VPN addresses) on a
# private address can read or change it. It runs from 1 minute up to the
# volume lifetime in copyparty.conf (7 days).
#
# Copyparty expires a row when at < now - volume lifetime. Each file is
# given at = arrival + policy - volume lifetime, so it expires policy
# seconds after it arrived. arrival is the up2k mt, which u2ts: fu pins to
# the upload time. A converted MP4 is registered with the mt of its source,
# so it expires with that source. Every pass uses the same rule, so raising
# the control lengthens files that are still here and lowering it shortens
# them.
# Calls:
#   --apply                         every file (timer)
#   --file PATH                     one file
#   <json>                          xau upload, or xm smsg life:N / life:get
import ipaddress
import json
import os
import re
import sqlite3
import sys
import time

ROOT = "/opt/web-apps-private/copyparty/media-drop"
DB = os.path.join(ROOT, ".hist/up2k.db")
CONF = "/opt/web-apps-private/copyparty/copyparty.conf"
POLICY = "/opt/web-apps-private/copyparty/lifetime-policy"
PRIVATE = "owner"

MIN_LIFE = 60
# Used only when copyparty.conf cannot be read. Keep it equal to the
# volume lifetime there.
DEFAULT_VOL = 7 * 86400
# Used when /opt/web-apps-private/copyparty/lifetime-policy is missing or unreadable.
DEFAULT_POLICY = 86400

# The same ranges Caddy maps to owner (@trusted_client). ipaddress.is_private
# is not used: it also counts documentation and benchmark ranges such as
# 198.51.100.0/24, and leaves out 100.64.0.0/10 (Tailscale).
PRIVATE_NETS = [
    ipaddress.ip_network(net)
    for net in (
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "100.64.0.0/10",
        "fc00::/7",
        "fe80::/10",
        "::1/128",
    )
]
# Optional: one CIDR per line, for the house IPv6 prefix (IPV6_PREFIX in
# the Caddy env). Lines starting with # are ignored.
EXTRA_NETS = "/opt/web-apps-private/copyparty/private-nets"

# Encoder scratch files: name.tmp.mp4, name.tmp.<pid>.mp4, name.remux.<pid>.mp4
TEMP_NAME = re.compile(r"\.(tmp|remux)(\.\d+)?\.(mp4|mp3|m4a|aac)$", re.IGNORECASE)


def volume_lifetime():
    try:
        for line in open(CONF, encoding="utf-8", errors="replace"):
            text = line.strip()
            if not text or text.startswith("#") or text.startswith(";"):
                continue
            key, _, val = text.partition(":")
            if key.strip().lower() == "lifetime":
                return max(MIN_LIFE, int(val.strip()))
    except Exception:
        pass
    return DEFAULT_VOL


def clamp(seconds, vol):
    return max(MIN_LIFE, min(int(seconds), vol))


def read_policy(vol):
    try:
        raw = int(open(POLICY, encoding="utf-8").read().strip())
    except Exception:
        raw = 0
    if raw <= 0:
        raw = DEFAULT_POLICY
    return clamp(raw, vol)


def write_policy(seconds):
    tmp = POLICY + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write("%d\n" % seconds)
    os.chmod(tmp, 0o644)
    os.replace(tmp, POLICY)


def parse_seconds(text):
    """Return a positive whole number of seconds, or None.

    0, blanks and anything that is not a plain number are refused. They
    used to mean "the longest lifetime", which is how a broken request
    reset the control to the maximum.
    """
    text = str(text or "").strip()
    if not text.isdigit():
        return None
    value = int(text)
    return value if value > 0 else None


def private_nets():
    nets = list(PRIVATE_NETS)
    try:
        for line in open(EXTRA_NETS, encoding="utf-8"):
            text = line.split("#", 1)[0].strip()
            if text:
                try:
                    nets.append(ipaddress.ip_network(text, strict=False))
                except ValueError:
                    pass
    except OSError:
        pass
    return nets


def is_private(ip):
    try:
        addr = ipaddress.ip_address(str(ip or "").strip())
    except ValueError:
        return False
    if getattr(addr, "ipv4_mapped", None):
        addr = addr.ipv4_mapped
    return any(addr in net for net in private_nets() if addr.version == net.version)


def allowed(job):
    """The private login, and the request really came from a private address."""
    return job.get("user") == PRIVATE and is_private(job.get("ip"))


def target_at(at, mt, policy, vol, now):
    """Return the up.at value that expires this row policy seconds after it arrived."""
    arrival = int(mt or 0) or int(at or 0) or now
    return int(arrival + policy - vol)


def rel_of(path):
    rel = os.path.relpath(os.path.dirname(path), ROOT)
    if rel == ".":
        rel = ""
    return rel, os.path.basename(path)


def skip_name(name):
    return (
        not name
        or name.startswith(".")
        or "PARTIAL" in name
        or bool(TEMP_NAME.search(name))
    )


def apply_rows(con, policy, vol, now, only=None):
    """Rewrite clocks. Delete rows whose expiry is already past.

    only is (rd, fn) or None for every row. Returns (changed, removed).
    """
    if only:
        rows = con.execute(
            "SELECT rd, fn, at, mt FROM up WHERE rd=? AND fn=?",
            only,
        ).fetchall()
    else:
        rows = con.execute("SELECT rd, fn, at, mt FROM up").fetchall()
    changed = 0
    removed = []
    for rd, fn, at, mt in rows:
        if skip_name(fn):
            continue
        new_at = target_at(at, mt, policy, vol, now)
        rel = fn if not rd else rd + "/" + fn
        path = os.path.join(ROOT, rel)
        if new_at < now - vol:
            removed.append((rd, fn, path))
            continue
        if int(at or 0) != new_at:
            con.execute(
                "UPDATE up SET at=? WHERE rd=? AND fn=?",
                (new_at, rd, fn),
            )
            changed += 1
    for rd, fn, path in removed:
        con.execute("DELETE FROM up WHERE rd=? AND fn=?", (rd, fn))
        if os.path.isfile(path):
            try:
                os.remove(path)
            except OSError:
                pass
    return changed, [fn for _, fn, _ in removed]


def track_unlisted(con, policy, vol, now):
    """Files with no database row still follow the folder lifetime."""
    known = {
        (rd or "", fn)
        for rd, fn in con.execute("SELECT rd, fn FROM up")
    }
    removed = []
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d != ".hist" and not d.startswith(".")]
        for fn in filenames:
            if skip_name(fn):
                continue
            rd = os.path.relpath(dirpath, ROOT)
            if rd == ".":
                rd = ""
            if (rd, fn) in known:
                continue
            path = os.path.join(dirpath, fn)
            try:
                st = os.stat(path)
            except OSError:
                continue
            new_at = target_at(0, int(st.st_mtime), policy, vol, now)
            if new_at < now - vol:
                try:
                    os.remove(path)
                except OSError:
                    pass
                removed.append(fn)
                continue
            wark = "policy-%d-%s" % (now, abs(hash(rd + "/" + fn)) % 10**12)
            con.execute(
                "INSERT INTO up (w, mt, sz, rd, fn, ip, at, un) VALUES (?,?,?,?,?,?,?,?)",
                (wark, int(st.st_mtime), st.st_size, rd, fn, "127.0.0.1", new_at, PRIVATE),
            )
    return removed


def apply_all(policy=None):
    vol = volume_lifetime()
    if policy is None:
        policy = read_policy(vol)
    policy = clamp(policy, vol)
    now = int(time.time())
    if not os.path.isfile(DB):
        return policy, 0, []
    con = sqlite3.connect(DB, timeout=30)
    try:
        changed, removed = apply_rows(con, policy, vol, now)
        removed += track_unlisted(con, policy, vol, now)
        con.commit()
    finally:
        con.close()
    return policy, changed, removed


def apply_one(path, retries=20):
    if not path or not os.path.isfile(path):
        return
    rd, fn = rel_of(path)
    vol = volume_lifetime()
    policy = read_policy(vol)
    for _ in range(retries):
        if not os.path.isfile(DB):
            time.sleep(0.25)
            continue
        con = sqlite3.connect(DB, timeout=30)
        try:
            row = con.execute(
                "SELECT 1 FROM up WHERE rd=? AND fn=?",
                (rd, fn),
            ).fetchone()
            if not row:
                time.sleep(0.25)
                continue
            now = int(time.time())
            changed, removed = apply_rows(con, policy, vol, now, (rd, fn))
            con.commit()
            if changed or removed:
                print(
                    "policy %s %s changed=%s removed=%s"
                    % (policy, fn, changed, len(removed))
                )
            return
        finally:
            con.close()
    return


def set_policy(seconds):
    """Store a new folder lifetime and apply it. Returns the stored value.

    A refused value leaves the stored lifetime alone, so the caller sees
    the real setting instead of a silent reset.
    """
    vol = volume_lifetime()
    if seconds is None:
        return read_policy(vol)
    policy = clamp(seconds, vol)
    write_policy(policy)
    policy, changed, removed = apply_all(policy)
    if removed:
        print("removed %s" % ", ".join(removed), file=sys.stderr)
    return policy


def from_job(job):
    src = job.get("src") or ""
    if src == "xm":
        msg = str(job.get("txt") or "")
        if not msg.startswith("life:"):
            return
        # Public logins and public addresses get no answer at all.
        if not allowed(job):
            return
        arg = msg.split(":", 1)[1]
        if arg == "get":
            print(read_policy(volume_lifetime()))
            return
        print(set_policy(parse_seconds(arg)))
        return
    path = job.get("ap") or ""
    if path:
        # Upload hook. Every upload, public or private, gets the folder
        # lifetime. A shorter timer sent with the upload is overwritten.
        apply_one(path)


def main():
    args = sys.argv[1:]
    if not args:
        return
    if args[0] == "--apply":
        policy, changed, removed = apply_all()
        print("policy %s changed %s removed %s" % (policy, changed, len(removed)))
        return
    if args[0] == "--file":
        if len(args) > 1:
            apply_one(args[1], retries=1)
        return
    try:
        job = json.loads(args[0])
    except json.JSONDecodeError:
        return
    from_job(job)


if __name__ == "__main__":
    main()
