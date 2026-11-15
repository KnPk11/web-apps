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
    nice -n 15 timeout --foreground 10800 ffmpeg "$@" 2>"$err_file"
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
}
trap cleanup EXIT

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

    if run_ffmpeg -hide_banner -loglevel error -threads "$threads" -y \
        -framerate 1 -loop 1 -i "$cover_img" \
        -i "$src" \
        -map 0:v:0 -map 1:a:0 \
        -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,format=yuv420p,setsar=1" \
        -c:v libx264 -tune stillimage -preset ultrafast -profile:v baseline -level 4.0 -pix_fmt yuv420p -color_range tv \
        "${audio_opts[@]}" \
        -shortest -fflags +shortest \
        -movflags +faststart \
        "$tmp_out"; then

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

handle_stitch() {
    local b64="$1"
    local parsed
    parsed=$(python3 - "$b64" "$MEDIA_ROOT" "$AUDIO_EXTS" << 'PY'
import base64, datetime, json, os, re, sys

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

if sort_mode != "preserve":
    resolved.sort(key=natural_key)

def mix_stem():
    # Leading ! sorts before letters and numbers in the file list.
    return f"!Mix-{datetime.date.today().isoformat()}"

raw_out = os.path.basename(str(data.get("out") or "").strip())
if not raw_out:
    raw_out = mix_stem() + ".mp3"
stem = os.path.splitext(raw_out)[0].strip() or mix_stem()
stem = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "_", stem).strip(". ")
if not stem:
    stem = mix_stem()
# An already-open page still sends the old automatic name.
old_auto = re.fullmatch(r"mix-(\d{4}-\d{2}-\d{2}(?:-\d+)?)", stem, re.IGNORECASE)
if old_auto:
    stem = "!Mix-" + old_auto.group(1)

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

print(f"OK\t{mode}\t{out_mp3}\t{out_mp4}")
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
    while IFS=$'\t' read -r kind path; do
        if [[ "$kind" == "SRC" && -n "$path" ]]; then
            SRC_FILES+=("$path")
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
        clamp_public_clock "$src"
    done

    # Inherit the upload clock and uploader from the most recent track in the batch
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

    mkdir -p /tmp/copyparty-vrc-locks
    chmod 777 /tmp/copyparty-vrc-locks 2>/dev/null || true
    local lock_id lock_file
    lock_id=$(printf '%s' "$out_mp3" | md5sum | awk '{print $1}')
    lock_file="/tmp/copyparty-vrc-locks/${lock_id}.lock"
    exec 9>"$lock_file"
    chmod 666 "$lock_file" 2>/dev/null || true
    if ! flock -n 9; then
        log "Stitch already running for '$out_mp3'"
        exit 0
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
    local prep_err kind encoded copied target_sr target_ch workers
    prep_err=$(mktemp)
    CLEANUP_FILES+=("$prep_err")
    prepare_concat() {
        local force="${1:-0}"
        local prep tag path
        if ! prep=$(FORCE_REENCODE="$force" nice -n 15 timeout --foreground 10800 \
            python3 - "$list_file" "$out_dir" "$out_base" "${SRC_FILES[@]}" << 'PY' 2>>"$prep_err"
import os, subprocess, sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed

list_file, out_dir, out_base = sys.argv[1:4]
sources = sys.argv[4:]
force = os.environ.get("FORCE_REENCODE") == "1"

def probe(path):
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

probes = [probe(p) for p in sources]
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

def encode(job):
    src, dest = job
    proc = subprocess.run(
        [
            "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-i", src, "-vn", "-ac", target_ch, "-ar", target_sr,
            "-c:a", "libmp3lame", "-b:a", "256k", dest,
        ],
        capture_output=True, text=True,
    )
    if proc.returncode != 0 or not os.path.isfile(dest) or os.path.getsize(dest) == 0:
        err = (proc.stderr or proc.stdout or "empty encode").strip().replace("\n", " ")[-400:]
        raise RuntimeError(f"{os.path.basename(src)}: {err}")

workers = min(len(jobs), os.cpu_count() or 1) if jobs else 0
if jobs:
    with ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        futures = [pool.submit(encode, job) for job in jobs]
        for fut in as_completed(futures):
            fut.result()

with open(list_file, "w", encoding="utf-8") as fh:
    for path in finals:
        fh.write("file '%s'\n" % path.replace("'", "'\\''"))

copied = len(sources) - len(jobs)
if not jobs:
    kind = "copy"
elif copied:
    kind = "partial"
else:
    kind = "reencode"
print(f"OK\t{kind}\t{len(jobs)}\t{copied}\t{target_sr}\t{target_ch}\t{workers}")
for path in tmps:
    print(f"TMP\t{path}")
PY
        ); then
            return 1
        fi
        kind=""
        encoded=0
        copied=0
        target_sr=""
        target_ch=""
        workers=0
        while IFS=$'\t' read -r tag a b c d e f; do
            if [[ "$tag" == "OK" ]]; then
                kind="$a"
                encoded="$b"
                copied="$c"
                target_sr="$d"
                target_ch="$e"
                workers="$f"
            elif [[ "$tag" == "TMP" && -n "$a" ]]; then
                CLEANUP_FILES+=("$a")
            fi
        done <<< "$prep"
        [[ -n "$kind" ]]
    }

    if ! prepare_concat 0; then
        detail=$(tr '\n' ' ' < "$prep_err" | tail -c 800)
        log "ERROR: failed to prepare tracks for '$out_mp3' ${detail}"
        rm -f "$tmp_mp3"
        exit 0
    fi

    if [[ "$kind" == "copy" ]]; then
        log "Stitching ${#SRC_FILES[@]} uniform MP3 tracks via fast stream copy"
    elif [[ "$kind" == "partial" ]]; then
        log "Stitching ${#SRC_FILES[@]} tracks: copying ${copied}, re-encoding ${encoded} odd track(s) to ${target_sr}Hz ${target_ch}ch 256k MP3 on ${workers} core(s)"
    else
        log "Stitching ${#SRC_FILES[@]} tracks by re-encoding each file to ${target_sr}Hz ${target_ch}ch 256k MP3 on ${workers} core(s), then stream copy"
    fi

    if ! run_ffmpeg -hide_banner -loglevel error -y \
        -f concat -safe 0 -i "$list_file" \
        -vn -map 0:a:0 -c:a copy "$tmp_mp3"; then
        if [[ "$kind" == "reencode" ]]; then
            log "ERROR: failed to stitch tracks into '$out_mp3'"
            rm -f "$tmp_mp3"
            exit 0
        fi
        log "Stream copy concat failed; re-encoding every track in parallel"
        rm -f "$tmp_mp3"
        : > "$prep_err"
        if ! prepare_concat 1; then
            detail=$(tr '\n' ' ' < "$prep_err" | tail -c 800)
            log "ERROR: failed to re-encode tracks for '$out_mp3' ${detail}"
            rm -f "$tmp_mp3"
            exit 0
        fi
        log "Re-encoding all ${#SRC_FILES[@]} tracks to ${target_sr}Hz ${target_ch}ch 256k MP3 on ${workers} core(s)"
        if ! run_ffmpeg -hide_banner -loglevel error -y \
            -f concat -safe 0 -i "$list_file" \
            -vn -map 0:a:0 -c:a copy "$tmp_mp3"; then
            log "ERROR: failed to stitch tracks into '$out_mp3'"
            rm -f "$tmp_mp3"
            exit 0
        fi
    fi

    mv -f "$tmp_mp3" "$out_mp3"
    chown k:k "$out_mp3" 2>/dev/null || true
    chmod 644 "$out_mp3" 2>/dev/null || true
    register_up2k "$out_mp3"
    FILE="$out_mp3"
    log "Stitched audio mix ready: '$out_mp3'"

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
