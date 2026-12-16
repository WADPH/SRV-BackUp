#!/bin/bash
# execute.sh -- server config backup.
#
# Two local backup modes (BACKUP_MODE):
#   archive -> full copy packed into "<BACKUP_NAME>-<DATE>.tar.gz" on every run.
#   rsync   -> incremental snapshots: every run creates a plain directory tree
#              "<BACKUP_NAME>-<DATE>/". Unchanged files are hard links to the
#              previous snapshot (rsync --link-dest), so only changed files are
#              actually copied and take space, yet every snapshot is complete.
# In both modes the last RETENTION_COUNT backups are kept.
# Then: optional rclone upload and optional BackUpTrace reporting.
#
# Every per-server setting lives in an env file (default: .env next to this
# script, see .env.example). The script itself holds no server-specific values,
# so updating it on every server is just `git pull`.
#
# Usage:
#   ./execute.sh                   # uses .env next to the script
#   ./execute.sh /path/to/file.env # uses another env file (e.g. a second profile)
#   ENV_FILE=/path/to/file.env ./execute.sh

set -e

############################################################################
# HELPERS
############################################################################

log()  { echo "[$(date '+%F %T')] $*"; }
err()  { echo "[$(date '+%F %T')] ERROR: $*" >&2; }
die()  { err "$*"; exit 1; }

# Accepts true/yes/1/on (case-insensitive) as "enabled".
is_true() {
    case "${1,,}" in
        true|yes|1|on) return 0 ;;
        *)             return 1 ;;
    esac
}

# True if the named variable is a bash array.
is_array() {
    [[ "$(declare -p "$1" 2>/dev/null)" == "declare -a"* ]]
}

# Strip trailing slashes so "/etc/ssh/" and "/etc/ssh" compare equal.
normalize_path() {
    local p="$1"
    while [[ "$p" == */ && "$p" != "/" ]]; do
        p="${p%/}"
    done
    printf '%s' "$p"
}

# Prints the exclude rule that covers the given item (exact match or parent)
# and returns 0; returns 1 if the item is not excluded.
excluded_by() {
    local item="$1" ex
    for ex in "${EXCLUDED_NORM[@]}"; do
        if [[ "$item" == "$ex" || "$item" == "$ex"/* ]]; then
            printf '%s' "$ex"
            return 0
        fi
    done
    return 1
}

# Fills the global NESTED array with the exclude rules that point inside $1.
collect_nested() {
    local item="$1" ex
    NESTED=()
    for ex in "${EXCLUDED_NORM[@]}"; do
        if [[ "$ex" == "$item"/* ]]; then
            NESTED+=("$ex")
        fi
    done
}

# Make a string safe to drop into a JSON literal. rclone errors and file paths
# are free text -- a backslash or a stray control character would otherwise
# produce a body the API rejects, and the event would be lost.
json_escape() {
    printf '%s' "$1" \
        | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
        | tr '\n\r\t' '   ' \
        | tr -d '\000-\037'
}

# mktemp wrapper: the path is removed on exit, whatever happens.
TMP_PATHS=()
cleanup() { [ "${#TMP_PATHS[@]}" -eq 0 ] || rm -rf -- "${TMP_PATHS[@]}"; }
trap cleanup EXIT

# Writes package list and system info (useful for rebuilding / debugging).
write_meta() {
    local dir="$1"
    mkdir -p "$dir"
    if command -v dpkg >/dev/null; then
        dpkg --get-selections > "$dir/packages.list" || true
    elif command -v rpm >/dev/null; then
        rpm -qa | sort > "$dir/packages.list" || true
    fi
    uname -a > "$dir/uname.txt" || true
    lsblk > "$dir/lsblk.txt" 2>/dev/null || true
}

# Copy one item into the staging dir (archive mode), preserving its full path.
# Remaining arguments are sub-paths of the item that must be left out.
copy_item() {
    local item="$1"; shift
    local ex rc=0

    if [ "$HAVE_RSYNC" = true ]; then
        # rsync skips excluded sub-paths without ever reading them, which matters
        # for big directories (thumbnails, caches). With --relative the transfer
        # root is "/", so absolute exclude patterns are anchored correctly.
        local args=(-a --relative)
        for ex in "$@"; do
            args+=(--exclude="$ex")
        done
        rsync "${args[@]}" "$item" "$STAGE_DIR/" || rc=$?
    else
        local dest="$STAGE_DIR$item"
        mkdir -p "$(dirname "$dest")"
        cp -a "$item" "$dest" || rc=$?
    fi

    # Safety net (and the only mechanism in the cp fallback): make sure no
    # excluded path survived in the staging dir.
    for ex in "$@"; do
        rm -rf -- "${STAGE_DIR:?}$ex"
    done

    return "$rc"
}

# Report an event to BackUpTrace. No-op when the integration is disabled.
# Never lets a curl failure kill the script.
report_backuptrace() {
    is_true "$BACKUPTRACE_ENABLED" || return 0

    local job_name="$1"
    local status="$2"
    local file_name="$3"
    local file_size="$4"
    local duration="$5"
    local extra_json="$6"   # must be a valid JSON object string, e.g. '{"exit_code":1}'
    local stale_after="${7:-$STALE_AFTER_HOURS}"
    local http_code

    # --max-time keeps a hung or unreachable API from stalling the backup job
    # itself, which runs from cron.
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --connect-timeout 5 --max-time 15 \
        -X POST "$BACKUPTRACE_URL" \
        -H "Content-Type: application/json" \
        -H "X-API-Key: $BACKUPTRACE_API_KEY" \
        -d "{
            \"source_name\": \"$(json_escape "$BACKUPTRACE_SOURCE_NAME")\",
            \"job_name\": \"$(json_escape "$job_name")\",
            \"status\": \"$status\",
            \"file_name\": \"$(json_escape "$file_name")\",
            \"file_size_bytes\": $file_size,
            \"duration_seconds\": $duration,
            \"stale_after_hours\": $stale_after,
            \"extra\": $extra_json
        }") || http_code="000"

    # If BackUpTrace itself is unreachable, log it but don't fail the backup.
    if [[ "$http_code" == 2* ]]; then
        log "BackUpTrace [$job_name]: reported '$status' (HTTP $http_code)"
    else
        err "BackUpTrace [$job_name]: report failed (HTTP $http_code) -- backup itself is unaffected"
    fi
}

############################################################################
# CONFIGURATION (from the env file)
############################################################################

SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
ENV_FILE="${1:-${ENV_FILE:-$SCRIPT_DIR/.env}}"

[ -f "$ENV_FILE" ] \
    || die "Env file not found: $ENV_FILE (copy .env.example to .env next to the script and fill it in)"

# shellcheck source=/dev/null
source "$ENV_FILE"

# Defaults for everything that is not server-specific. They apply when the env
# file doesn't set a variable, so an older .env keeps working after `git pull`
# brings a script with new options. Server-specific values (BACKUP_DIR,
# BACKUP_ITEMS, rclone remote, API key...) have no default and are validated below.
: "${BACKUP_MODE:=archive}"
: "${BACKUP_NAME:=services-backup}"
: "${RETENTION_COUNT:=3}"
: "${MIN_EXPECTED_SIZE:=0}"
: "${RCLONE_ENABLED:=false}"
: "${RCLONE_BIN:=$(command -v rclone || echo /usr/bin/rclone)}"
: "${RCLONE_MODE:=sync}"
: "${RCLONE_STATS_INTERVAL:=5m}"
: "${BACKUPTRACE_ENABLED:=false}"
: "${BACKUPTRACE_LOCAL_JOB:=${BACKUPTRACE_ARCHIVE_JOB:-local-archive}}"
: "${BACKUPTRACE_SYNC_JOB:=offsite-sync}"
: "${STALE_AFTER_DAYS:=2}"
declare -p EXCLUDED_ITEMS    &>/dev/null || EXCLUDED_ITEMS=()
declare -p RCLONE_FLAGS      &>/dev/null || RCLONE_FLAGS=(--checksum)
declare -p RSYNC_EXTRA_FLAGS &>/dev/null || RSYNC_EXTRA_FLAGS=()

############################################################################
# VALIDATION
############################################################################

for arr in BACKUP_ITEMS EXCLUDED_ITEMS RCLONE_FLAGS RSYNC_EXTRA_FLAGS; do
    if declare -p "$arr" &>/dev/null && ! is_array "$arr"; then
        die "$arr must be a bash array in $ENV_FILE, e.g. $arr=( \"/a\" \"/b\" )"
    fi
done

[[ "$BACKUP_MODE" == "archive" || "$BACKUP_MODE" == "rsync" ]] \
    || die "BACKUP_MODE must be 'archive' or 'rsync' (got '$BACKUP_MODE')"
[[ "$BACKUP_NAME" =~ ^[A-Za-z0-9._-]+$ ]] \
    || die "BACKUP_NAME may only contain letters, digits, '.', '_' and '-' (got '$BACKUP_NAME')"
[ -n "$BACKUP_DIR" ] || die "BACKUP_DIR is not set in $ENV_FILE"
[[ "$BACKUP_DIR" == /* ]] || die "BACKUP_DIR must be an absolute path (got '$BACKUP_DIR')"
[[ "$RETENTION_COUNT" =~ ^[0-9]+$ ]] \
    || die "RETENTION_COUNT must be a non-negative integer (got '$RETENTION_COUNT')"
[[ "$MIN_EXPECTED_SIZE" =~ ^[0-9]+$ ]] \
    || die "MIN_EXPECTED_SIZE must be a non-negative integer (got '$MIN_EXPECTED_SIZE')"
[ "${#BACKUP_ITEMS[@]}" -gt 0 ] || die "BACKUP_ITEMS is empty or not set in $ENV_FILE, nothing to back up"

for raw in "${BACKUP_ITEMS[@]}"; do
    [ -n "$raw" ] || continue
    [[ "$raw" == /* ]] || die "BACKUP_ITEMS entries must be absolute paths (got '$raw')"
    [ "$(normalize_path "$raw")" != "/" ] || die "BACKUP_ITEMS: backing up the whole '/' is not supported"
done

if command -v rsync >/dev/null; then
    HAVE_RSYNC=true
else
    HAVE_RSYNC=false
    [ "$BACKUP_MODE" != "rsync" ] || die "BACKUP_MODE=rsync but rsync is not installed"
fi

if is_true "$RCLONE_ENABLED"; then
    [ -x "$RCLONE_BIN" ] || die "RCLONE_ENABLED is on but '$RCLONE_BIN' is not executable"
    [ -n "$RCLONE_DEST" ] || die "RCLONE_ENABLED is on but RCLONE_DEST is empty"
    [[ "$RCLONE_MODE" == "sync" || "$RCLONE_MODE" == "copy" ]] \
        || die "RCLONE_MODE must be 'sync' or 'copy' (got '$RCLONE_MODE')"
fi

if is_true "$BACKUPTRACE_ENABLED"; then
    command -v curl >/dev/null || die "BACKUPTRACE_ENABLED is on but curl is not installed"
    [ -n "$BACKUPTRACE_URL" ] || die "BACKUPTRACE_ENABLED is on but BACKUPTRACE_URL is empty"
    [ -n "$BACKUPTRACE_API_KEY" ] || die "BACKUPTRACE_ENABLED is on but BACKUPTRACE_API_KEY is empty"
    [ -n "$BACKUPTRACE_SOURCE_NAME" ] || BACKUPTRACE_SOURCE_NAME=$(hostname)
    awk -v v="$STALE_AFTER_DAYS" 'BEGIN { exit !(v + 0 > 0) }' \
        || die "STALE_AFTER_DAYS must be a positive number of days (got '$STALE_AFTER_DAYS')"
    # The API takes hours; the config uses days because that's how schedules are discussed.
    STALE_AFTER_HOURS=$(awk -v d="$STALE_AFTER_DAYS" 'BEGIN { printf "%.6g", d * 24 }')
fi

# Normalized exclude list, used for all comparisons below.
EXCLUDED_NORM=()
for ex in "${EXCLUDED_ITEMS[@]}"; do
    [ -n "$ex" ] || continue
    [[ "$ex" == /* ]] || die "EXCLUDED_ITEMS entries must be absolute paths (got '$ex')"
    EXCLUDED_NORM+=("$(normalize_path "$ex")")
done

# Human-readable remote name for logs, e.g. "GoogleDrive" from "GoogleDrive:/Backups/".
RCLONE_REMOTE_LABEL="${RCLONE_DEST%%:*}"

############################################################################
# BACKUP MODES
#
# Each mode sets: LOCAL_STATUS (success|warning|failed), LOCAL_FILE_NAME,
# LOCAL_SIZE (bytes), LOCAL_EXTRA (extra JSON fields, starting with ", ")
# and LOCAL_REASON (failure reason, empty on success).
############################################################################

# Prints the existing backups of THIS backup name, oldest first:
# "<BACKUP_DIR>/<BACKUP_NAME>-<DATE><suffix>". The strict date glob keeps e.g.
# "server" from also matching "server-old-*" and skips "*.partial" leftovers.
# The date format sorts chronologically, and glob results are sorted by name.
list_backups() {
    local suffix="$1" f
    # shellcheck disable=SC2086
    for f in "$BACKUP_DIR/$BACKUP_NAME"-$DATE_GLOB$suffix; do
        if [ -e "$f" ]; then
            printf '%s\n' "$f"
        fi
    done
}

# Retention: keep the last RETENTION_COUNT backups of THIS backup name only.
apply_retention() {
    local suffix="$1" label="$2" i
    local -a all

    if [ "$RETENTION_COUNT" -eq 0 ]; then
        log "Retention disabled (RETENTION_COUNT=0)"
        return 0
    fi

    mapfile -t all < <(list_backups "$suffix")
    for (( i = 0; i < ${#all[@]} - RETENTION_COUNT; i++ )); do
        log "Retention: removing ${all[i]##*/}"
        rm -rf -- "${all[i]}"
    done
    log "Retention complete (kept last $RETENTION_COUNT '$BACKUP_NAME' $label)"
}

# Full backup: stage everything, pack into a tar.gz, keep the last N archives.
run_archive() {
    local archive item
    LOCAL_FILE_NAME="${BACKUP_NAME}-${DATE}.tar.gz"
    archive="$BACKUP_DIR/$LOCAL_FILE_NAME"

    [ "$HAVE_RSYNC" = true ] || log "rsync not found, falling back to cp (excluded sub-paths are copied, then removed)"

    STAGE_DIR=$(mktemp -d)
    TMP_PATHS+=("$STAGE_DIR")

    for item in "${SELECTED_ITEMS[@]}"; do
        collect_nested "$item"
        if copy_item "$item" "${NESTED[@]}"; then
            COUNT_COPIED=$((COUNT_COPIED + 1))
        else
            err "Failed to copy $item (backup will be marked as warning)"
            COUNT_ERRORS=$((COUNT_ERRORS + 1))
        fi
    done

    log "Saving package list and system info..."
    write_meta "$STAGE_DIR/meta"

    log "Creating archive $archive"
    LOCAL_STATUS="success"
    if ! tar -czf "$archive" -C "$STAGE_DIR" .; then
        LOCAL_STATUS="failed"
        rm -f "$archive"   # don't leave a half-written archive for retention/rclone to pick up
    fi
    rm -rf "$STAGE_DIR"

    if [ "$LOCAL_STATUS" = "success" ] && [ -f "$archive" ]; then
        LOCAL_SIZE=$(stat -c%s "$archive")
        log "Archive created: $archive ($LOCAL_SIZE bytes)"
        [ "$COUNT_ERRORS" -eq 0 ] || LOCAL_STATUS="warning"
    else
        LOCAL_STATUS="failed"
        LOCAL_REASON="tar_failed"
        LOCAL_SIZE=0
        err "Backup FAILED: tar step did not complete"
    fi
    LOCAL_EXTRA=""

    apply_retention ".tar.gz" "archives"
}

# Prints the first number on the rsync --stats line matching $2 (ERE), or 0.
rsync_stat() {
    local n
    n=$(grep -E -m1 "^$2:" "$1" | sed -E 's/^[^:]*: *([0-9,.]+).*/\1/' | tr -d ',.')
    printf '%s' "${n:-0}"
}

# Incremental backup: a new snapshot directory per run. Unchanged files are
# hard links to the previous snapshot, so only changed files are copied.
run_rsync() {
    local snap="$BACKUP_DIR/$BACKUP_NAME-$DATE"
    local work="$snap.partial"
    local prev="" item ex part parent rc=0 rsync_out rsync_err f name
    local -a args parts snaps

    LOCAL_FILE_NAME="$BACKUP_NAME-$DATE/"
    LOCAL_EXTRA=""
    LOCAL_SIZE=0

    if [ -e "$snap" ]; then
        LOCAL_STATUS="failed"
        LOCAL_REASON="snapshot_exists"
        err "Backup FAILED: $snap already exists (two runs within the same minute?)"
        return 0
    fi

    # Leftovers of interrupted runs are never used as a base, just removed.
    # shellcheck disable=SC2086
    for f in "$BACKUP_DIR/$BACKUP_NAME"-$DATE_GLOB.partial; do
        if [ -e "$f" ]; then
            log "Removing unfinished snapshot ${f##*/}"
            rm -rf -- "$f"
        fi
    done

    mapfile -t snaps < <(list_backups "")
    if [ "${#snaps[@]}" -gt 0 ]; then
        prev="${snaps[${#snaps[@]}-1]}"
    fi

    args=(-a --stats)
    if [ -n "$prev" ]; then
        args+=("--link-dest=$prev")
        log "Incremental run: unchanged files are hard-linked from ${prev##*/}"
    else
        log "No previous snapshot of '$BACKUP_NAME': this run is a full copy"
    fi
    args+=("${RSYNC_EXTRA_FLAGS[@]}")

    # Filter rules (first match wins): rsync walks "/" and these rules pick
    # exactly the backup items (plus their parent dirs) minus the exclusions.
    for ex in "${EXCLUDED_NORM[@]}"; do
        args+=("--filter=- $ex")
    done
    for item in "${SELECTED_ITEMS[@]}"; do
        IFS='/' read -ra parts <<< "${item#/}"
        parent=""
        for part in "${parts[@]:0:${#parts[@]}-1}"; do
            parent+="/$part"
            args+=("--filter=+ $parent/")
        done
        args+=("--filter=+ $item" "--filter=+ $item/***")
    done
    args+=("--filter=- *")

    rsync_out=$(mktemp); TMP_PATHS+=("$rsync_out")
    rsync_err=$(mktemp); TMP_PATHS+=("$rsync_err")

    # Written to "<name>.partial" first and renamed when done, so an
    # interrupted run never leaves a half snapshot that looks complete.
    mkdir -p "$work"
    log "Running rsync -> $snap/"
    rsync "${args[@]}" / "$work/" > "$rsync_out" 2> "$rsync_err" || rc=$?

    if [ -s "$rsync_err" ]; then
        err "rsync reported (first 50 lines):"
        head -n 50 "$rsync_err" >&2
    fi

    case "$rc" in
        0)
            LOCAL_STATUS="success"
            COUNT_COPIED=${#SELECTED_ITEMS[@]}
            ;;
        23|24)
            # 23: some files could not be read; 24: files vanished while copying.
            LOCAL_STATUS="warning"
            COUNT_COPIED=${#SELECTED_ITEMS[@]}
            COUNT_ERRORS=1
            err "rsync finished with a partial transfer (exit $rc), backup marked as warning"
            ;;
        *)
            LOCAL_STATUS="failed"
            LOCAL_REASON="rsync_failed"
            err "Backup FAILED: rsync exited with code $rc"
            rm -rf -- "$work"
            return 0
            ;;
    esac

    # System metadata. A file identical to the previous snapshot's copy is
    # hard-linked too, so unchanged metadata takes no extra space.
    log "Saving package list and system info..."
    write_meta "$work/meta"
    for f in "$work/meta"/*; do
        name="${f##*/}"
        if [ -n "$prev" ] && cmp -s "$f" "$prev/meta/$name"; then
            ln -f "$prev/meta/$name" "$f" 2>/dev/null || true
        fi
    done

    mv -- "$work" "$snap"

    local files_transferred bytes_transferred
    files_transferred=$(rsync_stat "$rsync_out" "Number of (regular )?files transferred")
    bytes_transferred=$(rsync_stat "$rsync_out" "Total transferred file size")
    LOCAL_SIZE=$(du -sb "$snap" | cut -f1)

    log "Snapshot created: $snap ($LOCAL_SIZE bytes; copied this run: $files_transferred files / $bytes_transferred bytes, the rest hard-linked)"
    LOCAL_EXTRA=", \"incremental\": $([ -n "$prev" ] && echo true || echo false), \"files_transferred\": $files_transferred, \"bytes_transferred\": $bytes_transferred, \"rsync_exit_code\": $rc"

    apply_retention "" "snapshots"
}

############################################################################
# MAIN
############################################################################

EXIT_CODE=0
DATE=$(date +%F_%H-%M)
DATE_GLOB='[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9]-[0-9][0-9]'
HOST=$(hostname)
LOCAL_REASON=""

mkdir -p "$BACKUP_DIR"

# One run per BACKUP_NAME at a time: two runs would step on each other's
# snapshots and retention.
if command -v flock >/dev/null; then
    LOCK_DIR=/run/lock
    [ -w "$LOCK_DIR" ] || LOCK_DIR=/tmp
    LOCK_FILE="$LOCK_DIR/srv-backup-$BACKUP_NAME.lock"
    exec 9>"$LOCK_FILE"
    flock -n 9 || die "Another run of '$BACKUP_NAME' is still in progress (lock: $LOCK_FILE)"
fi

log "Starting backup '$BACKUP_NAME' (mode: $BACKUP_MODE) -> $BACKUP_DIR"
log "Config: $ENV_FILE"

# The env file holds the API key: warn if group/others can read it.
ENV_PERMS=$(stat -c %a "$ENV_FILE" 2>/dev/null || echo "")
if [ -n "$ENV_PERMS" ] && [ "${ENV_PERMS: -2}" != "00" ]; then
    log "WARNING: $ENV_FILE is readable by group/others (mode $ENV_PERMS), consider: chmod 600 $ENV_FILE"
fi

if is_true "$RCLONE_ENABLED"; then
    log "Off-site upload: rclone $RCLONE_MODE -> $RCLONE_DEST"
else
    log "Off-site upload: disabled"
fi
if is_true "$BACKUPTRACE_ENABLED"; then
    log "BackUpTrace: enabled (source '$BACKUPTRACE_SOURCE_NAME', stale after ${STALE_AFTER_DAYS}d / ${STALE_AFTER_HOURS}h)"
else
    log "BackUpTrace: disabled"
fi

# Never back up the backups: if BACKUP_DIR lives inside one of the items,
# exclude it automatically.
BACKUP_DIR_NORM=$(normalize_path "$BACKUP_DIR")
for raw in "${BACKUP_ITEMS[@]}"; do
    item=$(normalize_path "$raw")
    if [[ "$BACKUP_DIR_NORM" == "$item"/* ]] && ! excluded_by "$BACKUP_DIR_NORM" >/dev/null; then
        log "Note: BACKUP_DIR is inside backup item $item, excluding it automatically"
        EXCLUDED_NORM+=("$BACKUP_DIR_NORM")
        break
    fi
done

# Warn about exclude rules that don't touch anything in BACKUP_ITEMS (likely typos).
for ex in "${EXCLUDED_NORM[@]}"; do
    matched=false
    for raw in "${BACKUP_ITEMS[@]}"; do
        item=$(normalize_path "$raw")
        if [[ "$item" == "$ex" || "$item" == "$ex"/* || "$ex" == "$item"/* ]]; then
            matched=true
            break
        fi
    done
    [ "$matched" = true ] || log "Note: exclude rule '$ex' does not match any BACKUP_ITEMS entry"
done

START_TIME=$(date +%s)
COUNT_COPIED=0
COUNT_SKIPPED=0
COUNT_EXCLUDED=0
COUNT_ERRORS=0

# --- Select the items to back up ---
SELECTED_ITEMS=()
for RAW_ITEM in "${BACKUP_ITEMS[@]}"; do
    [ -n "$RAW_ITEM" ] || continue
    ITEM=$(normalize_path "$RAW_ITEM")

    if RULE=$(excluded_by "$ITEM"); then
        log "Excluded: $ITEM (rule: $RULE)"
        COUNT_EXCLUDED=$((COUNT_EXCLUDED + 1))
        continue
    fi

    if [ ! -e "$ITEM" ]; then
        log "Skipped: $ITEM (not found)"
        COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
        continue
    fi

    SELECTED_ITEMS+=("$ITEM")
    log "Backing up $ITEM"
    collect_nested "$ITEM"
    for ex in "${NESTED[@]}"; do
        log "  Excluded inside $ITEM: $ex"
        COUNT_EXCLUDED=$((COUNT_EXCLUDED + 1))
    done
done

# --- Local backup ---
case "$BACKUP_MODE" in
    archive) run_archive ;;
    rsync)   run_rsync ;;
esac

LOCAL_DURATION=$(( $(date +%s) - START_TIME ))
log "Items: $COUNT_COPIED backed up, $COUNT_SKIPPED not found, $COUNT_EXCLUDED excluded, $COUNT_ERRORS errors"

if [ "$LOCAL_STATUS" != "failed" ] && [ "$MIN_EXPECTED_SIZE" -gt 0 ] && [ "$LOCAL_SIZE" -lt "$MIN_EXPECTED_SIZE" ]; then
    LOCAL_STATUS="warning"
    log "WARNING: backup smaller than expected ($LOCAL_SIZE < $MIN_EXPECTED_SIZE bytes)"
fi

LOCAL_JSON="{\"host\": \"$(json_escape "$HOST")\", \"mode\": \"$BACKUP_MODE\", \"items_total\": ${#BACKUP_ITEMS[@]}, \"items_copied\": $COUNT_COPIED, \"items_skipped\": $COUNT_SKIPPED, \"items_excluded\": $COUNT_EXCLUDED, \"copy_errors\": $COUNT_ERRORS$LOCAL_EXTRA"
if [ "$LOCAL_STATUS" = "failed" ]; then
    EXIT_CODE=1
    LOCAL_JSON+=", \"reason\": \"$LOCAL_REASON\""
fi
report_backuptrace "$BACKUPTRACE_LOCAL_JOB" "$LOCAL_STATUS" "$LOCAL_FILE_NAME" "$LOCAL_SIZE" "$LOCAL_DURATION" \
    "$LOCAL_JSON}"

# --- Off-site upload via rclone ---
if ! is_true "$RCLONE_ENABLED"; then
    log "Skipping rclone upload: RCLONE_ENABLED is off"
elif [ "$LOCAL_STATUS" = "failed" ]; then
    log "Skipping rclone upload: local backup step failed"
    report_backuptrace "$BACKUPTRACE_SYNC_JOB" "failed" "" "0" "0" \
        "{\"host\": \"$(json_escape "$HOST")\", \"reason\": \"skipped_due_to_local_failure\"}"
else
    # archive mode: upload BACKUP_DIR (the kept archives).
    # rsync mode: upload only the newest snapshot into one fixed remote folder.
    # A cloud remote doesn't know hard links and would store every snapshot in
    # full; this way rclone transfers just the files that changed. History
    # stays in the local snapshots.
    RCLONE_SRC="$BACKUP_DIR"
    RCLONE_DST="$RCLONE_DEST"
    if [ "$BACKUP_MODE" = "rsync" ]; then
        RCLONE_SRC="$BACKUP_DIR/$BACKUP_NAME-$DATE"
        RCLONE_DST="${RCLONE_DEST%/}/$BACKUP_NAME"
    fi

    log "Starting rclone $RCLONE_MODE $RCLONE_SRC -> $RCLONE_DST ($RCLONE_REMOTE_LABEL)..."
    SYNC_START=$(date +%s)
    RCLONE_LOG=$(mktemp); TMP_PATHS+=("$RCLONE_LOG")

    # rclone output goes straight to the log (and to a file for the error
    # report). A one-line progress summary every RCLONE_STATS_INTERVAL shows
    # that a long upload (e.g. the first one, many small files) is still moving.
    set +e
    "$RCLONE_BIN" "$RCLONE_MODE" "$RCLONE_SRC" "$RCLONE_DST" \
        --stats "$RCLONE_STATS_INTERVAL" --stats-one-line --stats-log-level NOTICE \
        "${RCLONE_FLAGS[@]}" 2>&1 | tee "$RCLONE_LOG"
    RCLONE_RC=${PIPESTATUS[0]}
    set -e
    if [ "$RCLONE_RC" -eq 0 ]; then
        SYNC_STATUS="success"
    else
        SYNC_STATUS="failed"
    fi

    SYNC_DURATION=$(( $(date +%s) - SYNC_START ))
    SYNC_EXTRA="{\"host\": \"$(json_escape "$HOST")\", \"remote\": \"$(json_escape "$RCLONE_DST")\", \"mode\": \"$RCLONE_MODE\", \"backup_mode\": \"$BACKUP_MODE\""

    if [ "$SYNC_STATUS" = "success" ]; then
        log "rclone $RCLONE_MODE completed"
        report_backuptrace "$BACKUPTRACE_SYNC_JOB" "success" "$LOCAL_FILE_NAME" "$LOCAL_SIZE" "$SYNC_DURATION" \
            "$SYNC_EXTRA}"
    else
        EXIT_CODE=1
        err "rclone $RCLONE_MODE FAILED (exit $RCLONE_RC), see its output above"
        RCLONE_ERROR=$(json_escape "$(tail -c 500 "$RCLONE_LOG")")
        report_backuptrace "$BACKUPTRACE_SYNC_JOB" "failed" "$LOCAL_FILE_NAME" "$LOCAL_SIZE" "$SYNC_DURATION" \
            "$SYNC_EXTRA, \"error\": \"$RCLONE_ERROR\"}"
    fi
fi

log "All done (exit code $EXIT_CODE)"
exit "$EXIT_CODE"
