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
#   --gap                           print the stitch silence, in seconds
#   <json>                          xau upload, or xm smsg life:N / life:get
#                                   or gap:N / gap:get or progress:<rel>
#                                   or lame:fast|normal|best / lame:get
#                                   or split:off|1|2|3 / split:get
#                                   or order:name|rating / order:get
#                                   or floor:off|1|2|3|4 / floor:get
#                                   or unrated:keep|skip / unrated:get
import hashlib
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
# Seconds of silence between tracks in a stitched mix. 0 joins them.
GAP = "/opt/web-apps-private/copyparty/stitch-gap"
# Re-encode quality for tracks that are not already the right MP3.
# fast=7, normal=5, best=2. Missing file means normal.
LAME_FILE = "/opt/web-apps-private/copyparty/lame-speed"
LAME_LEVELS = {"fast": 7, "normal": 5, "best": 2}
# off, or 1, 2, or 3 hour chunks. Missing file means off.
SPLIT_FILE = "/opt/web-apps-private/copyparty/stitch-split"
SPLIT_OK = {"off": 0, "1": 1, "2": 2, "3": 3}
# Filename order, or highest star rating first. Missing file means filename.
ORDER_FILE = "/opt/web-apps-private/copyparty/stitch-order"
ORDER_OK = ("name", "rating")
# Drop tracks at or below this many stars. off keeps every rated track.
# 4 leaves only 5-star tracks, plus unrated tracks unless those are skipped.
FLOOR_FILE = "/opt/web-apps-private/copyparty/stitch-floor"
FLOOR_OK = ("off", "1", "2", "3", "4")
# keep leaves unrated tracks in the mix. skip leaves them out.
UNRATED_FILE = "/opt/web-apps-private/copyparty/stitch-unrated"
UNRATED_OK = ("keep", "skip")
PROGRESS_DIR = "/tmp/copyparty-vrc-progress"
PRIVATE = "owner"
MAX_GAP = 60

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


def write_number(path, seconds):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write("%d\n" % seconds)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def write_policy(seconds):
    write_number(POLICY, seconds)


def read_lame():
    try:
        raw = open(LAME_FILE, encoding="utf-8").read().strip().lower()
    except Exception:
        return "normal"
    return raw if raw in LAME_LEVELS else "normal"


def set_lame(name):
    name = str(name or "").strip().lower()
    if name not in LAME_LEVELS:
        return read_lame()
    tmp = LAME_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(name + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, LAME_FILE)
    return name


def read_split():
    try:
        raw = open(SPLIT_FILE, encoding="utf-8").read().strip().lower()
    except Exception:
        return "off"
    return raw if raw in SPLIT_OK else "off"


def set_split(name):
    name = str(name or "").strip().lower()
    if name not in SPLIT_OK:
        return read_split()
    tmp = SPLIT_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(name + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, SPLIT_FILE)
    return name


def read_choice_file(path, allowed, default):
    try:
        raw = open(path, encoding="utf-8").read().strip().lower()
    except Exception:
        return default
    return raw if raw in allowed else default


def write_choice_file(path, name):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(name + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def read_order():
    return read_choice_file(ORDER_FILE, ORDER_OK, "name")


def set_order(name):
    name = str(name or "").strip().lower()
    if name not in ORDER_OK:
        return read_order()
    write_choice_file(ORDER_FILE, name)
    return name


def read_floor():
    return read_choice_file(FLOOR_FILE, FLOOR_OK, "off")


def set_floor(name):
    name = str(name or "").strip().lower()
    if name not in FLOOR_OK:
        return read_floor()
    write_choice_file(FLOOR_FILE, name)
    return name


def read_unrated():
    return read_choice_file(UNRATED_FILE, UNRATED_OK, "keep")


def set_unrated(name):
    name = str(name or "").strip().lower()
    if name not in UNRATED_OK:
        return read_unrated()
    write_choice_file(UNRATED_FILE, name)
    return name


def read_gap():
    try:
        raw = open(GAP, encoding="utf-8").read().strip()
    except Exception:
        return 0
    if not raw.isdigit():
        return 0
    return max(0, min(int(raw), MAX_GAP))


def parse_gap(text):
    """Whole seconds from 0 to MAX_GAP, or None when the text is refused."""
    text = str(text or "").strip()
    if not text.isdigit():
        return None
    return max(0, min(int(text), MAX_GAP))


def progress_path(rel):
    """Status file for one stitch. The page polls progress:<rel>."""
    rel = str(rel or "").replace("\\", "/").strip().strip("/")
    if not rel or rel.startswith("/") or ".." in rel.split("/"):
        return None
    digest = hashlib.sha256(rel.encode("utf-8")).hexdigest()
    return os.path.join(PROGRESS_DIR, digest + ".json")


def read_progress(rel):
    path = progress_path(rel)
    if not path:
        return "wait"
    try:
        return open(path, encoding="utf-8").read().strip() or "wait"
    except OSError:
        return "wait"


def set_gap(seconds):
    """Store the stitch silence. A refused value leaves the file alone."""
    if seconds is None:
        return read_gap()
    write_number(GAP, seconds)
    return seconds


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
        if msg.startswith("progress:"):
            # Counts only. The uploader, including a public one, needs this.
            print(read_progress(msg.split(":", 1)[1]))
            return
        if msg.startswith("split:"):
            arg = msg.split(":", 1)[1].strip().lower()
            if arg == "get":
                print(read_split())
                return
            if not allowed(job):
                return
            print(set_split(arg))
            return
        if msg.startswith("lame:"):
            arg = msg.split(":", 1)[1]
            if arg == "get":
                print(read_lame())
                return
            if not allowed(job):
                return
            print(set_lame(arg))
            return
        if msg.startswith("order:"):
            arg = msg.split(":", 1)[1].strip().lower()
            if arg == "get":
                print(read_order())
                return
            if not allowed(job):
                return
            print(set_order(arg))
            return
        if msg.startswith("floor:"):
            arg = msg.split(":", 1)[1].strip().lower()
            if arg == "get":
                print(read_floor())
                return
            if not allowed(job):
                return
            print(set_floor(arg))
            return
        if msg.startswith("unrated:"):
            arg = msg.split(":", 1)[1].strip().lower()
            if arg == "get":
                print(read_unrated())
                return
            if not allowed(job):
                return
            print(set_unrated(arg))
            return
        if msg.startswith("gap:"):
            arg = msg.split(":", 1)[1]
            if arg == "get":
                print(read_gap())
                return
            # Same gate as the lifetime control: owner, from a private address.
            if not allowed(job):
                return
            print(set_gap(parse_gap(arg)))
            return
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
    if args[0] == "--gap":
        print(read_gap())
        return
    if args[0] == "--lame":
        print(LAME_LEVELS[read_lame()])
        return
    if args[0] == "--split":
        print(SPLIT_OK[read_split()])
        return
    if args[0] == "--order":
        print(read_order())
        return
    if args[0] == "--floor":
        print(read_floor())
        return
    if args[0] == "--unrated":
        print(read_unrated())
        return
    try:
        job = json.loads(args[0])
    except json.JSONDecodeError:
        return
    from_job(job)


if __name__ == "__main__":
    main()
