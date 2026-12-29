#!/usr/bin/env sh
set -eu

if [ "$#" -gt 0 ]; then
    exec "$@"
fi

CRON_SCHEDULE="${BACKUP_CRON:-0 3 * * *}"
printf '%s /app/backup-postgres.sh >> /proc/1/fd/1 2>&1\n' "${CRON_SCHEDULE}" > /etc/crontabs/root
echo "Starting backup cron daemon with schedule: ${CRON_SCHEDULE}"
exec crond -f -l 2
