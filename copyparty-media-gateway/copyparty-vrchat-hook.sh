#!/usr/bin/env bash
set -euo pipefail

# Copyparty hook for VRChat media compatibility
# Supports:
# 1. On-demand conversion via xm hook ('convert:<path>' or 'convert-fast:<path>')
#    with auto-deletion of original.
#    - 'convert-fast:<path>': Generates an instant stream-copied MP4 for immediate PCVR
#      playback in ~5s, then automatically encodes a Quest-compatible AAC stream in the
#      background, atomically upgrading the MP4 upon completion.
#    - 'convert:<path>': Directly encodes standard Quest-compatible AAC.
# 2. Upload hook ('xau') for container remuxing.
# 3. Post-delete hook ('xad') for companion cleanup.

ARG="${1:-}"

if [[ -z "$ARG" ]]; then
    exit 0
fi

LOG_FILE="/var/log/copyparty-vrchat.log"
log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
    logger -t copyparty-vrchat "$*" 2>/dev/null || true
}

# -------------------------------------------------------------------------
# Check for On-Demand Conversion Request: convert-fast:<path> or convert:<path>
# -------------------------------------------------------------------------
DELETE_SOURCE=false
FAST_MODE=false

if [[ "$ARG" =~ ^convert-fast:(.+) ]]; then
    RAW_PATH="${BASH_REMATCH[1]}"
    if [[ "$RAW_PATH" != /* ]]; then
        FILE="/opt/media-drop/${RAW_PATH#/}"
    else
        FILE="$RAW_PATH"
    fi
    DELETE_SOURCE=true
    FAST_MODE=true
    log "On-demand conversion requested for '$FILE' (fast-mode: true, auto-delete: true)"
elif [[ "$ARG" =~ ^convert:(.+) ]]; then
    RAW_PATH="${BASH_REMATCH[1]}"
    if [[ "$RAW_PATH" != /* ]]; then
        FILE="/opt/media-drop/${RAW_PATH#/}"
    else
        FILE="$RAW_PATH"
    fi
    DELETE_SOURCE=true
    FAST_MODE=false
    log "On-demand conversion requested for '$FILE' (fast-mode: false, auto-delete: true)"
else
    FILE="$ARG"
fi

DIR="$(dirname "$FILE")"
FILENAME="$(basename "$FILE")"
EXT="${FILENAME##*.}"
EXT_LOWER="$(echo "$EXT" | tr '[:upper:]' '[:lower:]')"
BASENAME="${FILENAME%.*}"
OUTFILE="${DIR}/${BASENAME}.mp4"

# -------------------------------------------------------------------------
# Deletion Handler (xad hook: triggered when a file is deleted from disk)
# -------------------------------------------------------------------------
if [[ ! -f "$FILE" ]]; then
    if [[ "$DELETE_SOURCE" == "false" ]]; then
        AUDIO_EXTS="mp3 wav aac m4a flac ogg opus wma alac aiff"
        if [[ " $AUDIO_EXTS " =~ [[:space:]]${EXT_LOWER}[[:space:]] ]]; then
            if [[ -f "$OUTFILE" ]]; then
                log "Source audio '$FILE' was deleted; cleaning up generated MP4: '$OUTFILE'"
                rm -f "$OUTFILE"
            fi
        fi
    fi
    exit 0
fi

# Do not process if the file is already an MP4
if [[ "$EXT_LOWER" == "mp4" ]]; then
    exit 0
fi

DEFAULT_COVER="/opt/copyparty/default_cover.jpg"

# -------------------------------------------------------------------------
# Audio-to-Video Wrapping Pipeline
# -------------------------------------------------------------------------
AUDIO_EXTS="mp3 wav aac m4a flac ogg opus wma alac aiff"
if [[ " $AUDIO_EXTS " =~ [[:space:]]${EXT_LOWER}[[:space:]] ]]; then
    log "Processing audio conversion: '$FILE' -> '$OUTFILE'"
    
    TMP_ART=$(mktemp --suffix=.jpg /tmp/cover_XXXXXX 2>/dev/null || mktemp /tmp/cover_XXXXXX.jpg)

    COVER_IMG="$DEFAULT_COVER"
    if ffmpeg -hide_banner -loglevel error -y -i "$FILE" -an -vcodec copy "$TMP_ART" 2>/dev/null && [[ -s "$TMP_ART" ]]; then
        COVER_IMG="$TMP_ART"
        log "Extracted embedded artwork for '$FILENAME'"
    else
        log "Using default cover plate for '$FILENAME'"
    fi

    # Inspect audio codec
    ACODEC=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$FILE" 2>/dev/null || echo "")

    if [[ "$ACODEC" == "aac" ]]; then
        # Already native AAC: stream-copy is already Quest-compatible and takes ~3-5s
        log "Audio stream is already native AAC; utilising fast lossless stream-copy"
        TMP_OUT="${DIR}/${BASENAME}.aac.$$.tmp.mp4"
        if nice -n 15 ffmpeg -hide_banner -loglevel error -y \
            -framerate 1 -loop 1 -i "$COVER_IMG" \
            -i "$FILE" \
            -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,setsar=1" \
            -c:v libx264 -tune stillimage -preset ultrafast -pix_fmt yuv420p \
            -c:a copy \
            -shortest -movflags +faststart \
            "$TMP_OUT"; then
            
            mv -f "$TMP_OUT" "$OUTFILE"
            chown k:k "$OUTFILE" 2>/dev/null || true
            chmod 644 "$OUTFILE" 2>/dev/null || true
            log "Successfully generated VRChat MP4 (native AAC): '$OUTFILE'"

            if [[ "$DELETE_SOURCE" == "true" ]]; then
                log "Removing original source audio: '$FILE'"
                rm -f "$FILE"
            fi
        else
            log "ERROR: FFmpeg failed to wrap '$FILE'"
            rm -f "$TMP_OUT" "$OUTFILE"
        fi
        rm -f "$TMP_ART"
        exit 0
    fi

    # Non-AAC audio format (MP3, FLAC, WAV, OGG, OPUS, etc.)
    if [[ "$FAST_MODE" == "true" ]]; then
        # Stage 1: Fast stream-copy into MP4 container (instant stream for PCVR)
        log "Stage 1: Generating fast stream-copied MP4 for '$FILE' (codec: $ACODEC)"
        TMP_FAST="${DIR}/${BASENAME}.fast.$$.tmp.mp4"
        if nice -n 10 ffmpeg -hide_banner -loglevel error -y \
            -framerate 1 -loop 1 -i "$COVER_IMG" \
            -i "$FILE" \
            -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,setsar=1" \
            -c:v libx264 -tune stillimage -preset ultrafast -pix_fmt yuv420p \
            -c:a copy \
            -shortest -movflags +faststart \
            "$TMP_FAST"; then

            mv -f "$TMP_FAST" "$OUTFILE"
            chown k:k "$OUTFILE" 2>/dev/null || true
            chmod 644 "$OUTFILE" 2>/dev/null || true
            log "Stage 1 complete: Fast stream available at '$OUTFILE' for PCVR"

            # Stage 2: Background encoding to Quest-compatible AAC (runs at lowest CPU priority)
            (
                TMP_PID="$$"
                TMP_QUEST="${DIR}/${BASENAME}.quest.${TMP_PID}.tmp.mp4"
                log "Stage 2 started: Transcoding '$FILE' to Quest-compatible AAC stream in background..."

                if nice -n 19 ffmpeg -hide_banner -loglevel error -y \
                    -framerate 1 -loop 1 -i "$COVER_IMG" \
                    -i "$FILE" \
                    -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,setsar=1" \
                    -c:v libx264 -tune stillimage -preset ultrafast -pix_fmt yuv420p \
                    -c:a aac -aac_coder fast -b:a 192k \
                    -shortest -movflags +faststart \
                    "$TMP_QUEST"; then

                    if [[ -f "$OUTFILE" && -f "$FILE" ]]; then
                        mv -f "$TMP_QUEST" "$OUTFILE"
                        chown k:k "$OUTFILE" 2>/dev/null || true
                        chmod 644 "$OUTFILE" 2>/dev/null || true
                        log "Stage 2 complete: Successfully upgraded '$OUTFILE' to Quest-compatible AAC"
                        if [[ "$DELETE_SOURCE" == "true" ]]; then
                            log "Removing original source audio: '$FILE'"
                            rm -f "$FILE"
                        fi
                    else
                        rm -f "$TMP_QUEST"
                        log "Stage 2 aborted: Target file was deleted during background encoding"
                    fi
                else
                    rm -f "$TMP_QUEST"
                    log "ERROR: Stage 2 Quest encoding failed for '$FILE'"
                fi
                rm -f "$TMP_ART"
            ) & disown
            exit 0
        else
            log "ERROR: Stage 1 fast wrapping failed for '$FILE'"
            rm -f "$TMP_FAST" "$OUTFILE" "$TMP_ART"
            exit 1
        fi
    else
        # Standard mode: Direct Quest-compatible AAC encoding
        log "Audio stream is '$ACODEC'; encoding directly to Quest-compatible AAC (fast search algorithm)"
        TMP_STD="${DIR}/${BASENAME}.std.$$.tmp.mp4"
        if nice -n 15 ffmpeg -hide_banner -loglevel error -y \
            -framerate 1 -loop 1 -i "$COVER_IMG" \
            -i "$FILE" \
            -vf "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x0f111a,setsar=1" \
            -c:v libx264 -tune stillimage -preset ultrafast -pix_fmt yuv420p \
            -c:a aac -aac_coder fast -b:a 192k \
            -shortest -movflags +faststart \
            "$TMP_STD"; then
            
            mv -f "$TMP_STD" "$OUTFILE"
            chown k:k "$OUTFILE" 2>/dev/null || true
            chmod 644 "$OUTFILE" 2>/dev/null || true
            log "Successfully generated VRChat MP4: '$OUTFILE'"

            if [[ "$DELETE_SOURCE" == "true" ]]; then
                log "Removing original source audio: '$FILE'"
                rm -f "$FILE"
            fi
        else
            log "ERROR: FFmpeg failed to wrap '$FILE'"
            rm -f "$TMP_STD" "$OUTFILE"
        fi
        rm -f "$TMP_ART"
        exit 0
    fi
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
        
        AUDIO_OPTS=(-c:a copy)
        if [[ "$ACODEC" != "aac" ]]; then
            AUDIO_OPTS=(-c:a aac -aac_coder fast -b:a 192k)
        fi

        if nice -n 15 ffmpeg -hide_banner -loglevel error -y \
            -i "$FILE" \
            -c:v copy "${AUDIO_OPTS[@]}" \
            -movflags +faststart \
            "$OUTFILE"; then
            
            chown k:k "$OUTFILE" 2>/dev/null || true
            chmod 644 "$OUTFILE" 2>/dev/null || true
            log "Successfully remuxed container to MP4: '$OUTFILE'"
            
            if [[ "$DELETE_SOURCE" == "true" ]]; then
                log "Removing original source container: '$FILE'"
                rm -f "$FILE"
            fi
        else
            log "ERROR: FFmpeg remux failed for '$FILE'"
            rm -f "$OUTFILE"
        fi
    else
        log "Skipping remux for '$FILE': Video codec '$VCODEC' requires full re-encoding (unsupported on low-power CPU)"
    fi
    exit 0
fi
