#!/usr/bin/env bash
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo 'Run as root inside the old media-stack LXC'; exit 1; }
STAMP="$(date +%Y%m%d-%H%M%S)"
DEST="/data/backups/media-stack-backup-$STAMP.tar.zst"
mkdir -p /data/backups
cd /opt/media-stack
echo 'Stopping stack for a consistent database backup...'
docker compose stop
trap 'cd /opt/media-stack && docker compose start >/dev/null 2>&1 || true' EXIT
INCLUDE=(/config /opt/media-stack /root/.config/rclone/rclone.conf /etc/systemd/system/rclone-cloud.service /etc/docker/daemon.json)
EXISTING=()
for p in "${INCLUDE[@]}"; do [[ -e "$p" ]] && EXISTING+=("${p#/}"); done
tar --zstd -cpf "$DEST" -C / "${EXISTING[@]}"
sha256sum "$DEST" > "$DEST.sha256"
echo "Created: $DEST"
echo "Checksum: $DEST.sha256"
echo 'The old stack will now be restarted.'
