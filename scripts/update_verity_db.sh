#!/usr/bin/env bash
# Refresh the Verity SQLite database from the latest DNAnexus archive, then upload it.
# Run with the Verity virtualenv active and the dx CLI logged in.
set -euo pipefail

# Project holding the eggd_verity applet, image and database archives
DEV_PROJECT="project-GjQJ6gQ4JKFyzkYgvFj7kvj6"
CREATED_AFTER="-2w"
FOLDER="/"
PYTHON="${PYTHON:-python}"
FORCE=0

usage() {
    cat <<USAGE
Usage: $(basename "$0") [-p PROJECT] [-a CREATED_AFTER] [--path FOLDER] [--force]

Downloads the newest database archive from DNAnexus, checks it, applies schema
migrations, runs ETL, then archives and uploads the updated database.

  -p PROJECT        DNAnexus project to upload to (default: $DEV_PROJECT)
  -a CREATED_AFTER  Passed to the pipeline as --created_after (default: $CREATED_AFTER)
    --path FOLDER     Project folder for source and uploaded database archives (default: $FOLDER)
  --force           Allow replacing a larger or newer local database
  -h                Show this help

The force option does not bypass archive or SQLite integrity checks.
USAGE
}

while (($#)); do
    case "$1" in
        -p|-a|--path)
            if (($# < 2)); then
                usage >&2
                exit 2
            fi
            case "$1" in
                -p) DEV_PROJECT="$2" ;;
                -a) CREATED_AFTER="$2" ;;
                --path) FOLDER="$2" ;;
            esac
            shift 2
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ -z "$DEV_PROJECT" ]]; then
    echo "Set DEV_PROJECT in $0 or pass -p project-..." >&2
    exit 2
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_PATH="${VERITY_DB_PATH:-$REPO_ROOT/data/verity_db.sqlite3}"
case "$DB_PATH" in /*) ;; *) DB_PATH="$REPO_ROOT/$DB_PATH" ;; esac

if [[ -n "${VERITY_DATABASE_URL:-}" ]]; then
    echo "This script updates a SQLite database; unset VERITY_DATABASE_URL first." >&2
    exit 2
fi
export VERITY_DB_PATH="$DB_PATH"
export VERITY_DATABASE_URL=""

normalize_folder() {
    local folder="$1"
    [[ "$folder" == /* ]] || folder="/$folder"
    while [[ "$folder" != "/" && "$folder" == */ ]]; do
        folder="${folder%/}"
    done
    printf '%s' "$folder"
}

FOLDER="$(normalize_folder "$FOLDER")"
PROJECT_PATH="$DEV_PROJECT:${FOLDER%/}/"

for tool in dx jq tar stat; do
    command -v "$tool" >/dev/null || { echo "Required command not found: $tool" >&2; exit 1; }
done
command -v "$PYTHON" >/dev/null || { echo "Python interpreter not found: $PYTHON" >&2; exit 1; }

dx whoami >/dev/null || { echo "Log in with 'dx login' first" >&2; exit 1; }
dx select "$DEV_PROJECT" >/dev/null

echo "Finding the newest database archive in $PROJECT_PATH..."
LATEST="$(dx find data --class file --state closed --path "$PROJECT_PATH" \
    --name 'verity_db*.tar.gz' --name-mode glob --verbose --json \
    | jq -r 'max_by(.describe.created) | if . then [.id, .describe.created] | @tsv else empty end')"
if [[ -z "$LATEST" ]]; then
    echo "No closed verity_db*.tar.gz archive found in $PROJECT_PATH; refusing to initialize a new database." >&2
    exit 1
fi
IFS=$'\t' read -r SOURCE_ID SOURCE_CREATED <<< "$LATEST"
if [[ -z "$SOURCE_ID" || ! "$SOURCE_CREATED" =~ ^[0-9]+$ ]]; then
    echo "Could not determine the selected database archive ID and creation time." >&2
    exit 1
fi

SOURCE_CREATED_SECONDS=$((SOURCE_CREATED / 1000))
SOURCE_CREATED_TEXT="$(date -u -d "@$SOURCE_CREATED_SECONDS" '+%Y-%m-%d %H:%M:%S UTC')"
echo "Selected database archive: $SOURCE_ID (created $SOURCE_CREATED_TEXT)"

WORK_DIR="$(mktemp -d)"
STAGED_DB=""
cleanup() {
    rm -rf "$WORK_DIR"
    if [[ -n "$STAGED_DB" && -e "$STAGED_DB" ]]; then
        rm -f "$STAGED_DB"
    fi
}
trap cleanup EXIT

SOURCE_ARCHIVE="$WORK_DIR/source.tar.gz"
dx download "$SOURCE_ID" -o "$SOURCE_ARCHIVE"
if ! ARCHIVE_CONTENTS="$(tar -tzf "$SOURCE_ARCHIVE")"; then
    echo "Downloaded database archive is not a readable gzip tar archive." >&2
    exit 1
fi
if [[ "$ARCHIVE_CONTENTS" != "verity_db.sqlite3" ]]; then
    echo "Database archive must contain only a top-level verity_db.sqlite3; found: ${ARCHIVE_CONTENTS:-<empty>}" >&2
    exit 1
fi

CANDIDATE_DB="$WORK_DIR/verity_db.sqlite3"
tar -xOzf "$SOURCE_ARCHIVE" verity_db.sqlite3 > "$CANDIDATE_DB"
if [[ ! -s "$CANDIDATE_DB" ]]; then
    echo "Database archive contains an empty verity_db.sqlite3." >&2
    exit 1
fi

check_database() {
    "$PYTHON" - "$1" <<'PY' || return 1
import sqlite3
import sys

try:
    connection = sqlite3.connect(sys.argv[1])
    result = connection.execute("PRAGMA integrity_check").fetchone()
    connection.close()
except sqlite3.Error as error:
    print(f"SQLite integrity check failed: {error}", file=sys.stderr)
    raise SystemExit(1)

if result != ("ok",):
    print(f"SQLite integrity check failed: {result}", file=sys.stderr)
    raise SystemExit(1)
PY
}

if ! check_database "$CANDIDATE_DB"; then
    echo "Downloaded database failed SQLite integrity_check." >&2
    exit 1
fi

if [[ -e "$DB_PATH" ]]; then
    if [[ ! -f "$DB_PATH" ]]; then
        echo "Local database path is not a regular file: $DB_PATH" >&2
        exit 1
    fi

    LOCAL_SIZE="$(stat -c '%s' "$DB_PATH")"
    REMOTE_SIZE="$(stat -c '%s' "$CANDIDATE_DB")"
    LOCAL_MTIME_MS=$(( $(stat -c '%Y' "$DB_PATH") * 1000 ))
    REGRESSION=0
    if (( REMOTE_SIZE < LOCAL_SIZE )); then
        echo "Warning: downloaded database is smaller ($REMOTE_SIZE bytes) than the local database ($LOCAL_SIZE bytes)." >&2
        REGRESSION=1
    fi
    if (( LOCAL_MTIME_MS > SOURCE_CREATED )); then
        LOCAL_MTIME_TEXT="$(date -u -d "@$((LOCAL_MTIME_MS / 1000))" '+%Y-%m-%d %H:%M:%S UTC')"
        echo "Warning: local database timestamp ($LOCAL_MTIME_TEXT) is newer than the selected archive ($SOURCE_CREATED_TEXT)." >&2
        REGRESSION=1
    fi
    if (( REGRESSION && ! FORCE )); then
        echo "Refusing to replace the local database. Review the archives or rerun with --force to override these regression warnings." >&2
        exit 1
    elif (( REGRESSION )); then
        echo "Proceeding with --force; the local database will be backed up first." >&2
    fi
fi

mkdir -p "$(dirname "$DB_PATH")"
STAGED_DB="$(mktemp "${DB_PATH}.new.XXXXXX")"
cp -p "$CANDIDATE_DB" "$STAGED_DB"

BACKUP_PATH=""
if [[ -e "$DB_PATH" ]]; then
    BACKUP_PATH="${DB_PATH}.backup.$(date '+%Y%m%d_%H%M%S')"
    suffix=1
    while [[ -e "$BACKUP_PATH" ]]; do
        BACKUP_PATH="${DB_PATH}.backup.$(date '+%Y%m%d_%H%M%S').$suffix"
        ((suffix += 1))
    done
    cp -p "$DB_PATH" "$BACKUP_PATH"
    echo "Backed up local database to $BACKUP_PATH"
fi
mv -f "$STAGED_DB" "$DB_PATH"
STAGED_DB=""

echo "Applying database migrations..."
(cd "$REPO_ROOT" && "$PYTHON" -m alembic upgrade head)

echo "Running the ETL pipeline (--created_after=$CREATED_AFTER)..."
(cd "$REPO_ROOT" && "$PYTHON" -m data.pipeline --created_after="$CREATED_AFTER")

if [[ ! -f "$DB_PATH" ]]; then
    echo "Database not found at $DB_PATH" >&2
    exit 1
fi
if ! check_database "$DB_PATH"; then
    echo "Updated database failed SQLite integrity_check; previous copy is available at ${BACKUP_PATH:-<no previous local database>}." >&2
    exit 1
fi

# The date in the name is for people; run_verity.sh picks the newest by creation time.
ARCHIVE="$WORK_DIR/verity_db_$(date +%Y%m%d_%H%M).tar.gz"
mkdir -p "$WORK_DIR/upload"
cp -p "$DB_PATH" "$WORK_DIR/upload/verity_db.sqlite3"
tar -czf "$ARCHIVE" -C "$WORK_DIR/upload" verity_db.sqlite3

echo "Uploading $(basename "$ARCHIVE") to $PROJECT_PATH..."
FILE_ID="$(dx upload "$ARCHIVE" --path "$PROJECT_PATH" --brief --wait)"
echo "Uploaded database archive: $FILE_ID"
