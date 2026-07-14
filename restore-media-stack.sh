#!/usr/bin/env bash
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo 'Run as root inside the new media-stack LXC'; exit 1; }
ARCHIVE="${1:-}"
[[ -f "$ARCHIVE" ]] || { echo "Usage: $0 /data/backups/media-stack-backup-*.tar.zst"; exit 1; }
[[ -f "$ARCHIVE.sha256" ]] && sha256sum -c "$ARCHIVE.sha256"
cd /opt/media-stack
docker compose down || true
systemctl stop rclone-cloud 2>/dev/null || true
BACKUP="/data/backups/pre-restore-$(date +%Y%m%d-%H%M%S).tar.zst"
tar --zstd -cpf "$BACKUP" -C / config opt/media-stack root/.config/rclone etc/docker/daemon.json 2>/dev/null || true
tar --zstd -xpf "$ARCHIVE" -C /
chmod 600 /root/.config/rclone/rclone.conf 2>/dev/null || true
systemctl daemon-reload
systemctl restart docker
rclone lsd crypt:Media >/dev/null
systemctl enable --now rclone-cloud
for i in {1..30}; do mountpoint -q /mnt/cloud && break; sleep 2; done
mountpoint -q /mnt/cloud || { journalctl -u rclone-cloud -n 50 --no-pager; exit 1; }
cd /opt/media-stack
docker compose pull
docker compose up -d
sleep 10
/opt/media-stack/health.sh || true
echo "Restore complete. Pre-restore backup: $BACKUP"
echo 'Test users, history, libraries and requests before changing DNS.'
