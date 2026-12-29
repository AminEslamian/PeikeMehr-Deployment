# Docker Deployment & Server Migration Guide

Everything required to run Peykemehr — PostgreSQL, Django/Gunicorn backend, React/Nginx frontend, Caddy automatic HTTPS edge proxy, and scheduled PostgreSQL backups to S3 — is self-contained in `docker-compose.yml`. Switching servers is `git clone` + `.env` + `docker compose up -d --build`.

> **Safety rule:** When migrating to a new server, keep the existing server running untouched until the new server is fully verified and DNS has switched over.

---

## 1. Run Locally (Windows or Linux)

1. Copy `.env.example` to `.env`:
   ```bash
   cp .env.example .env
   ```
2. Set local-safe values in `.env`:
   - Generate random `DJANGO_SECRET_KEY` and `POSTGRES_PASSWORD`.
   - Keep `STORAGE_BACKEND=local`, `SMS_PROVIDER=mock`, `SMS_ALLOW_MOCK=True`, `BACKUP_UPLOAD_S3=false`.
   - To also test the Caddy edge proxy over HTTP:
     ```dotenv
     COMPOSE_PROFILES=edge
     CADDYFILE=./caddy/Caddyfile.local
     EDGE_BIND=127.0.0.1
     EDGE_HTTP_PORT=8088
     EDGE_HTTPS_PORT=8443
     ```
3. Build and start:
   ```bash
   docker compose up -d --build
   ```
4. Verify:
   - `docker compose ps`
   - `curl -fsS http://127.0.0.1:8080/health/` (direct to frontend Nginx)
   - `curl -fsS http://127.0.0.1:8088/health/` (through Caddy edge)
5. Test local backup/restore (never touches S3):
   ```bash
   docker compose run --rm backup /app/backup-postgres.sh --local-only
   docker compose run --rm backup /app/restore-postgres.sh --list /backups/local/<file>.dump
   ```

---

## 2. Provision a Fresh Production Server (Ubuntu 24.04)

1. **Install Docker & Compose plugin** and configure the ArvanCloud registry mirror if pulling from Iran:
   ```bash
   sudo mkdir -p /etc/docker
   sudo tee /etc/docker/daemon.json >/dev/null <<'EOF'
   {
     "registry-mirrors": ["https://docker.arvancloud.ir"],
     "live-restore": true
   }
   EOF
   sudo systemctl restart docker
   ```
2. **Allow HTTP/HTTPS/SSH** in the firewall (`22/tcp`, `80/tcp`, `443/tcp`, `443/udp` for HTTP/3). Do **not** install host Nginx or Certbot — Caddy runs inside Docker and handles TLS automatically.
3. **Clone the repository**:
   ```bash
   git clone https://github.com/AminEslamian/PeikeMehr-Deployment.git /opt/peykemehr
   cd /opt/peykemehr
   ```
4. **Create `/opt/peykemehr/.env`** (mode `600`) from `.env.example` and populate production secrets:
   - `COMPOSE_PROFILES=prod`
   - `CADDYFILE=./caddy/Caddyfile`
   - `SITE_DOMAIN=peykemehr.ir`
   - `WWW_DOMAIN=www.peykemehr.ir`
   - `EDGE_BIND=0.0.0.0`, `EDGE_HTTP_PORT=80`, `EDGE_HTTPS_PORT=443`
   - `DJANGO_DEBUG=False`
   - `DJANGO_ALLOWED_HOSTS=peykemehr.ir,www.peykemehr.ir,127.0.0.1,localhost`
   - `DJANGO_CSRF_TRUSTED_ORIGINS=https://peykemehr.ir,https://www.peykemehr.ir`
   - `DJANGO_SECURE_SSL_REDIRECT=True`
   - `DJANGO_SESSION_COOKIE_SECURE=True`
   - `DJANGO_CSRF_COOKIE_SECURE=True`
   - `DJANGO_SECURE_HSTS_SECONDS=31536000`
   - `SMS_PROVIDER=sms_ir`, `SMS_IR_API_KEY=...`, `SMS_IR_TEMPLATE_ID=...`, `SMS_ALLOW_MOCK=False`, `OTP_LOG_CODES=False`
   - `STORAGE_BACKEND=s3` and `AWS_*` ArvanCloud credentials
   - `BACKUP_CRON=0 3 * * *`, `BACKUP_UPLOAD_S3=true`
   - `POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`
5. **Pre-DNS staging check (optional):** Point `CADDYFILE=./caddy/Caddyfile.local` and open `http://<NEW_SERVER_IP>/` first to verify everything before switching DNS. Once ready for real HTTPS, switch `CADDYFILE=./caddy/Caddyfile`.
6. **Build and start the full stack**:
   ```bash
   docker compose up -d --build
   docker compose ps
   ```

---

## 3. Migrate the PostgreSQL Database (No Downtime on Old Server)

Media files already live in ArvanCloud S3 (`media-storage-v1`), so **only the PostgreSQL database (~15 MB)** needs to move.

### Option A — Restore directly from the latest verified S3 backup (recommended)
On the **new** server (after `db` is up and healthy):
```bash
cd /opt/peykemehr
# Inspect the latest backup first (read-only)
docker compose run --rm backup /app/restore-postgres.sh --list latest
# Restore it
docker compose run --rm backup /app/restore-postgres.sh --from-s3 latest --yes
# Restart backend so Django picks up any fresh schema/state cleanly
docker compose restart backend
```

### Option B — Fresh dump copied over SCP
If you want the exact latest second of data right before cutover:
1. On the **old** server (`185.211.58.13`), trigger a verified S3 backup:
   ```bash
   /opt/peykemehr/backup-postgres.sh
   ```
   (or copy a local `pg_dump --format=custom --compress=9 --no-owner --no-privileges` into `/opt/peykemehr/backups/` on the new server and run `restore-postgres.sh --from-file /backups/<file>.dump --yes`).
2. Restore on the **new** server with Option A above.

---

## 4. Pre-Cutover Verification & DNS Cutover

1. On the **new** server, verify:
   ```bash
   docker compose ps
   curl -fsS http://127.0.0.1:8080/health/
   docker compose logs --tail=50 edge backend backup
   ```
2. Update DNS `A` records for `peykemehr.ir` and `www.peykemehr.ir` to the new server's IP.
   - Caddy automatically requests and renews the Let's Encrypt certificate on first request once DNS resolves.
   - Wait for TLS to be issued and verify `curl -fsS https://peykemehr.ir/health/` and `curl -I https://www.peykemehr.ir/`.
3. Keep the old server intact for 48–72 hours as a rollback target. If anything goes wrong, point DNS back to `185.211.58.13`.
4. Once confirmed healthy on the new server, stop the old server's services cleanly (no `down -v` until you're ready to decommission).

---

## 5. Useful Operations

- **View logs:** `docker compose logs -f --tail=100 edge backend frontend backup db`
- **Run backup manually:** `docker compose exec backup /app/backup-postgres.sh --force`
- **List latest S3 backup:** `docker compose run --rm backup /app/restore-postgres.sh --list latest`
- **Update code:** `git pull && docker compose build <service> && docker compose up -d <service>`
- **Never run `docker compose down -v`** in production (it destroys `postgres_data`, `caddy_data`, and `backup_state`).
