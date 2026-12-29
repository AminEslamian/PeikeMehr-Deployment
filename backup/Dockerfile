FROM postgres:16-alpine

RUN apk add --no-cache bash python3 tzdata \
    && (apk add --no-cache py3-boto3 \
        || (apk add --no-cache py3-pip && pip install --no-cache-dir --break-system-packages boto3))

WORKDIR /app

COPY entrypoint.sh backup-postgres.sh restore-postgres.sh /app/
RUN sed -i 's/\r$//' /app/*.sh \
    && chmod +x /app/*.sh \
    && mkdir -p /state /backups/local

ENTRYPOINT ["/app/entrypoint.sh"]
