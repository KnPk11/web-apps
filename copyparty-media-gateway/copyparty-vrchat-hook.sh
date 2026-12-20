#!/usr/bin/env bash
set -euo pipefail

# Copyparty hook for VRChat media compatibility
# Converts audio files into universal H.264 / AAC MP4 video containers compatible
# with both Meta Quest and PCVR in VRChat worlds, preserving the original audio.
# Converted MP4 files remain independent and are preserved even if source audio is deleted.
# Supports:
# 1. On-demand conversion via xm hook ('convert:<path>', 'convert-avpro:<path>')
# 2. On-demand batch audio stitching via xm hook ('stitch-b64:<base64-json>')
# 3. Upload hook ('xau') for container remuxing

ARG="${1:-}"

if [[ -z "$ARG" ]]; then
    exit 0
fi

# These are answered by the lifetime hook. Do not treat them as a file.
case "$ARG" in
    progress:*|life:*|gap:*|lame:*|split:*|order:*|floor:*|unrated:*) exit 0 ;;
esac

LOG_FILE="/var/log/copyparty-vrchat.log"
MEDIA_ROOT="/opt/web-apps-private/copyparty/media-drop"
UP2K_DB="${MEDIA_ROOT}/.hist/up2k.db"
CONF="/opt/web-apps-private/copyparty/copyparty.conf"
# Upload clock copied from the source file. Copyparty expires a row when
# at < now - volume lifetime, and a shorter upload timer is stored by
# backdating at. A fresh at=now would keep the MP4 for the full volume lifetime.
SOURCE_AT=""
log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
    logger -t copyparty-vrchat "$*" 2>/dev/null || true
}

capture_source_at() {
    SOURCE_AT=$(python3 - "$UP2K_DB" "$FILE" "$MEDIA_ROOT" << 'PY' || true
import os, sqlite3, sys, time
db_path, src, root = sys.argv[1:]
if not os.path.isfile(db_path) or not os.path.isfile(src):
    print("")
    raise SystemExit
rel = os.path.relpath(os.path.dirname(src), root)
if rel == ".":
    rel = ""
fn = os.path.basename(src)
con = sqlite3.connect(db_path, timeout=30)
try:
    at = None
    for _ in range(10):
        row = con.execute(
            "SELECT MIN(at) FROM up WHERE rd=? AND fn=? AND at>0",
            (rel, fn),
        ).fetchone()
        if row and row[0]:
            at = int(row[0])
            break
        time.sleep(0.4)
    print("" if at is None else at)
finally:
    con.close()
PY
)
    if [[ -n "${SOURCE_AT}" ]]; then
        log "Source upload clock for '$FILE' is at=${SOURCE_AT}"
    else
        log "No upload clock for '$FILE'; the MP4 will use a new lifetime"
    fi
}

# Apply the folder lifetime to the source before the MP4 copies that clock.
clamp_public_clock() {
    /usr/local/bin/copyparty-pub-lifetime.sh --file "$1" || true
}

# up2k reserves the final filename immediately and writes the bytes to
# name.PARTIAL. That reservation is visible (and not valid audio) until the
# upload is moved into place.
upload_in_progress() {
    local target="${1:-$FILE}"
    local dir base matches
    dir="$(dirname "$target")"
    base="$(basename "$target")"
    [[ -e "${target}.PARTIAL" ]] && return 0
    [[ -e "${dir}/.${base}.PARTIAL" ]] && return 0
    matches=$(compgen -G "${target}.PARTIAL-*" || true)
    [[ -n "$matches" ]] && return 0
    return 1
}

wait_for_finished_upload() {
    local target="${1:-$FILE}"
    local waited=0
    while upload_in_progress "$target"; do
        if [[ "$waited" -eq 0 ]]; then
            log "Upload still in progress for '$target'; waiting until .PARTIAL is finished"
        fi
        if [[ "$waited" -ge 7200 ]]; then
            log "ERROR: timed out after 2 hours waiting for upload of '$target'"
            return 1
        fi
        sleep 2
        waited=$((waited + 2))
    done
    if [[ "$waited" -gt 0 ]]; then
        log "Upload finished for '$target' after ${waited}s"
    fi
    if [[ ! -s "$target" ]]; then
        log "ERROR: '$target' is empty; skipping"
        return 1
    fi
    return 0
}

# Run ffmpeg and keep the real error. Long mixes are AAC-bound (~6x realtime on
# this Atom), so allow up to 3 hours. Exit 124 is the timeout.
run_ffmpeg() {
    local err_file rc detail
    err_file=$(mktemp)
    set +e
    # -nostdin and a closed stdin: ffmpeg reads stdin for a quit key, and a
    # stitch is in the middle of reading its chunk list on that same stream.
    nice -n 15 timeout --foreground 10800 ffmpeg -nostdin "$@" </dev/null 2>"$err_file"
    rc=$?
    set -e
    if [[ $rc -ne 0 ]]; then
        detail=$(tr '\n' ' ' < "$err_file" | tail -c 1200)
        if [[ $rc -eq 124 ]]; then
            log "ERROR: ffmpeg timed out after 3 hours: ${detail}"
        else
            log "ERROR: ffmpeg exited ${rc}: ${detail}"
        fi
        rm -f "$err_file"
        return "$rc"
    fi
    rm -f "$err_file"
    return 0
}

# -------------------------------------------------------------------------
# Register Generated File into Copyparty Database for Native Lifetime Tracking
# -------------------------------------------------------------------------
register_up2k() {
    local target="$1"
    local result=""
    if [[ ! -f "$UP2K_DB" || ! -f "$target" ]]; then
        return 0
    fi

    result=$(python3 - "$UP2K_DB" "$target" "$FILE" "$MEDIA_ROOT" "$CONF" "${SOURCE_AT:-}" << 'PY'
import hashlib, os, sqlite3, sys, time

db_path, target, source, root, conf, inherited = sys.argv[1:]

def volume_lifetime():
    try:
        for line in open(conf, encoding="utf-8", errors="replace"):
            text = line.strip()
            if not text or text.startswith("#") or text.startswith(";"):
                continue
            key, _, val = text.partition(":")
            if key.strip().lower() == "lifetime":
                return int(val.strip())
    except Exception:
        pass
    return 604800

def rel_of(path):
    rel = os.path.relpath(os.path.dirname(path), root)
    if rel == ".":
        rel = ""
    return rel, os.path.basename(path)

life = volume_lifetime()
rd, fn = rel_of(target)
now = int(time.time())
at = int(inherited) if inherited.strip() else 0
ip, un = "127.0.0.1", "owner"
# The folder lifetime counts from mt, the arrival time. The MP4 takes the
# source mt so it expires with the source and not at encode time + lifetime.
src_mt = 0
con = sqlite3.connect(db_path, timeout=30)
try:
    if at <= 0 and source and os.path.isfile(source):
        srd, sfn = rel_of(source)
        row = con.execute(
            "SELECT at, ip, un, mt FROM up WHERE rd=? AND fn=? AND at>0 ORDER BY at ASC LIMIT 1",
            (srd, sfn),
        ).fetchone()
        if row:
            at = int(row[0])
            ip = row[1] or ip
            un = row[2] or un
            src_mt = int(row[3] or 0)
    elif at > 0 and source and os.path.isfile(source):
        srd, sfn = rel_of(source)
        row = con.execute(
            "SELECT ip, un, mt FROM up WHERE rd=? AND fn=? AND at>0 ORDER BY at ASC LIMIT 1",
            (srd, sfn),
        ).fetchone()
        if row:
            ip = row[0] or ip
            un = row[1] or un
            src_mt = int(row[2] or 0)
    from_source = at > 0
    if at <= 0:
        at = now
    if src_mt > 0:
        try:
            os.utime(target, (src_mt, src_mt))
        except OSError:
            pass
    st = os.stat(target)
    with open(target, "rb") as handle:
        wark = hashlib.sha256(handle.read(65536)).hexdigest()[:44]
    con.execute("DELETE FROM up WHERE rd=? AND fn=?", (rd, fn))
    if at < now - life:
        con.commit()
        try:
            os.remove(target)
        except OSError:
            pass
        print(f"EXPIRED {at} {life}")
    else:
        con.execute(
            "INSERT INTO up (w, mt, sz, rd, fn, ip, at, un) VALUES (?,?,?,?,?,?,?,?)",
            (wark, src_mt or int(st.st_mtime), st.st_size, rd, fn, ip, at, un),
        )
        con.commit()
        print(f"OK {at} {life} {int(from_source)} ip={ip} un={un}")
finally:
    con.close()
PY
) || true

    if [[ "$result" == EXPIRED* ]]; then
        log "Removed '$target'; the source upload timer had already expired"
    elif [[ "$result" == OK* ]]; then
        log "Registered '$target' on the source upload timer (${result})"
        # Put the MP4 on the current folder lifetime straight away.
        /usr/local/bin/copyparty-lifetime-policy.sh --file "$target" || true
    else
        log "ERROR: could not register '$target' for lifetime tracking"
    fi
}

DEFAULT_COVER="/opt/web-apps-private/copyparty/default_cover.jpg"
AUDIO_EXTS="mp3 wav aac m4a flac ogg opus wma alac aiff"

CLEANUP_FILES=()
cleanup() {
    if [[ ${#CLEANUP_FILES[@]} -gt 0 ]]; then
        rm -f "${CLEANUP_FILES[@]}"
    fi
    rm -rf "/dev/shm/copyparty-stitch-$$"
}
trap cleanup EXIT

# Copy a leading run of concat inputs into /dev/shm so the eMMC can write
# the mix without reading those tracks at the same time. The budget is
# MemAvailable minus 128 MB, also capped by free tmpfs. A file that does
# not fit entirely is left on disk, and so is everything after it.
stage_concat_ram() {
    local staged tag path
    staged=$(python3 - "$list_file" "$$" << 'PY' || true
import os, shutil, sys

list_file, pid = sys.argv[1], sys.argv[2]
BUFFER = 128 * 1024 * 1024

def mem_available():
    try:
        with open("/proc/meminfo", encoding="utf-8") as handle:
            for line in handle:
                if line.startswith("MemAvailable:"):
                    return int(line.split()[1]) * 1024
    except (OSError, ValueError, IndexError):
        return 0
    return 0

def shm_available():
    try:
        st = os.statvfs("/dev/shm")
    except OSError:
        return 0
    return st.f_bavail * st.f_frsize

def unescape(body):
    if len(body) >= 2 and body[0] == "'" and body[-1] == "'":
        return body[1:-1].replace("'\\''", "'")
    return body

override = os.environ.get("STITCH_RAM_BUDGET")
if override:
    budget = int(override)
else:
    budget = min(mem_available(), shm_available()) - BUFFER
if budget < 8 * 1024 * 1024 and not override:
    raise SystemExit(0)
try:
    lines = open(list_file, encoding="utf-8").read().splitlines()
except OSError:
    raise SystemExit(0)

paths = []
for line in lines:
    raw = line.strip()
    if raw.startswith("file "):
        paths.append(unescape(raw[5:].strip()))
    else:
        paths.append(None)

dest_dir = "/dev/shm/copyparty-stitch-%s" % pid
if os.path.isdir(dest_dir):
    shutil.rmtree(dest_dir, ignore_errors=True)
os.makedirs(dest_dir, 0o700, exist_ok=True)
used = 0
staged = []
for index, src in enumerate(paths):
    if not src or not os.path.isfile(src):
        break
    if src.startswith("/dev/shm/"):
        continue
    try:
        size = os.path.getsize(src)
    except OSError:
        break
    if size <= 0 or used + size > budget:
        break
    dest = os.path.join(dest_dir, "%04d.mp3" % index)
    try:
        shutil.copyfile(src, dest)
    except OSError:
        try:
            os.remove(dest)
        except OSError:
            pass
        break
    if os.path.getsize(dest) != size:
        try:
            os.remove(dest)
        except OSError:
            pass
        break
    paths[index] = dest
    staged.append(dest)
    used += size

if not staged:
    try:
        os.rmdir(dest_dir)
    except OSError:
        pass
    raise SystemExit(0)

with open(list_file, "w", encoding="utf-8") as handle:
    for src in paths:
        if src:
            handle.write("file '%s'\n" % src.replace("'", "'\\''"))
print("OK\t%d\t%d" % (len(staged), used))
for dest in staged:
    print("RAM\t%s" % dest)
PY
)
    [[ -n "$staged" ]] || return 0
    while IFS=$'\t' read -r tag path bytes; do
        if [[ "$tag" == "RAM" && -n "$path" ]]; then
            CLEANUP_FILES+=("$path")
        elif [[ "$tag" == "OK" && "${path:-0}" != "0" ]]; then
            log "Read ${path} tracks ($(( ${bytes:-0} / 1024 / 1024 )) MB) into RAM before writing the mix"
        fi
    done <<< "$staged"
}

convert_audio_to_avpro_mp4() {
    local src="$1"
    local dst="$2"
    local dir base tmp_out
    dir="$(dirname "$dst")"
    base="$(basename "${dst%.*}")"
    tmp_out="${dir}/.${base}.tmp.$$.mp4"
    CLEANUP_FILES+=("$tmp_out")

    if run_ffmpeg -hide_banner -loglevel error -y \
        -i "$src" \
        -map 0:a:0 -c:a copy \
        -movflags +faststart \
        "$tmp_out"; then
        mv -f "$tmp_out" "$dst"
        chown k:k "$dst" 2>/dev/null || true
        chmod 644 "$dst" 2>/dev/null || true
        register_up2k "$dst"
        log "Instant AVPro MP4 ready: '$dst'"
        return 0
    else
        log "ERROR: instant AVPro remux failed for '$src' (this codec cannot be copied into MP4)"
        rm -f "$tmp_out"
        return 1
    fi
}

convert_audio_to_full_mp4() {
    local src="$1"
    local dst="$2"
    local threads="${3:-1}"
    local art_src="${4:-$src}"
    local dir base src_name tmp_art scaled_cover tmp_out cover_img acodec
    dir="$(dirname "$dst")"
    base="$(basename "${dst%.*}")"
    src_name="$(basename "$art_src")"
    tmp_art=$(mktemp --suffix=.jpg)
    scaled_cover=$(mktemp --suffix=.jpg)
    tmp_out="${dir}/.${base}.tmp.$$.mp4"
    CLEANUP_FILES+=("$tmp_art" "$scaled_cover" "$tmp_out")

    cover_img="$DEFAULT_COVER"
    # -frames:v 1 stops after the attached picture so a long mix is not scanned.
    if [[ -f "$art_src" ]] && timeout --foreground 20 ffmpeg -hide_banner -loglevel error -y -i "$art_src" -an -c:v copy -frames:v 1 "$tmp_art" 2>/dev/null && [[ -s "$tmp_art" ]]; then
        cover_img="$tmp_art"
        log "Extracted embedded artwork for '$src_name'"
    else
        log "Using default cover plate for '$(basename "$src")'"
    fi

    # Downscale once. Looping a multi-megapixel cover through the long encode
    # re-decodes it on every frame and is what blows up RAM on this host.
    if timeout --foreground 30 ffmpeg -hide_banner -loglevel error -threads 1 -y -i "$cover_img" \
        -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,format=yuv420p,setsar=1" \
        -frames:v 1 -q:v 3 "$scaled_cover" 2>/dev/null && [[ -s "$scaled_cover" ]]; then
        cover_img="$scaled_cover"
    fi

    acodec=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$src" 2>/dev/null || echo "")

    local audio_opts=(-c:a aac -aac_coder fast -b:a 192k)
    if [[ "$acodec" == "aac" ]]; then
        log "Audio stream is already native AAC; utilising fast lossless copy"
        audio_opts=(-c:a copy)
    else
        log "Audio stream is '$acodec'; encoding to Quest-compliant AAC-LC (threads=${threads})"
    fi

    # One minute of the still, with the same H.264 settings the players
    # already accept. The long job copies those frames. A single frame
    # stretched to the whole mix is not used, because Quest and AVPro can
    # stop when the video track is one sample.
    local cover_clip audio_dur clip_dur loops wrapped
    cover_clip=$(mktemp --suffix=.mp4)
    CLEANUP_FILES+=("$cover_clip")
    wrapped=0
    if timeout --foreground 90 ffmpeg -hide_banner -loglevel error -threads 1 -y \
        -framerate 1 -loop 1 -t 60 -i "$cover_img" \
        -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,format=yuv420p,setsar=1" \
        -c:v libx264 -tune stillimage -preset ultrafast -profile:v baseline -level 4.0 -pix_fmt yuv420p -color_range tv \
        -g 600 -keyint_min 600 -an "$cover_clip" 2>/dev/null && [[ -s "$cover_clip" ]]; then
        audio_dur=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$src" 2>/dev/null || echo "")
        clip_dur=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$cover_clip" 2>/dev/null || echo "")
        loops=$(python3 -c 'import math,sys
try:
    audio=float(sys.argv[1]); clip=float(sys.argv[2])
except ValueError:
    raise SystemExit(1)
if audio<=0 or clip<=0:
    raise SystemExit(1)
print(max(0, math.ceil(audio / clip) - 1))' "$audio_dur" "$clip_dur" 2>/dev/null || echo "")
        if [[ -n "$loops" ]] && run_ffmpeg -hide_banner -loglevel error -threads "$threads" -y \
            -stream_loop "$loops" -i "$cover_clip" \
            -i "$src" \
            -map 0:v:0 -map 1:a:0 \
            -c:v copy \
            "${audio_opts[@]}" \
            -t "$audio_dur" -shortest \
            -movflags +faststart \
            "$tmp_out"; then
            wrapped=1
            log "Cover encoded once and copied for the length of the mix"
        fi
    fi

    if [[ "$wrapped" == 0 ]] && run_ffmpeg -hide_banner -loglevel error -threads "$threads" -y \
        -framerate 1 -loop 1 -i "$cover_img" \
        -i "$src" \
        -map 0:v:0 -map 1:a:0 \
        -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,format=yuv420p,setsar=1" \
        -c:v libx264 -tune stillimage -preset ultrafast -profile:v baseline -level 4.0 -pix_fmt yuv420p -color_range tv \
        "${audio_opts[@]}" \
        -shortest -fflags +shortest \
        -movflags +faststart \
        "$tmp_out"; then
        wrapped=1
        log "Cover copy was not used; encoded the still for the full mix"
    fi

    if [[ "$wrapped" == 1 ]]; then

        mv -f "$tmp_out" "$dst"
        chown k:k "$dst" 2>/dev/null || true
        chmod 644 "$dst" 2>/dev/null || true
        register_up2k "$dst"
        log "Successfully generated universal VRChat MP4: '$dst' (original audio preserved)"
        rm -f "$tmp_art" "$scaled_cover"
        return 0
    else
        log "ERROR: FFmpeg failed to wrap '$src'"
        rm -f "$tmp_art" "$scaled_cover" "$tmp_out"
        return 1
    fi
}

inherit_source_clock() {
    FILE="${SRC_FILES[0]}"
    SOURCE_AT=$(python3 - "$UP2K_DB" "$MEDIA_ROOT" "${SRC_FILES[@]}" << 'PY' || true
import os, sqlite3, sys, time
db_path, root = sys.argv[1], sys.argv[2]
sources = sys.argv[3:]
if not os.path.isfile(db_path):
    print("")
    raise SystemExit
con = sqlite3.connect(db_path, timeout=30)
try:
    chosen_at = None
    best_src = sources[-1]
    for _ in range(10):
        vals = []
        for s in sources:
            rel = os.path.relpath(os.path.dirname(s), root)
            if rel == ".":
                rel = ""
            fn = os.path.basename(s)
            row = con.execute(
                "SELECT MAX(at) FROM up WHERE rd=? AND fn=? AND at>0",
                (rel, fn),
            ).fetchone()
            if row and row[0]:
                vals.append((int(row[0]), s))
        if vals:
            chosen_at, best_src = max(vals, key=lambda x: x[0])
            break
        time.sleep(0.4)
    print(f"{chosen_at or 0}|{best_src}")
finally:
    con.close()
PY
)
    local parsed_at parsed_src
    IFS='|' read -r parsed_at parsed_src <<< "$SOURCE_AT"
    if [[ "${parsed_at:-0}" =~ ^[0-9]+$ ]] && [[ "${parsed_at:-0}" -gt 0 ]]; then
        SOURCE_AT="$parsed_at"
    else
        SOURCE_AT=""
    fi
    if [[ -n "${parsed_src:-}" ]]; then
        FILE="$parsed_src"
    fi
}

handle_stitch() {
    local b64="$1"
    local parsed
    parsed=$(python3 - "$b64" "$MEDIA_ROOT" "$AUDIO_EXTS" << 'PY'
import base64, datetime, hashlib, json, os, re, secrets, sys

b64, root, exts_raw = sys.argv[1:]
allowed_exts = set(exts_raw.split())
root_real = os.path.realpath(root)

try:
    pad = "=" * (-len(b64) % 4)
    data = json.loads(base64.urlsafe_b64decode(b64 + pad).decode("utf-8"))
except Exception as exc:
    print(f"ERR\tInvalid stitch payload: {exc}")
    raise SystemExit

mode = str(data.get("mode") or "none").lower()
if mode not in ("none", "avpro", "full"):
    mode = "none"

sort_mode = str(data.get("sort") or "natural").lower()
rel_dir = str(data.get("dir") or "").strip("/")
target_dir = os.path.realpath(os.path.join(root_real, rel_dir))
if target_dir != root_real and not target_dir.startswith(root_real + os.sep):
    print("ERR\tTarget directory outside media root")
    raise SystemExit

if not os.path.isdir(target_dir):
    print(f"ERR\tTarget directory does not exist: {target_dir}")
    raise SystemExit

raw_files = data.get("files") or []
if not isinstance(raw_files, list) or len(raw_files) < 2:
    print("ERR\tNeed at least 2 audio files to stitch")
    raise SystemExit

def natural_key(path):
    name = os.path.basename(path)
    return [int(c) if c.isdigit() else c.lower() for c in re.split(r"(\d+)", name)]

resolved = []
seen = set()
for item in raw_files:
    rel = str(item or "").lstrip("/")
    if not rel:
        continue
    abs_path = os.path.realpath(os.path.join(root_real, rel))
    if not abs_path.startswith(root_real + os.sep):
        continue
    ext = os.path.splitext(abs_path)[1].lstrip(".").lower()
    if ext not in allowed_exts:
        continue
    if abs_path not in seen:
        seen.add(abs_path)
        resolved.append(abs_path)

if len(resolved) < 2:
    print("ERR\tFewer than 2 valid audio files resolved")
    raise SystemExit

def read_choice(path, allowed, default):
    try:
        raw = open(path, encoding="utf-8").read().strip().lower()
    except OSError:
        return default
    return raw if raw in allowed else default

order_mode = str(data.get("order") or "").strip().lower()
if order_mode not in ("name", "rating"):
    order_mode = read_choice("/opt/web-apps-private/copyparty/stitch-order", ("name", "rating"), "name")
if sort_mode == "rating":
    order_mode = "rating"

floor_mode = str(data.get("floor") if "floor" in data else "").strip().lower()
if floor_mode not in ("off", "1", "2", "3", "4"):
    floor_mode = read_choice("/opt/web-apps-private/copyparty/stitch-floor", ("off", "1", "2", "3", "4"), "off")
floor_n = 0 if floor_mode == "off" else int(floor_mode)

unrated_mode = str(data.get("unrated") if "unrated" in data else "").strip().lower()
if unrated_mode not in ("keep", "skip"):
    unrated_mode = read_choice("/opt/web-apps-private/copyparty/stitch-unrated", ("keep", "skip"), "keep")

def popm_stars(path):
    """Highest ID3 star rating, or 0 when the file has none.

    Windows and Mp3tag store 1, 64, 128, 196, and 255 for one to five stars.
    """
    try:
        with open(path, "rb") as handle:
            head = handle.read(10)
            if len(head) < 10 or head[:3] != b"ID3" or head[3] not in (3, 4):
                return 0
            tag_size = ((head[6] & 0x7F) << 21) | ((head[7] & 0x7F) << 14) | ((head[8] & 0x7F) << 7) | (head[9] & 0x7F)
            blob = handle.read(min(tag_size, 1500000))
    except OSError:
        return 0
    ver = head[3]
    best = 0
    at = 0
    while at + 10 <= len(blob):
        fid = blob[at:at + 4]
        if fid == b"\x00\x00\x00\x00" or not fid.isalnum():
            break
        if ver == 4:
            size = ((blob[at + 4] & 0x7F) << 21) | ((blob[at + 5] & 0x7F) << 14) | ((blob[at + 6] & 0x7F) << 7) | (blob[at + 7] & 0x7F)
        else:
            size = int.from_bytes(blob[at + 4:at + 8], "big")
        body = blob[at + 10:at + 10 + size]
        at += 10 + size
        if fid != b"POPM" or not body:
            continue
        end = body.find(b"\x00")
        if end < 0 or end + 1 >= len(body):
            continue
        rating = body[end + 1]
        if rating > best:
            best = rating
    if best <= 0:
        return 0
    if best < 32:
        return 1
    if best < 96:
        return 2
    if best < 160:
        return 3
    if best < 224:
        return 4
    return 5

kept = []
skipped_low = 0
skipped_unrated = 0
stars_of = {}
for path in resolved:
    stars = popm_stars(path) if floor_n or unrated_mode == "skip" or order_mode == "rating" else 0
    stars_of[path] = stars
    if stars == 0 and unrated_mode == "skip":
        skipped_unrated += 1
        continue
    if stars and floor_n and stars <= floor_n:
        skipped_low += 1
        continue
    kept.append(path)
resolved = kept

def mix_token():
    # Letters and digits, skipping 0, 1, and l so the suffix is easy to read.
    alphabet = "abcdefghijkmnopqrstuvwxyz23456789"
    return "".join(secrets.choice(alphabet) for _ in range(6))

def mix_stem():
    # Leading ! sorts before letters and numbers. The suffix stops the
    # public playback link from being the date alone.
    return f"!Mix-{datetime.date.today().isoformat()}-{mix_token()}"

raw_out = os.path.basename(str(data.get("out") or "").strip())
if not raw_out:
    raw_out = mix_stem() + ".mp3"
stem = os.path.splitext(raw_out)[0].strip() or mix_stem()
stem = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "_", stem).strip(". ")
if not stem:
    stem = mix_stem()
# An open page, or an old client, may still send the guessable date name.
if re.fullmatch(r"!?mix-\d{4}-\d{2}-\d{2}(?:-\d+)?", stem, re.IGNORECASE):
    stem = mix_stem()

def collides(candidate_stem):
    if os.path.exists(os.path.join(target_dir, candidate_stem + ".mp3")):
        return True
    if os.path.exists(os.path.join(target_dir, candidate_stem + ".mp4")):
        return True
    return False

final_stem = stem
idx = 2
while collides(final_stem):
    final_stem = f"{stem}-{idx}"
    idx += 1

out_mp3 = os.path.join(target_dir, final_stem + ".mp3")
out_mp4 = os.path.join(target_dir, final_stem + ".mp4")

def left_out_note():
    parts = []
    if skipped_low:
        label = "star" if floor_n == 1 else "stars"
        parts.append(f"{skipped_low} rated {floor_n} {label} or below")
    if skipped_unrated:
        parts.append(f"{skipped_unrated} unrated")
    if not parts:
        return ""
    return "Left out " + " and ".join(parts)

if len(resolved) < 2:
    note = left_out_note()
    msg = "Need at least 2 tracks after the rating filter"
    if note:
        msg = f"{msg}. {note}"
    rel = os.path.relpath(out_mp3, root_real).replace("\\", "/").strip("/")
    if rel and ".." not in rel.split("/"):
        directory = "/tmp/copyparty-vrc-progress"
        os.makedirs(directory, 0o755, exist_ok=True)
        path = os.path.join(directory, hashlib.sha256(rel.encode("utf-8")).hexdigest() + ".json")
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump({"phase": "error", "message": msg}, handle, separators=(",", ":"))
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    print(f"ERR\t{msg}")
    raise SystemExit

if sort_mode != "preserve":
    if order_mode == "rating":
        # 5 stars first. Unrated (0) sorts after every rated track.
        resolved.sort(key=lambda path: (-stars_of.get(path, 0), natural_key(path)))
    else:
        resolved.sort(key=natural_key)

print(f"OK\t{mode}\t{out_mp3}\t{out_mp4}")
note = left_out_note()
if note:
    print(f"NOTE\t{note}")

def pref_gap(value):
    try:
        number = int(value)
    except (TypeError, ValueError):
        return None
    if number < 0 or number > 60:
        return None
    return number

def pref_lame(value):
    return {"fast": "7", "normal": "5", "best": "2"}.get(str(value or "").strip().lower())

def pref_split(value):
    return {"off": "0", "1": "1", "2": "2", "3": "3"}.get(str(value or "").strip().lower())

if "gap" in data:
    gap_choice = pref_gap(data.get("gap"))
    if gap_choice is not None:
        print(f"PREF\tgap\t{gap_choice}")
lame_choice = pref_lame(data.get("lame"))
if lame_choice:
    print(f"PREF\tlame\t{lame_choice}")
split_choice = pref_split(data.get("split"))
if split_choice:
    print(f"PREF\tsplit\t{split_choice}")
for p in resolved:
    print(f"SRC\t{p}")
PY
)

    local status_line mode out_mp3 out_mp4
    status_line=$(printf '%s\n' "$parsed" | head -n 1)
    if [[ "$status_line" == ERR* ]]; then
        log "ERROR: ${status_line#ERR$'\t'}"
        exit 0
    fi
    IFS=$'\t' read -r _ mode out_mp3 out_mp4 <<< "$status_line"

    local -a SRC_FILES=()
    local sess_gap="" sess_lame="" sess_split=""
    while IFS=$'\t' read -r kind a b; do
        if [[ "$kind" == "SRC" && -n "$a" ]]; then
            SRC_FILES+=("$a")
        elif [[ "$kind" == "PREF" ]]; then
            case "$a" in
                gap) sess_gap="$b" ;;
                lame) sess_lame="$b" ;;
                split) sess_split="$b" ;;
            esac
        elif [[ "$kind" == "NOTE" && -n "$a" ]]; then
            log "$a"
        fi
    done <<< "$parsed"

    if [[ ${#SRC_FILES[@]} -lt 2 ]]; then
        log "ERROR: stitch aborted; fewer than 2 source files"
        exit 0
    fi

    log "Stitch requested (mode=${mode}, tracks=${#SRC_FILES[@]}) -> '$out_mp3'"

    # Wait for all source uploads to finish (.PARTIAL gone)
    local src
    for src in "${SRC_FILES[@]}"; do
        if [[ ! -f "$src" ]] && ! upload_in_progress "$src"; then
            log "ERROR: stitch source missing: '$src'"
            exit 0
        fi
        if ! wait_for_finished_upload "$src"; then
            exit 0
        fi
    done

    stitch_one_group() {
    inherit_source_clock
    mkdir -p /tmp/copyparty-vrc-locks
    chmod 777 /tmp/copyparty-vrc-locks 2>/dev/null || true
    local lock_id lock_file
    lock_id=$(printf '%s' "$out_mp3" | md5sum | awk '{print $1}')
    lock_file="/tmp/copyparty-vrc-locks/${lock_id}.lock"
    exec 9>"$lock_file"
    chmod 666 "$lock_file" 2>/dev/null || true
    if ! flock -n 9; then
        log "Stitch already running for '$out_mp3'"
        return 1
    fi

    local out_dir out_base tmp_mp3 list_file
    out_dir="$(dirname "$out_mp3")"
    out_base="$(basename "${out_mp3%.*}")"
    tmp_mp3="${out_dir}/.${out_base}.tmp.$$.mp3"
    list_file=$(mktemp --suffix=.txt)
    CLEANUP_FILES+=("$tmp_mp3" "$list_file")

    # libmp3lame encodes one file on one core. -threads does not spread a
    # single MP3 across CPUs. Copy every track that is already the majority
    # MP3 shape, and re-encode only the odd ones, one file per core.
    local prep_err kind encoded copied cached target_sr target_ch workers stitch_gap
    prep_err=$(mktemp)
    CLEANUP_FILES+=("$prep_err")
    if [[ "$sess_gap" =~ ^[0-9]+$ ]]; then
        stitch_gap="$sess_gap"
    else
        stitch_gap=$(/usr/local/bin/copyparty-lifetime-policy.sh --gap 2>/dev/null || true)
    fi
    if ! [[ "$stitch_gap" =~ ^[0-9]+$ ]]; then
        stitch_gap=0
    fi
    # 7 is fast, 5 is the normal encoder, 2 is slower and a bit cleaner.
    # A stitch request can carry this browser's own choice.
    if [[ "$sess_lame" =~ ^[257]$ ]]; then
        lame_level="$sess_lame"
    else
        lame_level=$(/usr/local/bin/copyparty-lifetime-policy.sh --lame 2>/dev/null || true)
    fi
    if ! [[ "$lame_level" =~ ^[257]$ ]]; then
        lame_level=5
    fi
    # The page polls the original mix path. Chunk files use other names.
    if [[ -z "${progress_rel:-}" ]]; then
        stitch_rel=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$out_mp3" "$MEDIA_ROOT")
        progress_rel="$stitch_rel"
    else
        stitch_rel="$progress_rel"
    fi
    progress_py() {
        PROGRESS_CHUNK="${CHUNK_I:-}" \
        PROGRESS_CHUNKS="${CHUNK_N:-}" \
        PROGRESS_READY="${CHUNK_READY:-}" \
        python3 - "$@" << 'PY'
import hashlib, json, os, sys
cmd, rel = sys.argv[1], sys.argv[2]
rel = rel.replace("\\", "/").strip().strip("/")
if not rel or ".." in rel.split("/"):
    raise SystemExit(0)
directory = "/tmp/copyparty-vrc-progress"
path = os.path.join(directory, hashlib.sha256(rel.encode("utf-8")).hexdigest() + ".json")
if cmd == "clear":
    try:
        os.remove(path)
    except OSError:
        pass
    raise SystemExit(0)
phase = sys.argv[3] if len(sys.argv) > 3 else "join"
os.makedirs(directory, 0o755, exist_ok=True)
try:
    data = json.loads(open(path, encoding="utf-8").read())
except (OSError, ValueError):
    data = {}
data["phase"] = phase
chunk = os.environ.get("PROGRESS_CHUNK") or ""
chunks = os.environ.get("PROGRESS_CHUNKS") or ""
ready = os.environ.get("PROGRESS_READY") or ""
if chunk.isdigit() and chunks.isdigit():
    data["chunk"] = int(chunk)
    data["chunks"] = int(chunks)
if ready:
    data["ready"] = ready
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as handle:
    json.dump(data, handle, separators=(",", ":"))
os.chmod(tmp, 0o644)
os.replace(tmp, path)
PY
    }
    if [[ "${CHUNK_I:-1}" == "1" ]]; then
        progress_py clear "$stitch_rel" || true
    fi
    prepare_concat() {
        local force="${1:-0}"
        local prep tag path
        if ! prep=$(FORCE_REENCODE="$force" STITCH_GAP="$stitch_gap" STITCH_REL="$stitch_rel" LAME_LEVEL="$lame_level" nice -n 15 timeout --foreground 10800 \
            python3 - "$list_file" "$out_dir" "$out_base" "${SRC_FILES[@]}" << 'PY' 2>>"$prep_err"
import hashlib, json, os, shutil, subprocess, sys, threading
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed

list_file, out_dir, out_base = sys.argv[1:4]
sources = sys.argv[4:]
force = os.environ.get("FORCE_REENCODE") == "1"
stitch_rel = (os.environ.get("STITCH_REL") or "").replace("\\", "/").strip().strip("/")
try:
    gap = int(os.environ.get("STITCH_GAP") or "0")
except ValueError:
    gap = 0
gap = max(0, min(gap, 60))
lame_level = os.environ.get("LAME_LEVEL") or "5"
if lame_level not in ("2", "5", "7"):
    lame_level = "5"

progress_lock = threading.Lock()
progress_state = {
    "phase": "check",
    "done": 0,
    "total": len(sources),
    "convertDone": 0,
    "convertTotal": 0,
}

def write_progress():
    if not stitch_rel or ".." in stitch_rel.split("/"):
        return
    directory = "/tmp/copyparty-vrc-progress"
    path = os.path.join(directory, hashlib.sha256(stitch_rel.encode("utf-8")).hexdigest() + ".json")
    os.makedirs(directory, 0o755, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(progress_state, handle, separators=(",", ":"))
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)

# Layer III bitrate tables, index 0 and 15 unused. MPEG1, then MPEG2/2.5.
_L3_BR_V1 = (0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0)
_L3_BR_V2 = (0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0)

def _mp3_header(buf, at):
    """Return (sample_rate, channels, frame_bytes) for a Layer III header."""
    if at < 0 or at + 4 > len(buf):
        return None
    b0, b1, b2, b3 = buf[at], buf[at + 1], buf[at + 2], buf[at + 3]
    if b0 != 0xFF or (b1 & 0xE0) != 0xE0:
        return None
    version = (b1 >> 3) & 0x3
    layer = (b1 >> 1) & 0x3
    # Layer bits 01 are Layer III. Version 01 is reserved.
    if version == 1 or layer != 1:
        return None
    br_idx = (b2 >> 4) & 0xF
    sr_idx = (b2 >> 2) & 0x3
    pad = (b2 >> 1) & 0x1
    if br_idx in (0, 15) or sr_idx == 3 or (b3 & 0x3) == 2:
        return None
    if version == 3:
        rate = (44100, 48000, 32000)[sr_idx]
        bitrate = _L3_BR_V1[br_idx] * 1000
        frame_len = (144 * bitrate) // rate + pad
    elif version == 2:
        rate = (22050, 24000, 16000)[sr_idx]
        bitrate = _L3_BR_V2[br_idx] * 1000
        frame_len = (72 * bitrate) // rate + pad
    elif version == 0:
        rate = (11025, 12000, 8000)[sr_idx]
        bitrate = _L3_BR_V2[br_idx] * 1000
        frame_len = (72 * bitrate) // rate + pad
    else:
        return None
    if frame_len < 24:
        return None
    channels = 1 if ((b3 >> 6) & 0x3) == 3 else 2
    return rate, channels, frame_len

def mp3_header_shape(path):
    """Sample rate and channels from the first MP3 frame, or None.

    ffprobe is a large program to start on this Atom, and the stitch used
    to start it once per track. A matching MP3 only needs the frame header.
    Anything that is not a clear Layer III file returns None so the caller
    can fall back to ffprobe.
    """
    try:
        with open(path, "rb") as handle:
            prefix = handle.read(10)
            if len(prefix) >= 10 and prefix[:3] == b"ID3" and prefix[3] in (2, 3, 4):
                size = ((prefix[6] & 0x7F) << 21) | ((prefix[7] & 0x7F) << 14) | ((prefix[8] & 0x7F) << 7) | (prefix[9] & 0x7F)
                footer = 10 if prefix[5] & 0x10 else 0
                handle.seek(10 + size + footer)
            else:
                handle.seek(0)
            blob = handle.read(131072)
    except OSError:
        return None
    limit = len(blob) - 4
    at = 0
    while at < limit:
        if blob[at] != 0xFF:
            at += 1
            continue
        info = _mp3_header(blob, at)
        if not info:
            at += 1
            continue
        rate, channels, frame_len = info
        # A second valid header one frame later rejects a chance sync in a tag.
        if _mp3_header(blob, at + frame_len):
            return "mp3", str(rate), str(channels)
        at += 1
    return None

def probe(path):
    hit = mp3_header_shape(path)
    if hit:
        return hit
    proc = subprocess.run(
        [
            "ffprobe", "-v", "error", "-select_streams", "a:0",
            "-show_entries", "stream=codec_name,sample_rate,channels",
            "-of", "csv=p=0", path,
        ],
        capture_output=True, text=True,
    )
    line = ""
    for row in (proc.stdout or "").splitlines():
        if row.strip():
            line = row.strip()
            break
    parts = line.split(",")
    while len(parts) < 3:
        parts.append("")
    return parts[0], parts[1], parts[2]

probes = []
write_progress()
for index, src in enumerate(sources, 1):
    probes.append(probe(src))
    with progress_lock:
        progress_state["done"] = index
        write_progress()
shapes = [(sr, ch) for codec, sr, ch in probes if codec == "mp3" and sr and ch]
if shapes:
    counts = Counter(shapes)
    target_sr, target_ch = sorted(
        counts.items(),
        key=lambda kv: (-kv[1], 0 if kv[0][0] == "44100" else 1, kv[0][0], kv[0][1]),
    )[0][0]
else:
    target_sr, target_ch = "44100", "2"

def matches(spec):
    codec, sr, ch = spec
    return codec == "mp3" and sr == target_sr and ch == target_ch

jobs = []
finals = []
tmps = []
for i, (src, spec) in enumerate(zip(sources, probes)):
    if matches(spec) and not force:
        finals.append(src)
        continue
    dest = os.path.join(out_dir, f".{out_base}.part.{i}.{os.getpid()}.mp3")
    finals.append(dest)
    tmps.append(dest)
    jobs.append((src, dest))

# Re-encoded tracks are kept here, keyed by path, size, mtime, and the
# target rate. 500 MB, then the files unused the longest are removed.
CACHE_DIR = "/opt/web-apps-private/copyparty/encode-cache"
CACHE_MAX = 500 * 1024 * 1024
cache_lock = threading.Lock()

# Odd tracks are re-encoded near their own bitrate, not a fixed 256.
# Steps are the MPEG-1 Layer III rates. A low sample-rate target cannot
# hold the top rates, so those stop at 160. Unknown stays at 256.
MP3_STEPS = (32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320)
_kbps_cache = {}

def snap_mp3_kbps(bps):
    low = str(target_sr) in ("8000", "11025", "12000", "16000", "22050", "24000")
    ceiling = 160 if low else 320
    steps = [step for step in MP3_STEPS if step <= ceiling]
    if not bps or bps < 16000:
        return 256 if 256 in steps else steps[-1]
    kbps = bps / 1000.0
    return min(steps, key=lambda step: (abs(step - kbps), step))

def source_bps(path):
    for args in (
        ["-select_streams", "a:0", "-show_entries", "stream=bit_rate"],
        ["-show_entries", "format=bit_rate"],
    ):
        proc = subprocess.run(
            ["ffprobe", "-v", "error", *args, "-of", "default=nw=1:nk=1", path],
            capture_output=True, text=True,
        )
        raw = ""
        for line in (proc.stdout or "").splitlines():
            if line.strip():
                raw = line.strip()
                break
        if raw.isdigit() and int(raw) >= 8000:
            return int(raw)
    return 0

def bitrate_for(src):
    if src not in _kbps_cache:
        _kbps_cache[src] = snap_mp3_kbps(source_bps(src))
    return _kbps_cache[src]

def cache_file(src):
    st = os.stat(src)
    raw = "%s\0%s\0%s\0%s\0%s\0%s\0%s" % (
        os.path.abspath(src), st.st_size, getattr(st, "st_mtime_ns", int(st.st_mtime * 1e9)),
        target_sr, target_ch, str(bitrate_for(src)), lame_level,
    )
    name = hashlib.sha256(raw.encode("utf-8", "surrogateescape")).hexdigest() + ".mp3"
    return os.path.join(CACHE_DIR, name)

def cache_usable(path):
    try:
        if os.path.getsize(path) <= 0:
            return False
    except OSError:
        return False
    return mp3_header_shape(path) == ("mp3", str(target_sr), str(target_ch))

def place_cached(src, dest):
    if force:
        return False
    path = cache_file(src)
    if not cache_usable(path):
        return False
    try:
        if os.path.lexists(dest):
            os.remove(dest)
        try:
            os.link(path, dest)
        except OSError:
            shutil.copyfile(path, dest)
        os.utime(path, None)
    except OSError:
        return False
    return os.path.isfile(dest) and os.path.getsize(dest) > 0

def prune_cache():
    entries = []
    total = 0
    try:
        names = os.listdir(CACHE_DIR)
    except OSError:
        return
    for name in names:
        if not name.endswith(".mp3"):
            continue
        path = os.path.join(CACHE_DIR, name)
        try:
            st = os.stat(path)
        except OSError:
            continue
        total += st.st_size
        entries.append((st.st_mtime, path, st.st_size))
    if total <= CACHE_MAX:
        return
    entries.sort()
    for _mtime, path, size in entries:
        if total <= CACHE_MAX:
            break
        try:
            os.remove(path)
        except OSError:
            continue
        total -= size

def store_cache(src, dest):
    try:
        size = os.path.getsize(dest)
    except OSError:
        return
    if size <= 0 or size > CACHE_MAX:
        return
    path = cache_file(src)
    tmp = path + ".tmp.%s" % os.getpid()
    with cache_lock:
        try:
            os.makedirs(CACHE_DIR, 0o755, exist_ok=True)
            shutil.copyfile(dest, tmp)
            os.chmod(tmp, 0o644)
            os.replace(tmp, path)
        except OSError:
            try:
                os.remove(tmp)
            except OSError:
                pass
            return
        prune_cache()

real_jobs = []
cache_hits = 0
for src, dest in jobs:
    if place_cached(src, dest):
        cache_hits += 1
    else:
        real_jobs.append((src, dest))

def encode(job):
    src, dest = job
    proc = subprocess.run(
        [
            "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-i", src, "-vn", "-ac", target_ch, "-ar", target_sr,
            "-c:a", "libmp3lame", "-compression_level", lame_level, "-b:a", "%dk" % bitrate_for(src), dest,
        ],
        capture_output=True, text=True,
    )
    if proc.returncode != 0 or not os.path.isfile(dest) or os.path.getsize(dest) == 0:
        err = (proc.stderr or proc.stdout or "empty encode").strip().replace("\n", " ")[-400:]
        raise RuntimeError(f"{os.path.basename(src)}: {err}")
    store_cache(src, dest)
    with progress_lock:
        progress_state["convertDone"] += 1
        progress_state["done"] = (progress_state["total"] - progress_state["convertTotal"]) + progress_state["convertDone"]
        write_progress()

workers = min(len(real_jobs), os.cpu_count() or 1) if real_jobs else 0
copied_ready = len(sources) - len(real_jobs)
with progress_lock:
    progress_state["convertTotal"] = len(real_jobs)
    progress_state["convertDone"] = 0
    progress_state["done"] = copied_ready
    progress_state["phase"] = "convert" if real_jobs else "join"
    write_progress()
if real_jobs:
    with ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        futures = [pool.submit(encode, job) for job in real_jobs]
        for fut in as_completed(futures):
            fut.result()

silence = None
if gap > 0 and len(finals) >= 2:
    silence = os.path.join(out_dir, ".%s.gap.%s.mp3" % (out_base, os.getpid()))
    layout = "mono" if str(target_ch) == "1" else "stereo"
    proc = subprocess.run(
        [
            "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-f", "lavfi", "-t", str(gap),
            "-i", "anullsrc=r=%s:cl=%s" % (target_sr, layout),
            "-vn", "-ac", str(target_ch), "-ar", str(target_sr),
            "-c:a", "libmp3lame", "-compression_level", lame_level, "-b:a", "256k", silence,
        ],
        capture_output=True, text=True,
    )
    if proc.returncode != 0 or not os.path.isfile(silence) or os.path.getsize(silence) == 0:
        err = (proc.stderr or proc.stdout or "empty silence").strip().replace("\n", " ")[-400:]
        raise RuntimeError("silence: %s" % err)
    tmps.append(silence)
    spaced = []
    for i, path in enumerate(finals):
        if i:
            spaced.append(silence)
        spaced.append(path)
    finals = spaced

with open(list_file, "w", encoding="utf-8") as fh:
    for path in finals:
        fh.write("file '%s'\n" % path.replace("'", "'\\''"))

with progress_lock:
    progress_state["phase"] = "join"
    progress_state["done"] = len(sources)
    progress_state["convertDone"] = progress_state["convertTotal"]
    write_progress()

copied = len(sources) - len(jobs)
if not real_jobs:
    kind = "copy"
elif copied or cache_hits:
    kind = "partial"
else:
    kind = "reencode"
print(f"OK\t{kind}\t{len(real_jobs)}\t{copied}\t{target_sr}\t{target_ch}\t{workers}\t{cache_hits}")
for path in tmps:
    print(f"TMP\t{path}")
PY
        ); then
            return 1
        fi
        kind=""
        encoded=0
        copied=0
        cached=0
        target_sr=""
        target_ch=""
        workers=0
        while IFS=$'\t' read -r tag a b c d e f g; do
            if [[ "$tag" == "OK" ]]; then
                kind="$a"
                encoded="$b"
                copied="$c"
                target_sr="$d"
                target_ch="$e"
                workers="$f"
                cached="${g:-0}"
            elif [[ "$tag" == "TMP" && -n "$a" ]]; then
                CLEANUP_FILES+=("$a")
            fi
        done <<< "$prep"
        [[ -n "$kind" ]]
    }

    if ! prepare_concat 0; then
        progress_py phase "$stitch_rel" error || true
        detail=$(tr '\n' ' ' < "$prep_err" | tail -c 800)
        log "ERROR: failed to prepare tracks for '$out_mp3' ${detail}"
        rm -f "$tmp_mp3"
        return 1
    fi

    local gap_note="" cache_note=""
    if [[ "$stitch_gap" != "0" ]]; then
        gap_note=", ${stitch_gap}s silence between tracks"
    fi
    if [[ "${cached:-0}" != "0" ]]; then
        cache_note=", ${cached} from cache"
    fi
    if [[ "$kind" == "copy" ]]; then
        log "Stitching ${#SRC_FILES[@]} uniform MP3 tracks via fast stream copy${cache_note}${gap_note}"
    elif [[ "$kind" == "partial" ]]; then
        log "Stitching ${#SRC_FILES[@]} tracks: copying ${copied}${cache_note}, re-encoding ${encoded} odd track(s) to ${target_sr}Hz ${target_ch}ch MP3 near each file's bitrate on ${workers} core(s)${gap_note}"
    else
        log "Stitching ${#SRC_FILES[@]} tracks by re-encoding each file to ${target_sr}Hz ${target_ch}ch MP3 near each file's bitrate on ${workers} core(s), then stream copy${gap_note}"
    fi

    stage_concat_ram
    if ! run_ffmpeg -hide_banner -loglevel error -y \
        -f concat -safe 0 -i "$list_file" \
        -vn -map 0:a:0 -c:a copy "$tmp_mp3"; then
        if [[ "$kind" == "reencode" ]]; then
            log "ERROR: failed to stitch tracks into '$out_mp3'"
            rm -f "$tmp_mp3"
            return 1
        fi
        log "Stream copy concat failed; re-encoding every track in parallel"
        rm -f "$tmp_mp3"
        : > "$prep_err"
        if ! prepare_concat 1; then
            progress_py phase "$stitch_rel" error || true
            detail=$(tr '\n' ' ' < "$prep_err" | tail -c 800)
            log "ERROR: failed to re-encode tracks for '$out_mp3' ${detail}"
            rm -f "$tmp_mp3"
            return 1
        fi
        log "Re-encoding all ${#SRC_FILES[@]} tracks to ${target_sr}Hz ${target_ch}ch MP3 near each file's bitrate on ${workers} core(s)"
        stage_concat_ram
        if ! run_ffmpeg -hide_banner -loglevel error -y \
            -f concat -safe 0 -i "$list_file" \
            -vn -map 0:a:0 -c:a copy "$tmp_mp3"; then
            log "ERROR: failed to stitch tracks into '$out_mp3'"
            rm -f "$tmp_mp3"
            return 1
        fi
    fi

    mv -f "$tmp_mp3" "$out_mp3"
    chown k:k "$out_mp3" 2>/dev/null || true
    chmod 644 "$out_mp3" 2>/dev/null || true
    register_up2k "$out_mp3"
    FILE="$out_mp3"
    log "Stitched audio mix ready: '$out_mp3'"

    if [[ "$mode" == "avpro" || "$mode" == "full" ]]; then
        progress_py phase "$stitch_rel" wrap || true
    fi
    if [[ "$mode" == "avpro" ]]; then
        convert_audio_to_avpro_mp4 "$out_mp3" "$out_mp4"
    elif [[ "$mode" == "full" ]]; then
        local art_src="" probe_art
        probe_art=$(mktemp --suffix=.jpg)
        CLEANUP_FILES+=("$probe_art")
        for src in "${SRC_FILES[@]}"; do
            if timeout --foreground 10 ffmpeg -hide_banner -loglevel error -y -i "$src" -an -c:v copy -frames:v 1 "$probe_art" 2>/dev/null && [[ -s "$probe_art" ]]; then
                art_src="$src"
                break
            fi
        done
        rm -f "$probe_art"
        convert_audio_to_full_mp4 "$out_mp3" "$out_mp4" 0 "${art_src:-$out_mp3}"
    fi

    if [[ -n "${CHUNK_N:-}" && "${CHUNK_N}" != "1" ]]; then
        if [[ "$mode" == "avpro" || "$mode" == "full" ]]; then
            CHUNK_READY=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$out_mp4" "$MEDIA_ROOT")
        else
            CHUNK_READY=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$out_mp3" "$MEDIA_ROOT")
        fi
        if [[ "${CHUNK_I}" == "${CHUNK_N}" ]]; then
            progress_py phase "$stitch_rel" done || true
        else
            progress_py phase "$stitch_rel" join || true
        fi
    fi
    exec 9>&-
    return 0
    }

    # Whole tracks only. A track that would cross the limit starts the next chunk.
    if [[ "$sess_split" =~ ^[0-3]$ ]]; then
        split_hours="$sess_split"
    else
        split_hours=$(/usr/local/bin/copyparty-lifetime-policy.sh --split 2>/dev/null || echo 0)
    fi
    if ! [[ "$split_hours" =~ ^[0-3]$ ]]; then
        split_hours=0
    fi
    local chunk_plan chunk_count=1
    chunk_plan=$(mktemp)
    CLEANUP_FILES+=("$chunk_plan")
    if [[ "$split_hours" != "0" ]]; then
        chunk_count=$(python3 - "$split_hours" "$chunk_plan" "${SRC_FILES[@]}" << 'PY' || true
import os, subprocess, sys
hours = int(sys.argv[1])
out_path = sys.argv[2]
sources = sys.argv[3:]
limit = hours * 3600

def _frame_at(blob, at):
    if at < 0 or at + 4 > len(blob):
        return None
    b0, b1, b2, b3 = blob[at], blob[at + 1], blob[at + 2], blob[at + 3]
    if b0 != 0xFF or (b1 & 0xE0) != 0xE0:
        return None
    version = (b1 >> 3) & 3
    layer = (b1 >> 1) & 3
    if version == 1 or layer != 1:
        return None
    br_idx = (b2 >> 4) & 0xF
    sr_idx = (b2 >> 2) & 3
    if br_idx in (0, 15) or sr_idx == 3:
        return None
    pad = (b2 >> 1) & 1
    mono = ((b3 >> 6) & 3) == 3
    if version == 3:
        bitrate = (0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0)[br_idx] * 1000
        rate = (44100, 48000, 32000)[sr_idx]
        samples = 1152
        side = 17 if mono else 32
        frame_len = (144 * bitrate) // rate + pad
    else:
        bitrate = (0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0)[br_idx] * 1000
        rate = ((22050, 24000, 16000) if version == 2 else (11025, 12000, 8000))[sr_idx]
        samples = 576
        side = 9 if mono else 17
        frame_len = (72 * bitrate) // rate + pad
    if bitrate <= 0 or frame_len < 24:
        return None
    return bitrate, rate, samples, side, frame_len

def _vbr_seconds(blob, at, info):
    # The first frame is often a short 64 kbps Xing frame. Its bitrate is
    # not the song. The frame count in that tag is the real length.
    _bitrate, rate, samples, side, frame_len = info
    end = at + frame_len
    if end > len(blob) or rate <= 0:
        return None
    frame = blob[at:end]
    tag_at = 4 + side
    if tag_at + 12 <= len(frame) and frame[tag_at:tag_at + 4] in (b"Xing", b"Info"):
        flags = int.from_bytes(frame[tag_at + 4:tag_at + 8], "big")
        if flags & 1:
            frames = int.from_bytes(frame[tag_at + 8:tag_at + 12], "big")
            if frames > 0:
                return frames * samples / rate
    if len(frame) >= 54 and frame[36:40] == b"VBRI":
        frames = int.from_bytes(frame[50:54], "big")
        if frames > 0:
            return frames * samples / rate
    return None

def mp3_seconds(path):
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as handle:
            prefix = handle.read(10)
            start = 0
            if len(prefix) >= 10 and prefix[:3] == b"ID3" and prefix[3] in (2, 3, 4):
                tag = ((prefix[6] & 0x7F) << 21) | ((prefix[7] & 0x7F) << 14) | ((prefix[8] & 0x7F) << 7) | (prefix[9] & 0x7F)
                footer = 10 if prefix[5] & 0x10 else 0
                start = 10 + tag + footer
                handle.seek(start)
            blob = handle.read(262144)
    except OSError:
        return 0
    audio = max(0, size - start)
    rates = []
    at = 0
    limit_at = max(0, len(blob) - 4)
    while at < limit_at and len(rates) < 48:
        info = _frame_at(blob, at)
        if not info:
            at += 1
            continue
        frame_len = info[4]
        nxt = _frame_at(blob, at + frame_len)
        vbr = _vbr_seconds(blob, at, info) if not rates else None
        if not nxt and vbr is None:
            at += 1
            continue
        if vbr:
            return max(1.0, vbr)
        rates.append(info[0])
        at += frame_len
    if not rates:
        return 0
    # A leading stub frame is much smaller than the audio that follows.
    if len(rates) >= 4:
        median = sorted(rates[1:])[len(rates[1:]) // 2]
        if rates[0] * 2 < median:
            rates = rates[1:]
    average = sum(rates) / len(rates)
    if average <= 0:
        return 0
    return max(1.0, audio * 8.0 / average)

def seconds(path):
    guess = mp3_seconds(path)
    if guess:
        return guess
    proc = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", path],
        capture_output=True, text=True,
    )
    try:
        return max(1.0, float((proc.stdout or "").strip()))
    except ValueError:
        return 180.0

groups = []
current = []
acc = 0.0
for src in sources:
    dur = seconds(src)
    if current and acc + dur > limit:
        groups.append(current)
        current = [src]
        acc = dur
    else:
        current.append(src)
        acc += dur
if current:
    groups.append(current)
with open(out_path, "w", encoding="utf-8") as handle:
    for group in groups:
        handle.write("CHUNK\n")
        for src in group:
            handle.write(src + "\n")
print(len(groups))
PY
        )
    fi
    if ! [[ "${chunk_count:-1}" =~ ^[0-9]+$ ]] || [[ "${chunk_count:-1}" -lt 1 ]]; then
        chunk_count=1
    fi

    progress_rel=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$out_mp3" "$MEDIA_ROOT")
    local base_dir base_stem
    base_dir="$(dirname "$out_mp3")"
    base_stem="$(basename "${out_mp3%.*}")"

    run_chunk() {
        local n="$1"
        local stem="${base_stem}-${n}"
        local extra=2
        while [[ -e "${base_dir}/${stem}.mp3" || -e "${base_dir}/${stem}.mp4" ]]; do
            stem="${base_stem}-${n}-${extra}"
            extra=$((extra + 1))
        done
        SRC_FILES=("${group[@]}")
        out_mp3="${base_dir}/${stem}.mp3"
        out_mp4="${base_dir}/${stem}.mp4"
        CHUNK_I="$n"
        CHUNK_N="$chunk_count"
        CHUNK_READY=""
        log "Stitch chunk ${n} of ${chunk_count} (${#SRC_FILES[@]} tracks) -> '$out_mp3'"
        stitch_one_group
    }

    if [[ "$chunk_count" -le 1 ]]; then
        CHUNK_I=""
        CHUNK_N=""
        CHUNK_READY=""
        stitch_one_group || exit 0
        exit 0
    fi

    # Read every path before the first chunk runs. ffmpeg and the other
    # tools share this shell's stdin, and a short read was cutting the
    # next path from /opt/... down to t/... .
    local -a plan_lines=()
    mapfile -t plan_lines < "$chunk_plan"
    local -a group=()
    local n=0
    local line
    for line in "${plan_lines[@]}"; do
        if [[ "$line" == "CHUNK" ]]; then
            if [[ ${#group[@]} -gt 0 ]]; then
                n=$((n + 1))
                run_chunk "$n" || exit 0
                group=()
            fi
            continue
        fi
        [[ -n "$line" ]] && group+=("$line")
    done
    if [[ ${#group[@]} -gt 0 ]]; then
        n=$((n + 1))
        run_chunk "$n" || exit 0
    fi
    exit 0
}

# -------------------------------------------------------------------------
# On-demand conversion.
#   stitch-b64:<b64>       stitch multiple audio files into a single mix
#   convert:<path>         H.264 cover plus AAC, for AVPro and the Unity player
#   convert-avpro:<path>   copy the audio into an MP4, no re-encode
# convert-fast: is the same instant path.
# -------------------------------------------------------------------------
if [[ "$ARG" =~ ^stitch-b64:(.+) ]]; then
    handle_stitch "${BASH_REMATCH[1]}"
    exit 0
fi

MODE="full"
if [[ "$ARG" =~ ^(convert-avpro|convert-fast|convert):(.+) ]]; then
    KIND="${BASH_REMATCH[1]}"
    RAW_PATH="${BASH_REMATCH[2]}"
    if [[ "$KIND" != "convert" ]]; then
        MODE="avpro"
    fi
    if [[ "$RAW_PATH" != /* ]]; then
        FILE="/opt/web-apps-private/copyparty/media-drop/${RAW_PATH#/}"
    else
        FILE="$RAW_PATH"
    fi
    if [[ "$MODE" == "avpro" ]]; then
        log "On-demand instant AVPro remux requested for '$FILE'"
    else
        log "On-demand conversion requested for '$FILE' (universal PCVR & Quest, preserving original)"
    fi
else
    FILE="$ARG"
fi

DIR="$(dirname "$FILE")"
FILENAME="$(basename "$FILE")"
EXT="${FILENAME##*.}"
EXT_LOWER="$(echo "$EXT" | tr '[:upper:]' '[:lower:]')"
BASENAME="${FILENAME%.*}"
OUTFILE="${DIR}/${BASENAME}.mp4"

# Exit cleanly if source file does not exist
if [[ ! -f "$FILE" ]]; then
    exit 0
fi

# Do not process if the file is already an MP4
if [[ "$EXT_LOWER" == "mp4" ]]; then
    exit 0
fi

# -------------------------------------------------------------------------
# Audio-to-Video Wrapping Pipeline (Universal PCVR & Quest MP4)
# -------------------------------------------------------------------------
if [[ " $AUDIO_EXTS " =~ [[:space:]]${EXT_LOWER}[[:space:]] ]]; then
    if [[ "$MODE" == "avpro" ]]; then
        log "Instant AVPro remux, no re-encode: '$FILE' -> '$OUTFILE'"
    else
        log "Processing audio conversion: '$FILE' -> '$OUTFILE'"
    fi
    wait_for_finished_upload "$FILE" || exit 0
    clamp_public_clock "$FILE"
    capture_source_at

    mkdir -p /tmp/copyparty-vrc-locks
    chmod 777 /tmp/copyparty-vrc-locks 2>/dev/null || true
    lock_id=$(printf '%s' "$OUTFILE" | md5sum | awk '{print $1}')
    lock_file="/tmp/copyparty-vrc-locks/${lock_id}.lock"
    exec 9>"$lock_file"
    chmod 666 "$lock_file" 2>/dev/null || true
    if ! flock -n 9; then
        log "Conversion already running for '$OUTFILE'"
        exit 0
    fi

    # Audio-only MP4. AVPro on Quest and PC plays this. The Unity player does not.
    # The audio bytes are copied, so an hour-long MP3 finishes in about a second.
    if [[ "$MODE" == "avpro" ]]; then
        convert_audio_to_avpro_mp4 "$FILE" "$OUTFILE" || true
        exit 0
    fi

    convert_audio_to_full_mp4 "$FILE" "$OUTFILE" 1 "$FILE" || true
    exit 0
fi

# -------------------------------------------------------------------------
# Container Remux Pipeline (MKV, MOV, WEBM)
# -------------------------------------------------------------------------
VIDEO_EXTS="mkv mov webm avi"
if [[ " $VIDEO_EXTS " =~ [[:space:]]${EXT_LOWER}[[:space:]] ]]; then
    VCODEC=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$FILE" 2>/dev/null || echo "")
    ACODEC=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$FILE" 2>/dev/null || echo "")

    if [[ "$VCODEC" == "h264" ]]; then
        log "Remuxing H.264 video container '$FILE' -> '$OUTFILE'"
        clamp_public_clock "$FILE"
        capture_source_at

        AUDIO_OPTS=(-c:a copy)
        if [[ "$ACODEC" != "aac" ]]; then
            AUDIO_OPTS=(-c:a aac -aac_coder fast -b:a 192k)
        fi

        TMP_OUT="${DIR}/${BASENAME}.remux.$$.mp4"
        if run_ffmpeg -hide_banner -loglevel error -threads 1 -y \
            -i "$FILE" \
            -c:v copy "${AUDIO_OPTS[@]}" \
            -movflags +faststart \
            "$TMP_OUT"; then
            
            mv -f "$TMP_OUT" "$OUTFILE"
            chown k:k "$OUTFILE" 2>/dev/null || true
            chmod 644 "$OUTFILE" 2>/dev/null || true
            register_up2k "$OUTFILE"
            log "Successfully remuxed container to MP4: '$OUTFILE'"
        else
            log "ERROR: FFmpeg remux failed for '$FILE'"
            rm -f "$TMP_OUT"
        fi
    else
        log "Skipping remux for '$FILE': Video codec '$VCODEC' requires full re-encoding (unsupported on low-power CPU)"
    fi
    exit 0
fi
