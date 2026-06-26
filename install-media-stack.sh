#!/usr/bin/env bash
set -euo pipefail

CTID="160"
HOSTNAME="media-stack"
WORK_DISK="/dev/sdb"
WORK_PART="/dev/sdb1"
WORK_MOUNT="/mnt/media-work"
CT_IP="10.10.10.160/24"
GW="10.10.10.1"
BRIDGE="vmbr1"
ROOT_SIZE="50"
MEMORY="4096"
CORES="4"

if [[ "${CONFIRM_WIPE:-no}" != "yes" ]]; then
  echo "This wipes CT $CTID and $WORK_DISK."
  echo "Run: CONFIRM_WIPE=yes bash install-media-stack.sh"
  exit 1
fi

echo "Stopping old CT..."
pct stop "$CTID" 2>/dev/null || true
pct destroy "$CTID" --destroy-unreferenced-disks 1 2>/dev/null || true

echo "Preparing 300GB work disk..."
umount "$WORK_MOUNT" 2>/dev/null || true
umount "$WORK_PART" 2>/dev/null || true
wipefs -a "$WORK_DISK"
sgdisk --zap-all "$WORK_DISK"
sgdisk -n 1:0:0 -t 1:8300 -c 1:media-work "$WORK_DISK"
sleep 2
partx -u "$WORK_DISK" || true
sleep 2
mkfs.ext4 -F -L media-work "$WORK_PART"

mkdir -p "$WORK_MOUNT"
UUID="$(blkid -s UUID -o value "$WORK_PART")"
sed -i '/media-work/d' /etc/fstab
sed -i '/media-temp/d' /etc/fstab
sed -i '/sdb1/d' /etc/fstab
echo "UUID=$UUID $WORK_MOUNT ext4 defaults,noatime 0 2" >> /etc/fstab
systemctl daemon-reload
mount "$WORK_MOUNT"
mkdir -p "$WORK_MOUNT/data"

echo "Creating fresh media-stack LXC..."
pveam update
TEMPLATE="$(pveam available --section system | awk '/ubuntu-24.04-standard/ {print $2; exit}')"
pveam download local "$TEMPLATE" || true

pct create "$CTID" "local:vztmpl/$TEMPLATE" \
  --hostname "$HOSTNAME" \
  --rootfs local-lvm:$ROOT_SIZE \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap 1024 \
  --features nesting=1,keyctl=1 \
  --net0 "name=eth0,bridge=${BRIDGE},gw=${GW},ip=${CT_IP},type=veth" \
  --nameserver 1.1.1.1 \
  --ostype ubuntu \
  --unprivileged 0 \
  --onboot 1

pct set "$CTID" -mp0 "$WORK_MOUNT/data",mp=/data,backup=0

cat >> "/etc/pve/lxc/${CTID}.conf" <<'EOF'
lxc.apparmor.profile: unconfined
lxc.cgroup2.devices.allow: a
lxc.cap.drop:
lxc.cgroup2.devices.allow: c 10:229 rwm
lxc.mount.entry: /dev/fuse dev/fuse none bind,create=file,optional
EOF

pct start "$CTID"
sleep 8

cat > /tmp/media-inside.sh <<'INNER'
#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
apt update
apt install -y ca-certificates curl gnupg lsb-release rclone fuse3 jq nano htop unzip

install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" > /etc/apt/sources.list.d/docker.list

apt update
apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

systemctl enable docker
systemctl start docker

mkdir -p /opt/media-stack
mkdir -p /config/{jellyfin,jellyseerr,sonarr,radarr,prowlarr,sabnzbd,fileflows,portainer,homepage,decluttarr}
mkdir -p /data/downloads/{incomplete,complete,watch,nzb,torrents}
mkdir -p /data/staging/{Movies,TV}
mkdir -p /data/scratch/{fileflows,transcodes,rclone-cache,temp}
mkdir -p /data/{backups,logs}
mkdir -p /mnt/cloud
mkdir -p /root/.config/rclone

cat > /opt/media-stack/.env <<'EOF'
TZ=Europe/London
PUID=0
PGID=0
RCLONE_REMOTE=crypt:
CLOUD_MEDIA_PATH=Media
EOF

cat > /opt/media-stack/docker-compose.yml <<'EOF'
services:
  portainer:
    image: portainer/portainer-ce:latest
    container_name: portainer
    restart: unless-stopped
    ports:
      - "9000:9000"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - /config/portainer:/data

  homepage:
    image: ghcr.io/gethomepage/homepage:latest
    container_name: homepage
    restart: unless-stopped
    ports:
      - "3000:3000"
    volumes:
      - /config/homepage:/app/config
      - /var/run/docker.sock:/var/run/docker.sock:ro

  jellyfin:
    image: lscr.io/linuxserver/jellyfin:latest
    container_name: jellyfin
    restart: unless-stopped
    ports:
      - "8096:8096"
    environment:
      - PUID=0
      - PGID=0
      - TZ=Europe/London
    volumes:
      - /config/jellyfin:/config
      - /mnt/cloud/Media:/media:ro
      - /data/scratch/transcodes:/transcode

  jellyseerr:
    image: fallenbagel/jellyseerr:latest
    container_name: jellyseerr
    restart: unless-stopped
    ports:
      - "5055:5055"
    environment:
      - TZ=Europe/London
    volumes:
      - /config/jellyseerr:/app/config

  sabnzbd:
    image: lscr.io/linuxserver/sabnzbd:latest
    container_name: sabnzbd
    restart: unless-stopped
    ports:
      - "8081:8080"
    environment:
      - PUID=0
      - PGID=0
      - TZ=Europe/London
    volumes:
      - /config/sabnzbd:/config
      - /data/downloads:/downloads

  sonarr:
    image: lscr.io/linuxserver/sonarr:latest
    container_name: sonarr
    restart: unless-stopped
    ports:
      - "8989:8989"
    environment:
      - PUID=0
      - PGID=0
      - TZ=Europe/London
    volumes:
      - /config/sonarr:/config
      - /data/downloads:/downloads
      - /data/staging/TV:/tv

  radarr:
    image: lscr.io/linuxserver/radarr:latest
    container_name: radarr
    restart: unless-stopped
    ports:
      - "7878:7878"
    environment:
      - PUID=0
      - PGID=0
      - TZ=Europe/London
    volumes:
      - /config/radarr:/config
      - /data/downloads:/downloads
      - /data/staging/Movies:/movies

  prowlarr:
    image: lscr.io/linuxserver/prowlarr:latest
    container_name: prowlarr
    restart: unless-stopped
    ports:
      - "9696:9696"
    environment:
      - PUID=0
      - PGID=0
      - TZ=Europe/London
    volumes:
      - /config/prowlarr:/config

  fileflows:
    image: revenz/fileflows:latest
    container_name: fileflows
    restart: unless-stopped
    ports:
      - "5000:5000"
    volumes:
      - /config/fileflows:/app/Data
      - /data/staging:/staging
      - /data/scratch/fileflows:/temp
      - /mnt/cloud/Media:/cloud-media

  flaresolverr:
    image: ghcr.io/flaresolverr/flaresolverr:latest
    container_name: flaresolverr
    restart: unless-stopped
    ports:
      - "8191:8191"

  decluttarr:
    image: ghcr.io/manimatter/decluttarr:latest
    container_name: decluttarr
    restart: unless-stopped
    volumes:
      - /config/decluttarr:/config
EOF

cat > /etc/systemd/system/rclone-cloud.service <<'EOF'
[Unit]
Description=rclone encrypted cloud mount
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
EnvironmentFile=/opt/media-stack/.env
ExecStart=/usr/bin/rclone mount crypt: /mnt/cloud \
  --allow-other \
  --uid 0 \
  --gid 0 \
  --umask 002 \
  --dir-cache-time 1000h \
  --poll-interval 30s \
  --vfs-cache-mode full \
  --vfs-cache-max-size 50G \
  --vfs-cache-max-age 48h \
  --cache-dir /data/scratch/rclone-cache \
  --buffer-size 256M \
  --transfers 8 \
  --checkers 8 \
  --log-file /data/logs/rclone-cloud.log \
  --log-level INFO
ExecStop=/bin/fusermount3 -uz /mnt/cloud
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

cat > /opt/media-stack/upload-staging.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source /opt/media-stack/.env

mountpoint -q /mnt/cloud || exit 1

rclone move /data/staging/Movies "${RCLONE_REMOTE}${CLOUD_MEDIA_PATH}/Movies" \
  --delete-empty-src-dirs --transfers 4 --checkers 8 \
  --log-file /data/logs/upload-staging.log --log-level INFO

rclone move /data/staging/TV "${RCLONE_REMOTE}${CLOUD_MEDIA_PATH}/TV" \
  --delete-empty-src-dirs --transfers 4 --checkers 8 \
  --log-file /data/logs/upload-staging.log --log-level INFO
EOF
chmod +x /opt/media-stack/upload-staging.sh

cat > /etc/systemd/system/media-upload.service <<'EOF'
[Unit]
Description=Upload staged media to rclone crypt remote
After=rclone-cloud.service
Wants=rclone-cloud.service

[Service]
Type=oneshot
ExecStart=/opt/media-stack/upload-staging.sh
EOF

cat > /etc/systemd/system/media-upload.timer <<'EOF'
[Unit]
Description=Upload staged media every 15 minutes

[Timer]
OnBootSec=10min
OnUnitActiveSec=15min
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat > /opt/media-stack/health.sh <<'EOF'
#!/usr/bin/env bash
echo "===== STORAGE ====="
df -h / /data /mnt/cloud || true
echo
echo "===== MOUNTS ====="
findmnt /data || true
findmnt /mnt/cloud || true
echo
echo "===== DOCKER ====="
docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}" || true
EOF
chmod +x /opt/media-stack/health.sh

systemctl daemon-reload
systemctl enable rclone-cloud media-upload.timer

cd /opt/media-stack
docker compose pull
docker compose up -d

/opt/media-stack/health.sh
INNER

pct push "$CTID" /tmp/media-inside.sh /root/media-inside.sh -perms 755
pct exec "$CTID" -- bash /root/media-inside.sh

echo

echo "Checking rclone cloud mount..."
pct exec "$CTID" -- bash -lc 'rclone lsd crypt:Media || true; systemctl restart rclone-cloud; sleep 5; ls -la /mnt/cloud/Media || true'

echo "Done. URLs:"
echo "Homepage:  http://10.10.10.160:3000"
echo "Jellyfin:  http://10.10.10.160:8096"
echo "Jellyseerr:http://10.10.10.160:5055"
echo "Sonarr:    http://10.10.10.160:8989"
echo "Radarr:    http://10.10.10.160:7878"
echo "Prowlarr:  http://10.10.10.160:9696"
echo "SABnzbd:   http://10.10.10.160:8081"
echo "FileFlows: http://10.10.10.160:5000"
echo "Portainer: http://10.10.10.160:9000"
