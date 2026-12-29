#!/usr/bin/env bash
set -euo pipefail
umask 077

MODE=""
SOURCE=""
CONFIRM=false

usage() {
    cat >&2 <<'EOF'
Usage:
  restore-postgres.sh --list <local-file-or-s3-key-or-latest>
  restore-postgres.sh --from-file <path> --yes
  restore-postgres.sh --from-s3 <s3-key-or-latest> --yes
EOF
    exit 2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --list)
            [ "$#" -ge 2 ] || usage
            MODE="list"
            SOURCE="$2"
            shift 2
            ;;
        --from-file)
            [ "$#" -ge 2 ] || usage
            MODE="file"
            SOURCE="$2"
            shift 2
            ;;
        --from-s3)
            [ "$#" -ge 2 ] || usage
            MODE="s3"
            SOURCE="$2"
            shift 2
            ;;
        --yes)
            CONFIRM=true
            shift
            ;;
        *)
            usage
            ;;
    esac
done

[ -n "${MODE}" ] || usage

TMP_DUMP=""
cleanup() {
    if [ -n "${TMP_DUMP}" ] && [ -f "${TMP_DUMP}" ]; then
        rm -f "${TMP_DUMP}"
    fi
}
trap cleanup EXIT

download_from_s3() {
    local target_key="$1"
    local out_path="$2"
    BACKUP_SOURCE_KEY="${target_key}" \
    BACKUP_OUT_PATH="${out_path}" \
    python3 - <<'PY'
import hashlib
import os

import boto3
from botocore.config import Config

requested = os.environ["BACKUP_SOURCE_KEY"]
out_path = os.environ["BACKUP_OUT_PATH"]
bucket = os.getenv("BACKUP_S3_BUCKET_NAME") or os.environ["AWS_STORAGE_BUCKET_NAME"]

client = boto3.client(
    "s3",
    endpoint_url=os.environ["AWS_S3_ENDPOINT_URL"],
    region_name=os.environ["AWS_S3_REGION_NAME"],
    aws_access_key_id=os.environ["AWS_ACCESS_KEY_ID"],
    aws_secret_access_key=os.environ["AWS_SECRET_ACCESS_KEY"],
    config=Config(
        signature_version=os.getenv("AWS_S3_SIGNATURE_VERSION", "s3v4"),
        s3={"addressing_style": os.getenv("AWS_S3_ADDRESSING_STYLE", "path")},
    ),
)

if requested == "latest":
    paginator = client.get_paginator("list_objects_v2")
    objects = []
    for page in paginator.paginate(Bucket=bucket, Prefix="backups/postgres/"):
        objects.extend(page.get("Contents", []))
    if not objects:
        raise SystemExit("No PostgreSQL backups found in S3 under backups/postgres/")
    key = max(objects, key=lambda obj: obj["LastModified"])["Key"]
else:
    key = requested

head = client.head_object(Bucket=bucket, Key=key)
expected_sha = head.get("Metadata", {}).get("sha256")
expected_size = head["ContentLength"]

body = client.get_object(Bucket=bucket, Key=key)["Body"]
digest = hashlib.sha256()
received = 0
with open(out_path, "wb") as handle:
    for chunk in iter(lambda: body.read(1024 * 1024), b""):
        handle.write(chunk)
        digest.update(chunk)
        received += len(chunk)

if received != expected_size:
    raise SystemExit(f"Downloaded size mismatch for {key}: expected {expected_size}, got {received}")
if expected_sha and digest.hexdigest() != expected_sha:
    raise SystemExit(f"Downloaded checksum mismatch for {key}")

print(f"DOWNLOAD_VERIFIED key={key} size={received} sha256={digest.hexdigest()}", flush=True)
PY
}

DUMP_FILE=""
if [ "${MODE}" = "list" ]; then
    if [ -f "${SOURCE}" ]; then
        DUMP_FILE="${SOURCE}"
    else
        TMP_DUMP="$(mktemp /tmp/peykemehr-restore-XXXXXX.dump)"
        download_from_s3 "${SOURCE}" "${TMP_DUMP}"
        DUMP_FILE="${TMP_DUMP}"
    fi
    pg_restore --list < "${DUMP_FILE}"
    exit 0
fi

if [ "${CONFIRM}" != "true" ]; then
    echo "Refusing to restore database without --yes confirmation." >&2
    exit 1
fi

if [ "${MODE}" = "file" ]; then
    if [ ! -f "${SOURCE}" ]; then
        echo "Backup file not found: ${SOURCE}" >&2
        exit 1
    fi
    DUMP_FILE="${SOURCE}"
elif [ "${MODE}" = "s3" ]; then
    TMP_DUMP="$(mktemp /tmp/peykemehr-restore-XXXXXX.dump)"
    download_from_s3 "${SOURCE}" "${TMP_DUMP}"
    DUMP_FILE="${TMP_DUMP}"
fi

# Verify archive integrity before touching the database.
pg_restore --list < "${DUMP_FILE}" > /dev/null

export PGHOST="${POSTGRES_HOST:-db}"
export PGPORT="${POSTGRES_PORT:-5432}"
export PGUSER="${POSTGRES_USER:?POSTGRES_USER must be set}"
export PGDATABASE="${POSTGRES_DB:?POSTGRES_DB must be set}"
export PGPASSWORD="${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set}"

echo "Restoring ${DUMP_FILE} into ${PGDATABASE}@${PGHOST}:${PGPORT}..."
pg_restore --clean --if-exists --no-owner --no-privileges -d "${PGDATABASE}" < "${DUMP_FILE}"
echo "Restore complete."
