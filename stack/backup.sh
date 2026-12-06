#!/bin/bash
# Nightly backup: database dumps + n8n volume + attachments + config -> restic -> Google Drive.
# Scheduled by setup.sh in /etc/cron.d/stack-backup. Run by hand before every upgrade.
set -euo pipefail
cd /opt/stack
echo "=== backup started $(date -Is) ==="

STAMP=$(date +%F)
OUT=/opt/stack/backups/$STAMP
mkdir -p "$OUT"

docker compose exec -T postgres pg_dump -U postgres -Fc vikunja > "$OUT/vikunja.dump"
docker compose exec -T postgres pg_dump -U postgres -Fc n8n > "$OUT/n8n.dump"
docker run --rm -v stack_n8n_data:/data:ro -v "$OUT":/out alpine \
  tar czf /out/n8n_data.tgz -C /data .

# RESTIC_REPOSITORY (rclone:gdrive:backups/oracle-vps) and RESTIC_PASSWORD
# shellcheck source=/dev/null
source /root/.restic-env
restic backup --tag nightly "$OUT" /opt/stack/vikunja-files /opt/stack/.env \
  /opt/stack/compose.yml /opt/stack/Caddyfile
restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune

# Local copies only for the last 3 days; the real copies live on Google Drive.
find /opt/stack/backups -mindepth 1 -maxdepth 1 -mtime +3 -exec rm -rf {} +
echo "=== backup finished $(date -Is) ==="
