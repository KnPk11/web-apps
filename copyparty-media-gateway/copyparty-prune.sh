#!/usr/bin/env bash
set -euo pipefail

MEDIA_DIR="/opt/web-apps-private/copyparty/media-drop"
LOG_FILE="/var/log/copyparty-vrchat.log"
CONF="/opt/web-apps-private/copyparty/copyparty.conf"
POLICY_FILE="/opt/web-apps-private/copyparty/lifetime-policy"
DB="${MEDIA_DIR}/.hist/up2k.db"
# Same rule as copyparty: a row expires when at < now - volume lifetime.
# A shorter time chosen by folder policy is stored by backdating at.
RETENTION_SECONDS=$(python3 - "$CONF" << 'PY'
import sys
life = 604800
try:
    for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
        text = line.strip()
        if not text or text.startswith("#") or text.startswith(";"):
            continue
        key, _, val = text.partition(":")
        if key.strip().lower() == "lifetime":
            life = int(val.strip())
            break
except Exception:
    pass
print(life)
PY
)

POLICY_SECONDS="$RETENTION_SECONDS"
if [[ -f "$POLICY_FILE" ]]; then
    read_pol=$(cat "$POLICY_FILE" 2>/dev/null || echo 0)
    if [[ "$read_pol" =~ ^[0-9]+$ ]] && [[ "$read_pol" -ge 60 ]] && [[ "$read_pol" -le "$RETENTION_SECONDS" ]]; then
        POLICY_SECONDS="$read_pol"
    fi
fi

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [Auto-Prune] $*"
    echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
    logger -t copyparty-prune "$*" 2>/dev/null || true
}

if [[ ! -d "$MEDIA_DIR" ]]; then
    exit 0
fi

NOW=$(date +%s)
PRUNED_COUNT=0

# Scan all regular files in MEDIA_DIR (excluding hidden files/folders like .hist)
while IFS= read -r -d '' file; do
    fname="$(basename "$file")"
    if [[ "$fname" =~ ^\. || "$file" == *"/.hist/"* ]]; then
        continue
    fi

    # Prefer the up2k upload clock. That is what honors a shorter timer chosen
    # at upload, including converted MP4s that inherited the source clock.
    # Otherwise use the later of ctime and mtime so an old client mtime does
    # not expire a new upload early.
    REL="${file#"$MEDIA_DIR"/}"
    REL_DIR="$(dirname "$REL")"
    if [[ "$REL_DIR" == "." ]]; then
        REL_DIR=""
    fi
    UP_AT=""
    if [[ -f "$DB" ]]; then
        UP_AT=$(python3 - "$DB" "$REL_DIR" "$fname" << 'PY'
import sqlite3, sys
db_path, rd, fn = sys.argv[1:]
con = sqlite3.connect(db_path, timeout=30)
try:
    row = con.execute(
        "SELECT MIN(at) FROM up WHERE rd=? AND fn=? AND at>0",
        (rd, fn),
    ).fetchone()
    print("" if not row or not row[0] else int(row[0]))
finally:
    con.close()
PY
)
    fi

    if [[ -n "$UP_AT" ]]; then
        REF_TIME=$UP_AT
        REF_KIND="upload clock"
        THRESHOLD="$RETENTION_SECONDS"
    else
        CTIME=$(stat -c %Z "$file" 2>/dev/null || echo 0)
        MTIME=$(stat -c %Y "$file" 2>/dev/null || echo 0)
        REF_TIME=$MTIME
        if [[ "$CTIME" -gt "$REF_TIME" ]]; then
            REF_TIME=$CTIME
        fi
        REF_KIND="filesystem time"
        THRESHOLD="$POLICY_SECONDS"
    fi

    AGE_SEC=$(( NOW - REF_TIME ))
    if [[ "$AGE_SEC" -ge "$THRESHOLD" ]]; then
        log "Removing expired file (${AGE_SEC}s on ${REF_KIND}, threshold ${THRESHOLD}s): $file"
        rm -f "$file"

        if [[ -f "$DB" ]]; then
            python3 - "$DB" "$REL_DIR" "$fname" << 'PY'
import sqlite3, sys
db_path, rd, fn = sys.argv[1:]
con = sqlite3.connect(db_path, timeout=30)
try:
    con.execute("DELETE FROM up WHERE rd=? AND fn=?", (rd, fn))
    con.commit()
finally:
    con.close()
PY
        fi

        PRUNED_COUNT=$((PRUNED_COUNT + 1))
    fi
done < <(find "$MEDIA_DIR" -mindepth 1 -not -path '*/.*' -type f -print0)

# Clean up orphaned temporary encode files older than 2 hours
while IFS= read -r -d '' tmp_file; do
    rm -f "$tmp_file"
done < <(find "$MEDIA_DIR" -maxdepth 2 -not -path '*/.hist/*' -type f \( -name "*.tmp.mp4" -o -name "*.tmp.*.mp4" -o -name "*.tmp.*.mp3" -o -name "*.remux.*.mp4" -o -name "*.PARTIAL" \) -mmin +120 -print0)

# Clean up empty directories (excluding .hist)
find "$MEDIA_DIR" -mindepth 1 -type d -empty -not -path '*/.hist*' -delete 2>/dev/null || true

if [[ "$PRUNED_COUNT" -gt 0 ]]; then
    log "Prune run complete: removed $PRUNED_COUNT expired file(s)."
fi
