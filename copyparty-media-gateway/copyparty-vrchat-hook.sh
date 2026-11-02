#!/usr/bin/env bash
set -euo pipefail

# Copyparty hook for VRChat media compatibility
# Converts audio files into universal H.264 / AAC MP4 video containers compatible
# with both Meta Quest and PCVR in VRChat worlds, preserving the original audio.
# Converted MP4 files remain independent and are preserved even if source audio is deleted.
# Supports:
# 1. On-demand conversion via xm hook ('convert:<path>')
# 2. Upload hook ('xau') for container remuxing

ARG="${1:-}"

if [[ -z "$ARG" ]]; then
    exit 0
fi

LOG_FILE="/var/log/copyparty-vrchat.log"
MEDIA_ROOT="/opt/media-drop"
UP2K_DB="${MEDIA_ROOT}/.hist/up2k.db"
CONF="/opt/copyparty/copyparty.conf"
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
    local matches
    [[ -e "${FILE}.PARTIAL" ]] && return 0
    [[ -e "${DIR}/.${FILENAME}.PARTIAL" ]] && return 0
    matches=$(compgen -G "${FILE}.PARTIAL-*" || true)
    [[ -n "$matches" ]] && return 0
    return 1
}

wait_for_finished_upload() {
    local waited=0
    while upload_in_progress; do
        if [[ "$waited" -eq 0 ]]; then
            log "Upload still in progress for '$FILE'; waiting until .PARTIAL is finished"
        fi
        if [[ "$waited" -ge 7200 ]]; then
            log "ERROR: timed out after 2 hours waiting for upload of '$FILE'"
            exit 0
        fi
        sleep 2
        waited=$((waited + 2))
    done
    if [[ "$waited" -gt 0 ]]; then
        log "Upload finished for '$FILE' after ${waited}s"
    fi
    if [[ ! -s "$FILE" ]]; then
        log "ERROR: '$FILE' is empty; not converting"
        exit 0
    fi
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

# -------------------------------------------------------------------------
# On-demand conversion.
#   convert:<path>         H.264 cover plus AAC, for AVPro and the Unity player
#   convert-avpro:<path>   copy the audio into an MP4, no re-encode
# convert-fast: is the same instant path.
# -------------------------------------------------------------------------
MODE="full"
if [[ "$ARG" =~ ^(convert-avpro|convert-fast|convert):(.+) ]]; then
    KIND="${BASH_REMATCH[1]}"
    RAW_PATH="${BASH_REMATCH[2]}"
    if [[ "$KIND" != "convert" ]]; then
        MODE="avpro"
    fi
    if [[ "$RAW_PATH" != /* ]]; then
        FILE="/opt/media-drop/${RAW_PATH#/}"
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

DEFAULT_COVER="/opt/copyparty/default_cover.jpg"

# -------------------------------------------------------------------------
# Audio-to-Video Wrapping Pipeline (Universal PCVR & Quest MP4)
# -------------------------------------------------------------------------
AUDIO_EXTS="mp3 wav aac m4a flac ogg opus wma alac aiff"
if [[ " $AUDIO_EXTS " =~ [[:space:]]${EXT_LOWER}[[:space:]] ]]; then
    if [[ "$MODE" == "avpro" ]]; then
        log "Instant AVPro remux, no re-encode: '$FILE' -> '$OUTFILE'"
    else
        log "Processing audio conversion: '$FILE' -> '$OUTFILE'"
    fi
    wait_for_finished_upload
    clamp_public_clock "$FILE"
    capture_source_at

    mkdir -p /tmp/copyparty-vrc-locks
    lock_id=$(printf '%s' "$OUTFILE" | md5sum | awk '{print $1}')
    exec 9>"/tmp/copyparty-vrc-locks/${lock_id}.lock"
    if ! flock -n 9; then
        log "Conversion already running for '$OUTFILE'"
        exit 0
    fi

    # Audio-only MP4. AVPro on Quest and PC plays this. The Unity player does not.
    # The audio bytes are copied, so an hour-long MP3 finishes in about a second.
    if [[ "$MODE" == "avpro" ]]; then
        TMP_OUT="${DIR}/${BASENAME}.tmp.$$.mp4"
        trap 'rm -f "$TMP_OUT"' EXIT
        if run_ffmpeg -hide_banner -loglevel error -y \
            -i "$FILE" \
            -map 0:a:0 -c:a copy \
            -movflags +faststart \
            "$TMP_OUT"; then
            mv -f "$TMP_OUT" "$OUTFILE"
            chown k:k "$OUTFILE" 2>/dev/null || true
            chmod 644 "$OUTFILE" 2>/dev/null || true
            register_up2k "$OUTFILE"
            log "Instant AVPro MP4 ready: '$OUTFILE'"
        else
            log "ERROR: instant AVPro remux failed for '$FILE' (this codec cannot be copied into MP4)"
            rm -f "$TMP_OUT"
        fi
        exit 0
    fi

    TMP_ART=$(mktemp --suffix=.jpg)
    SCALED_COVER=$(mktemp --suffix=.jpg)
    TMP_OUT="${DIR}/${BASENAME}.tmp.$$.mp4"
    trap 'rm -f "$TMP_ART" "$SCALED_COVER" "$TMP_OUT"' EXIT

    COVER_IMG="$DEFAULT_COVER"
    # -frames:v 1 stops after the attached picture so a long mix is not scanned.
    if timeout --foreground 20 ffmpeg -hide_banner -loglevel error -y -i "$FILE" -an -c:v copy -frames:v 1 "$TMP_ART" 2>/dev/null && [[ -s "$TMP_ART" ]]; then
        COVER_IMG="$TMP_ART"
        log "Extracted embedded artwork for '$FILENAME'"
    else
        log "Using default cover plate for '$FILENAME'"
    fi

    # Downscale once. Looping a multi-megapixel cover through the long encode
    # re-decodes it on every frame and is what blows up RAM on this host.
    if timeout --foreground 30 ffmpeg -hide_banner -loglevel error -threads 1 -y -i "$COVER_IMG" \
        -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,format=yuv420p,setsar=1" \
        -frames:v 1 -q:v 3 "$SCALED_COVER" 2>/dev/null && [[ -s "$SCALED_COVER" ]]; then
        COVER_IMG="$SCALED_COVER"
    fi

    # Inspect audio codec
    ACODEC=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$FILE" 2>/dev/null || echo "")

    AUDIO_OPTS=(-c:a aac -aac_coder fast -b:a 192k)
    if [[ "$ACODEC" == "aac" ]]; then
        log "Audio stream is already native AAC; utilising fast lossless copy"
        AUDIO_OPTS=(-c:a copy)
    else
        log "Audio stream is '$ACODEC'; encoding to Quest-compliant AAC-LC (one thread)"
    fi

    # -map keeps the looping cover and ignores album art inside the audio file.
    # -threads 1 matches the default speed here and drops peak RAM by about 50MB.
    # +shortest stops the 1fps cover from running past the audio.
    if run_ffmpeg -hide_banner -loglevel error -threads 1 -y \
        -framerate 1 -loop 1 -i "$COVER_IMG" \
        -i "$FILE" \
        -map 0:v:0 -map 1:a:0 \
        -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,format=yuv420p,setsar=1" \
        -c:v libx264 -tune stillimage -preset ultrafast -profile:v baseline -level 4.0 -pix_fmt yuv420p -color_range tv \
        "${AUDIO_OPTS[@]}" \
        -shortest -fflags +shortest \
        -movflags +faststart \
        "$TMP_OUT"; then

        mv -f "$TMP_OUT" "$OUTFILE"
        chown k:k "$OUTFILE" 2>/dev/null || true
        chmod 644 "$OUTFILE" 2>/dev/null || true
        register_up2k "$OUTFILE"
        log "Successfully generated universal VRChat MP4: '$OUTFILE' (original audio preserved)"
    else
        log "ERROR: FFmpeg failed to wrap '$FILE'"
        rm -f "$TMP_OUT"
    fi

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
