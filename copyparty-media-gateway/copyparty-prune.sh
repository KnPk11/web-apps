#!/usr/bin/env bash
set -euo pipefail

MEDIA_DIR="/opt/media-drop"
LOG_FILE="/var/log/copyparty-vrchat.log"
RETENTION_MINUTES=1440 # 24 hours

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [Auto-Prune] $*"
    echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
    logger -t copyparty-prune "$*" 2>/dev/null || true
}

if [[ ! -d "$MEDIA_DIR" ]]; then
    exit 0
fi

# Find and prune regular files older than RETENTION_MINUTES (excluding hidden .hist)
PRUNED_COUNT=0
while IFS= read -r -d '' file; do
    if [[ "$(basename "$file")" =~ ^\. ]]; then
        continue
    fi
    AGE_HOURS=$(( ($(date +%s) - $(stat -c %Y "$file")) / 3600 ))
    log "Removing expired file ($AGE_HOURS hours old): $file"
    rm -f "$file"
    PRUNED_COUNT=$((PRUNED_COUNT + 1))
done < <(find "$MEDIA_DIR" -mindepth 1 -type f -mmin "+$RETENTION_MINUTES" -print0)

# Clean up orphaned temporary encode files older than 2 hours
while IFS= read -r -d '' tmp_file; do
    rm -f "$tmp_file"
done < <(find "$MEDIA_DIR" -maxdepth 2 -type f \( -name "*.tmp.mp4" -o -name "*.PARTIAL" \) -mmin +120 -print0)

# Clean up empty directories (excluding .hist)
find "$MEDIA_DIR" -mindepth 1 -type d -empty ! -name ".hist" -delete 2>/dev/null || true

if [[ "$PRUNED_COUNT" -gt 0 ]]; then
    log "Prune run complete: removed $PRUNED_COUNT expired file(s)."
fi
