#!/usr/bin/env bash
set -euo pipefail
umask 077

STATE_DIR="${BACKUP_STATE_DIR:-/state}"
LOCAL_DIR="${BACKUP_LOCAL_DIR:-/backups/local}"
MARKER="${STATE_DIR}/last-success.sha256"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
S3_KEY="backups/postgres/${STAMP:0:4}/${STAMP:4:2}/peykemehr-${STAMP}.dump"
TMP_DUMP="${STATE_DIR}/.upload-${STAMP}.dump"

LOCAL_ONLY=false
FORCE=false
if [ "${BACKUP_UPLOAD_S3:-true}" = "false" ] || [ "${BACKUP_UPLOAD_S3:-true}" = "0" ]; then
    LOCAL_ONLY=true
fi

for arg in "$@"; do
    case "${arg}" in
        --local-only)
            LOCAL_ONLY=true
            ;;
        --force)
            FORCE=true
            ;;
        *)
            echo "Unknown argument: ${arg}" >&2
            echo "Usage: $0 [--local-only] [--force]" >&2
            exit 2
            ;;
    esac
done

export PGHOST="${POSTGRES_HOST:-db}"
export PGPORT="${POSTGRES_PORT:-5432}"
export PGUSER="${POSTGRES_USER:?POSTGRES_USER must be set}"
export PGDATABASE="${POSTGRES_DB:?POSTGRES_DB must be set}"
export PGPASSWORD="${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set}"

log() {
    printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

mkdir -p "${STATE_DIR}"
chmod 700 "${STATE_DIR}"
trap 'rm -f "${TMP_DUMP}"' EXIT

FINGERPRINT="$(
    pg_dump --format=plain --no-owner --no-privileges \
        | sed -e '/^\\restrict /d' -e '/^\\unrestrict /d' \
        | sha256sum | awk '{print $1}'
)"
if [ "${#FINGERPRINT}" -ne 64 ]; then
    log "ERROR: invalid database fingerprint"
    exit 1
fi

if [ "${FORCE}" = "false" ] && [ -f "${MARKER}" ] && [ "$(tr -d '[:space:]' < "${MARKER}")" = "${FINGERPRINT}" ]; then
    log "no database changes since last successful backup; skipping upload"
    exit 0
fi

pg_dump --format=custom --compress=9 --no-owner --no-privileges > "${TMP_DUMP}"

SIZE="$(stat -c %s "${TMP_DUMP}")"
if [ "${SIZE}" -le 0 ]; then
    log "ERROR: pg_dump produced an empty archive"
    exit 1
fi

pg_restore --list < "${TMP_DUMP}" > /dev/null
CHECKSUM="$(sha256sum "${TMP_DUMP}" | awk '{print $1}')"

if [ "${LOCAL_ONLY}" = "true" ]; then
    mkdir -p "${LOCAL_DIR}"
    DEST="${LOCAL_DIR}/peykemehr-${STAMP}.dump"
    cp "${TMP_DUMP}" "${DEST}"
    chmod 600 "${DEST}"
    printf '%s\n' "${FINGERPRINT}" > "${MARKER}"
    chmod 600 "${MARKER}"
    log "local backup verified: ${DEST} size=${SIZE} sha256=${CHECKSUM}"
    exit 0
fi

BACKUP_FILE="${TMP_DUMP}" \
BACKUP_KEY="${S3_KEY}" \
BACKUP_SHA256="${CHECKSUM}" \
python3 - <<'PY'
import hashlib
import os

import boto3
from botocore.config import Config

path = os.environ["BACKUP_FILE"]
key = os.environ["BACKUP_KEY"]
expected = os.environ["BACKUP_SHA256"]
bucket = os.getenv("BACKUP_S3_BUCKET_NAME") or os.environ["AWS_STORAGE_BUCKET_NAME"]

with open(path, "rb") as handle:
    size = os.fstat(handle.fileno()).st_size
    digest = hashlib.sha256()
    for chunk in iter(lambda: handle.read(1024 * 1024), b""):
        digest.update(chunk)
if digest.hexdigest() != expected:
    raise SystemExit("local backup checksum mismatch")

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

with open(path, "rb") as handle:
    client.put_object(
        Bucket=bucket,
        Key=key,
        Body=handle,
        ContentType="application/octet-stream",
        Metadata={"sha256": expected},
    )

head = client.head_object(Bucket=bucket, Key=key)
if head["ContentLength"] != size:
    raise SystemExit("uploaded object size mismatch")
if head.get("Metadata", {}).get("sha256") != expected:
    raise SystemExit("uploaded object metadata checksum mismatch")

body = client.get_object(Bucket=bucket, Key=key)["Body"]
remote = hashlib.sha256()
for chunk in iter(lambda: body.read(1024 * 1024), b""):
    remote.update(chunk)
if remote.hexdigest() != expected:
    raise SystemExit("download checksum mismatch after upload")

print(f"UPLOAD_VERIFIED key={key} size={size} sha256={expected}")
PY

printf '%s\n' "${FINGERPRINT}" > "${MARKER}"
chmod 600 "${MARKER}"
log "backup uploaded and verified: ${S3_KEY} size=${SIZE} sha256=${CHECKSUM}"
