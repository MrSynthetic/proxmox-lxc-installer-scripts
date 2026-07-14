#!/usr/bin/env bash
set -Eeuo pipefail

log(){ printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
require(){ command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

[[ $EUID -eq 0 ]] || die "Run this on the Proxmox host as root."
for c in pct pveam pvesm lsblk blkid wipefs sgdisk mkfs.ext4; do require "$c"; done

CTID="${CTID:-160}"
HOSTNAME="${HOSTNAME:-media-stack}"
CT_IP="${CT_IP:-10.10.10.160/24}"
GW="${GW:-10.10.10.1}"
BRIDGE="${BRIDGE:-vmbr0}"
ROOT_STORAGE="${ROOT_STORAGE:-local-lvm}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
ROOT_SIZE="${ROOT_SIZE:-50}"
MEMORY="${MEMORY:-4096}"
CORES="${CORES:-4}"
WORK_DISK="${WORK_DISK:-}"
CONFIRM_WORK_DISK="${CONFIRM_WORK_DISK:-}"
WORK_MOUNT="${WORK_MOUNT:-/mnt/media-work}"
ALLOW_DESTROY_EXISTING_CT="${ALLOW_DESTROY_EXISTING_CT:-no}"

[[ -n "$WORK_DISK" ]] || die "Set WORK_DISK, for example WORK_DISK=/dev/sdb"
[[ "$WORK_DISK" == "$CONFIRM_WORK_DISK" ]] || die "Set CONFIRM_WORK_DISK to the exact same path as WORK_DISK"
[[ -b "$WORK_DISK" ]] || die "$WORK_DISK is not a block device"
[[ "$WORK_DISK" =~ ^/dev/[a-zA-Z0-9/_-]+$ ]] || die "Unexpected disk path"

log "Target disk details"
lsblk -d -o NAME,PATH,SIZE,MODEL,SERIAL,TYPE "$WORK_DISK"
lsblk -o NAME,PATH,SIZE,FSTYPE,MOUNTPOINTS "$WORK_DISK"

ROOT_SOURCE="$(findmnt -n -o SOURCE / || true)"
if [[ "$ROOT_SOURCE" == "$WORK_DISK"* ]]; then
  die "Refusing to wipe the disk containing the Proxmox root filesystem"
fi

if pct status "$CTID" >/dev/null 2>&1; then
  [[ "$ALLOW_DESTROY_EXISTING_CT" == yes ]] || die "CT $CTID already exists. Choose another CTID or set ALLOW_DESTROY_EXISTING_CT=yes after verifying it is disposable."
  log "Destroying existing CT $CTID by explicit request"
  pct stop "$CTID" 2>/dev/null || true
  pct destroy "$CTID" --destroy-unreferenced-disks 1
fi

pvesm status | awk 'NR>1 {print $1}' | grep -Fxq "$ROOT_STORAGE" || die "Proxmox storage $ROOT_STORAGE not found"
pvesm status | awk 'NR>1 {print $1}' | grep -Fxq "$TEMPLATE_STORAGE" || die "Template storage $TEMPLATE_STORAGE not found"
ip link show "$BRIDGE" >/dev/null 2>&1 || die "Bridge $BRIDGE not found"

read -r -p "Type WIPE-$WORK_DISK to erase this disk: " answer
[[ "$answer" == "WIPE-$WORK_DISK" ]] || die "Disk confirmation failed"

log "Preparing work disk"
umount "$WORK_MOUNT" 2>/dev/null || true
while read -r part; do umount "$part" 2>/dev/null || true; done < <(lsblk -lnpo NAME "$WORK_DISK" | tail -n +2)
wipefs -a "$WORK_DISK"
sgdisk --zap-all "$WORK_DISK"
sgdisk -n 1:0:0 -t 1:8300 -c 1:media-work "$WORK_DISK"
partprobe "$WORK_DISK" || true
udevadm settle
WORK_PART="$(lsblk -lnpo NAME,TYPE "$WORK_DISK" | awk '$2=="part"{print $1; exit}')"
[[ -n "$WORK_PART" ]] || die "Could not detect the new partition"
mkfs.ext4 -F -L media-work "$WORK_PART"
mkdir -p "$WORK_MOUNT"
UUID="$(blkid -s UUID -o value "$WORK_PART")"
sed -i "\| $WORK_MOUNT |d" /etc/fstab
printf 'UUID=%s %s ext4 defaults,noatime 0 2\n' "$UUID" "$WORK_MOUNT" >> /etc/fstab
mount "$WORK_MOUNT"
mkdir -p "$WORK_MOUNT/data"

log "Downloading Ubuntu 24.04 template"
pveam update
TEMPLATE="$(pveam available --section system | awk '/ubuntu-24.04-standard/ {print $2; exit}')"
[[ -n "$TEMPLATE" ]] || die "Ubuntu 24.04 template not found"
pveam download "$TEMPLATE_STORAGE" "$TEMPLATE" || true

log "Creating LXC $CTID"
pct create "$CTID" "$TEMPLATE_STORAGE:vztmpl/$TEMPLATE" \
  --hostname "$HOSTNAME" \
  --rootfs "$ROOT_STORAGE:$ROOT_SIZE" \
  --cores "$CORES" --memory "$MEMORY" --swap 1024 \
  --features nesting=1,keyctl=1 \
  --net0 "name=eth0,bridge=${BRIDGE},gw=${GW},ip=${CT_IP},type=veth" \
  --nameserver 1.1.1.1 --ostype ubuntu --unprivileged 0 --onboot 1

pct set "$CTID" -mp0 "$WORK_MOUNT/data",mp=/data,backup=0
cat >> "/etc/pve/lxc/${CTID}.conf" <<'EOF_LXC'
lxc.apparmor.profile: unconfined
lxc.cgroup2.devices.allow: c 10:229 rwm
lxc.mount.entry: /dev/fuse dev/fuse none bind,create=file,optional
EOF_LXC

pct start "$CTID"
sleep 8

cat > /tmp/media-inside.sh <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

apt update
apt install -y ca-certificates curl gnupg rclone fuse3 jq nano htop unzip zstd rsync
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" > /etc/apt/sources.list.d/docker.list
apt update
apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

mkdir -p /opt/media-stack /root/.config/rclone /mnt/cloud
mkdir -p /config/{jellyfin,jellyseerr,sonarr,radarr,prowlarr,sabnzbd,fileflows,portainer,homepage,decluttarr,trailarr,tinymediamanager}
mkdir -p /data/docker /data/downloads/{incomplete,complete,watch,nzb,torrents}
mkdir -p /data/staging/{Movies,TV,fileflows-input,fileflows-output}
mkdir -p /data/scratch/{fileflows,transcodes,rclone-cache,temp,trailarr}
mkdir -p /data/{backups,logs}

cat > /etc/docker/daemon.json <<'EOF_DOCKER'
{
  "data-root": "/data/docker",
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF_DOCKER
systemctl enable --now docker

cat > /opt/media-stack/.env <<'EOF_ENV'
TZ=Europe/London
PUID=0
PGID=0
RCLONE_REMOTE=crypt:
CLOUD_MEDIA_PATH=Media
EOF_ENV

cat > /opt/media-stack/docker-compose.yml <<'EOF_COMPOSE'
services:
  portainer:
    image: portainer/portainer-ce:latest
    container_name: portainer
    restart: unless-stopped
    ports: ["9000:9000"]
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - /config/portainer:/data

  homepage:
    image: ghcr.io/gethomepage/homepage:latest
    container_name: homepage
    restart: unless-stopped
    ports: ["3000:3000"]
    volumes:
      - /config/homepage:/app/config
      - /var/run/docker.sock:/var/run/docker.sock:ro

  jellyfin:
    image: lscr.io/linuxserver/jellyfin:latest
    container_name: jellyfin
    restart: unless-stopped
    ports: ["8096:8096"]
    environment: ["PUID=0", "PGID=0", "TZ=Europe/London"]
    volumes:
      - /config/jellyfin:/config
      - /mnt/cloud/Media:/media:ro
      - /data/scratch/transcodes:/transcode

  jellyseerr:
    image: ghcr.io/seerr-team/seerr:latest
    container_name: jellyseerr
    restart: unless-stopped
    ports: ["5055:5055"]
    environment: ["TZ=Europe/London"]
    volumes:
      - /config/jellyseerr:/app/config

  sabnzbd:
    image: lscr.io/linuxserver/sabnzbd:latest
    container_name: sabnzbd
    restart: unless-stopped
    ports: ["8081:8080"]
    environment: ["PUID=0", "PGID=0", "TZ=Europe/London"]
    volumes:
      - /config/sabnzbd:/config
      - /data/downloads:/downloads

  sonarr:
    image: lscr.io/linuxserver/sonarr:latest
    container_name: sonarr
    restart: unless-stopped
    ports: ["8989:8989"]
    environment: ["PUID=0", "PGID=0", "TZ=Europe/London"]
    volumes:
      - /config/sonarr:/config
      - /data/downloads:/downloads
      - /mnt/cloud/Media/TV:/media/TV

  radarr:
    image: lscr.io/linuxserver/radarr:latest
    container_name: radarr
    restart: unless-stopped
    ports: ["7878:7878"]
    environment: ["PUID=0", "PGID=0", "TZ=Europe/London"]
    volumes:
      - /config/radarr:/config
      - /data/downloads:/downloads
      - /mnt/cloud/Media/Movies:/media/Movies

  prowlarr:
    image: lscr.io/linuxserver/prowlarr:latest
    container_name: prowlarr
    restart: unless-stopped
    ports: ["9696:9696"]
    environment: ["PUID=0", "PGID=0", "TZ=Europe/London"]
    volumes:
      - /config/prowlarr:/config

  fileflows:
    image: revenz/fileflows:latest
    container_name: fileflows
    restart: unless-stopped
    ports: ["5000:5000"]
    volumes:
      - /config/fileflows:/app/Data
      - /data/staging:/staging
      - /data/scratch/fileflows:/temp
      - /mnt/cloud/Media:/cloud-media:ro

  flaresolverr:
    image: ghcr.io/flaresolverr/flaresolverr:latest
    container_name: flaresolverr
    restart: unless-stopped
    ports: ["8191:8191"]

  decluttarr:
    image: ghcr.io/manimatter/decluttarr:latest
    container_name: decluttarr
    restart: unless-stopped
    volumes:
      - /config/decluttarr:/config
EOF_COMPOSE

cat > /etc/systemd/system/rclone-cloud.service <<'EOF_RCLONE'
[Unit]
Description=rclone encrypted cloud mount
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
ExecStartPre=/usr/bin/test -f /root/.config/rclone/rclone.conf
ExecStart=/usr/bin/rclone mount crypt: /mnt/cloud \
  --allow-other --uid 0 --gid 0 --umask 002 \
  --dir-cache-time 1000h --poll-interval 30s \
  --vfs-cache-mode full --vfs-cache-max-size 50G --vfs-cache-max-age 48h \
  --cache-dir /data/scratch/rclone-cache \
  --buffer-size 64M --transfers 4 --checkers 8 \
  --log-file /data/logs/rclone-cloud.log --log-level INFO
ExecStop=/bin/fusermount3 -uz /mnt/cloud
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF_RCLONE

cat > /opt/media-stack/storage-guard.sh <<'EOF_GUARD'
#!/usr/bin/env bash
set -Eeuo pipefail
LOW_GB=50
HIGH_GB=100
FREE_GB=$(df --output=avail -BG /data | tail -1 | tr -dc '0-9')
if (( FREE_GB < LOW_GB )); then
  docker pause sabnzbd >/dev/null 2>&1 || true
  logger -t media-storage-guard "Paused SABnzbd with ${FREE_GB}GB free"
elif (( FREE_GB > HIGH_GB )); then
  docker unpause sabnzbd >/dev/null 2>&1 || true
fi
EOF_GUARD
chmod 0755 /opt/media-stack/storage-guard.sh

cat > /etc/systemd/system/media-storage-guard.service <<'EOF_GUARD_SERVICE'
[Unit]
Description=Protect media work disk from exhaustion
After=docker.service
[Service]
Type=oneshot
ExecStart=/opt/media-stack/storage-guard.sh
EOF_GUARD_SERVICE
cat > /etc/systemd/system/media-storage-guard.timer <<'EOF_GUARD_TIMER'
[Unit]
Description=Run media storage guard
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Persistent=true
[Install]
WantedBy=timers.target
EOF_GUARD_TIMER

cat > /opt/media-stack/health.sh <<'EOF_HEALTH'
#!/usr/bin/env bash
set -u
echo '===== STORAGE ====='; df -h / /data /mnt/cloud 2>/dev/null || true
echo '===== MOUNTS ====='; findmnt /data || true; findmnt /mnt/cloud || true
echo '===== DOCKER ROOT ====='; docker info --format '{{.DockerRootDir}}' 2>/dev/null || true
echo '===== CONTAINERS ====='; docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' || true
EOF_HEALTH
chmod 0755 /opt/media-stack/health.sh
systemctl daemon-reload
systemctl enable media-storage-guard.timer

if [[ ! -s /root/.config/rclone/rclone.conf ]]; then
  echo
  echo 'INSTALLATION PAUSED: /root/.config/rclone/rclone.conf is missing.'
  echo 'Copy your existing rclone.conf into the LXC or run: rclone config'
  echo 'Then verify: rclone lsd crypt:Media'
  echo 'Finally run: systemctl enable --now rclone-cloud && cd /opt/media-stack && docker compose up -d'
  exit 10
fi

rclone lsd crypt:Media >/dev/null
systemctl enable --now rclone-cloud
for i in {1..30}; do mountpoint -q /mnt/cloud && break; sleep 2; done
mountpoint -q /mnt/cloud || { journalctl -u rclone-cloud -n 50 --no-pager; exit 1; }
mkdir -p /mnt/cloud/Media/{Movies,TV}
cd /opt/media-stack
docker compose pull
docker compose up -d
systemctl enable --now media-storage-guard.timer
/opt/media-stack/health.sh
INNER

pct push "$CTID" /tmp/media-inside.sh /root/media-inside.sh -perms 755
set +e
pct exec "$CTID" -- bash /root/media-inside.sh
rc=$?
set -e

if [[ $rc -eq 10 ]]; then
  log "LXC created, but stack start is paused until rclone.conf is installed"
  echo "Copy it with: pct push $CTID /path/to/rclone.conf /root/.config/rclone/rclone.conf -perms 600"
  echo "Then enter the LXC and finish the commands printed above."
  exit 0
fi
[[ $rc -eq 0 ]] || die "Installation inside LXC failed with code $rc"

log "Installation complete"
echo "Jellyfin: http://${CT_IP%/*}:8096"
echo "Seerr:    http://${CT_IP%/*}:5055"
echo "Sonarr:   http://${CT_IP%/*}:8989"
echo "Radarr:   http://${CT_IP%/*}:7878"
echo "Prowlarr: http://${CT_IP%/*}:9696"
echo "SABnzbd:  http://${CT_IP%/*}:8081"
