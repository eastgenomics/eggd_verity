#!/usr/bin/env bash
# Launch the eggd_verity HTTP applet in the verity dev project with the newest Docker image and database archive.

set -euo pipefail

# Project holding the eggd_verity applet, image and database archives
DEV_PROJECT="project-GjQJ6gQ4JKFyzkYgvFj7kvj6"
APPLET="/eggd_verity"
IMAGE_PATTERN="verity_docker_image*.tar.gz"
DATA_PATTERN="verity_db*.tar.gz"
DATA_FOLDER="/"
IMAGE_ID=""
DATA_ID=""

usage() {
    cat <<USAGE
Usage: $(basename "$0") [-p PROJECT] [-i IMAGE_FILE_ID] [-d DATA_FILE_ID] [--path DATA_FOLDER] [-- DX_RUN_ARGS...]

Runs the ${APPLET#/} applet with the newest image ($IMAGE_PATTERN) and database
archive ($DATA_PATTERN) in the selected database folder. Images are searched
in the project root. Arguments after -- go to 'dx run'.

  -p PROJECT        DNAnexus project (default: $DEV_PROJECT)
  -i IMAGE_FILE_ID  Use this image instead of the newest one
  -d DATA_FILE_ID   Use this database archive instead of the newest one
  --path DATA_FOLDER Folder containing database archives (default: /)
  -h                Show this help
USAGE
}

while (($#)); do
    case "$1" in
        -p|-i|-d|--path)
            if (($# < 2)); then
                usage >&2
                exit 2
            fi
            case "$1" in
                -p) DEV_PROJECT="$2" ;;
                -i) IMAGE_ID="$2" ;;
                -d) DATA_ID="$2" ;;
                --path) DATA_FOLDER="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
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

dx whoami >/dev/null || { echo "Log in with 'dx login' first" >&2; exit 1; }
dx select "$DEV_PROJECT" >/dev/null

# Normalize to a project path accepted by dx find, including the project root.
DATA_FOLDER="/${DATA_FOLDER#/}"
DATA_FOLDER="${DATA_FOLDER%/}"
[[ -n "$DATA_FOLDER" ]] || DATA_FOLDER="/"
DATA_PATH="$DEV_PROJECT:${DATA_FOLDER%/}/"

# Gets the ID of the newest closed file matching a name glob in a project path.
latest_file() {
    local pattern="$1"
    local path="$2"
    dx find data --class file --state closed --path "$path" \
        --name "$pattern" --name-mode glob --verbose --json \
        | jq -r 'max_by(.describe.created) | .id // empty'
}

IMAGE_ID="${IMAGE_ID:-$(latest_file "$IMAGE_PATTERN" "$DEV_PROJECT:/")}"
DATA_ID="${DATA_ID:-$(latest_file "$DATA_PATTERN" "$DATA_PATH")}"
[[ -n "$IMAGE_ID" ]] || { echo "No $IMAGE_PATTERN found in $DEV_PROJECT" >&2; exit 1; }
[[ -n "$DATA_ID" ]] || { echo "No $DATA_PATTERN found in $DEV_PROJECT" >&2; exit 1; }

describe() { dx describe "$1" --json | jq -r '"\(.name) (\(.id), created \(.created / 1000 | todate))"'; }
echo "Image:    $(describe "$IMAGE_ID")"
echo "Database: $(describe "$DATA_ID")"

JOB_ID="$(dx run "$DEV_PROJECT:$APPLET" \
    -iimage="$IMAGE_ID" -idata="$DATA_ID" \
    --project "$DEV_PROJECT" --yes --brief "$@")"
echo "Started $JOB_ID"
echo "Watch it with: dx watch $JOB_ID"
