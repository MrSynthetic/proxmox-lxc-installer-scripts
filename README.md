# Proxmox Media Stack Migration Update

This update contains:

- A safer Proxmox installer that refuses to wipe an unspecified disk.
- Protection against silently destroying an existing LXC.
- Docker data moved to `/data/docker`.
- Current Seerr image.
- Sonarr and Radarr final library paths pointed directly at the encrypted cloud mount.
- FileFlows cloud library mounted read-only.
- Docker log rotation.
- rclone configuration checks and mount validation.
- A storage guard that pauses SABnzbd when the work disk is low.
- Export and restore scripts for Jellyfin users, watch history and all persistent service configuration.

## Important

Do not delete the old server immediately after migration. Test the new server first, then keep the old one available as rollback until the migration is confirmed.

Review all variables at the top of `install-media-stack.sh`, especially the disk, Proxmox storage, bridge, gateway and IP address.

Typical installation:

```bash
CTID=160 \
CT_IP=10.10.10.160/24 \
GW=10.10.10.1 \
BRIDGE=vmbr0 \
ROOT_STORAGE=local-lvm \
TEMPLATE_STORAGE=local \
WORK_DISK=/dev/sdb \
CONFIRM_WORK_DISK=/dev/sdb \
bash install-media-stack.sh
```

On the old LXC:

```bash
bash export-media-stack.sh
```

Copy the generated archive and `.sha256` file to the new LXC, then run:

```bash
bash restore-media-stack.sh /data/backups/media-stack-backup-YYYYMMDD-HHMMSS.tar.zst
```
