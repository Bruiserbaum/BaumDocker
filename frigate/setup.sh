#!/usr/bin/env bash
# Frigate host setup for the Turing RK1 — run once on the RK1 node before
# `docker compose up -d`. Must be run as a user with sudo access.
#
#   1. Checks the Rockchip kernel / NPU / VPU prerequisites
#   2. Partitions + formats the NVMe and mounts it at /mnt/nvme (only if it is
#      blank — asks for explicit confirmation before touching the disk)
#   3. Creates the Frigate config/media directories and seeds config.yml
#
# Usage: ./setup.sh [nvme-device]     (default: /dev/nvme0n1)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEVICE="${1:-/dev/nvme0n1}"
MOUNT_POINT="/mnt/nvme"
PART="${DEVICE}p1"
CONFIG_DIR="${FRIGATE_CONFIG_PATH:-$MOUNT_POINT/frigate/config}"
MEDIA_DIR="${FRIGATE_MEDIA_PATH:-$MOUNT_POINT/frigate/media}"

echo "=== Frigate — RK1 host setup ==="
echo ""

# ── 1. Rockchip prerequisites ────────────────────────────────────────────────
echo "[1/3] Checking Rockchip hardware support..."
KERNEL="$(uname -r)"
if [[ "$KERNEL" == *rockchip* ]]; then
    echo "  Kernel $KERNEL  (Rockchip BSP — OK)"
else
    echo "  WARNING: kernel $KERNEL is not a -rockchip BSP kernel (5.10 / 6.1)."
    echo "           NPU detection and rkmpp decode will not work on a mainline kernel."
fi
for dev in /dev/dri/renderD128 /dev/dri/renderD129 /dev/rga /dev/mpp_service /dev/dma_heap; do
    if [ -e "$dev" ]; then echo "  found   $dev"; else echo "  MISSING $dev"; fi
done
if NPU_VER="$(sudo cat /sys/kernel/debug/rknpu/version 2>/dev/null)"; then
    echo "  NPU driver: $NPU_VER  (needs v0.9.2 or later)"
else
    echo "  WARNING: could not read /sys/kernel/debug/rknpu/version — is the rknpu driver loaded?"
fi
echo ""

# ── 2. NVMe ──────────────────────────────────────────────────────────────────
echo "[2/3] NVMe storage ($DEVICE -> $MOUNT_POINT)..."

if mountpoint -q "$MOUNT_POINT"; then
    echo "  $MOUNT_POINT is already mounted — skipping disk setup."
else
    if [ ! -b "$DEVICE" ]; then
        echo "ERROR: $DEVICE is not a block device. Check 'lsblk' and pass the right device."
        exit 1
    fi
    if lsblk -nro MOUNTPOINT "$DEVICE" | grep -q .; then
        echo "ERROR: $DEVICE (or one of its partitions) is mounted somewhere else. Aborting."
        exit 1
    fi

    if [ -b "$PART" ] && [ "$(sudo blkid -s TYPE -o value "$PART" 2>/dev/null)" = "ext4" ]; then
        echo "  $PART already holds an ext4 filesystem — reusing it (no format)."
    else
        if [ -n "$(sudo blkid -p "$DEVICE" 2>/dev/null)" ] || [ "$(lsblk -nr "$DEVICE" | wc -l)" -gt 1 ]; then
            echo "  $DEVICE has existing partitions/signatures:"
            lsblk -f "$DEVICE" | sed 's/^/    /'
        fi
        echo ""
        lsblk -o NAME,SIZE,MODEL "$DEVICE" | sed 's/^/    /'
        echo ""
        echo "  This will ERASE EVERYTHING on $DEVICE and create one ext4 partition."
        read -rp "  Type the device name ($(basename "$DEVICE")) to continue: " CONFIRM
        if [ "$CONFIRM" != "$(basename "$DEVICE")" ]; then
            echo "  Not confirmed — aborting without changes."
            exit 1
        fi
        sudo wipefs -a "$DEVICE"
        sudo parted -s "$DEVICE" mklabel gpt
        sudo parted -s -a optimal "$DEVICE" mkpart primary ext4 0% 100%
        sudo partprobe "$DEVICE"
        sudo udevadm settle
        sudo mkfs.ext4 -F -L nvme "$PART"
    fi

    UUID="$(sudo blkid -s UUID -o value "$PART")"
    sudo mkdir -p "$MOUNT_POINT"
    if ! grep -q "UUID=$UUID" /etc/fstab; then
        sudo cp /etc/fstab /etc/fstab.bak.$(date +%Y%m%d%H%M%S)
        # nofail: the node still boots if the drive is ever missing
        echo "UUID=$UUID  $MOUNT_POINT  ext4  defaults,noatime,nofail  0  2" | sudo tee -a /etc/fstab >/dev/null
        echo "  Added $MOUNT_POINT to /etc/fstab (backup saved alongside)."
    fi
    sudo systemctl daemon-reload
    sudo mount "$MOUNT_POINT"
    echo "  Mounted $PART at $MOUNT_POINT."
fi
df -h "$MOUNT_POINT" | sed 's/^/    /'
echo ""

# ── 3. Frigate directories + config ──────────────────────────────────────────
echo "[3/3] Frigate directories..."
sudo mkdir -p "$CONFIG_DIR" "$MEDIA_DIR"
EXAMPLE="$SCRIPT_DIR/config/config.example.yml"
EXAMPLE_URL="https://raw.githubusercontent.com/Bruiserbaum/BaumDocker/master/frigate/config/config.example.yml"
if [ ! -f "$CONFIG_DIR/config.yml" ]; then
    if [ -f "$EXAMPLE" ]; then
        sudo cp "$EXAMPLE" "$CONFIG_DIR/config.yml"
        echo "  Seeded $CONFIG_DIR/config.yml from $EXAMPLE"
    elif curl -fsSL "$EXAMPLE_URL" | sudo tee "$CONFIG_DIR/config.yml" >/dev/null; then
        # setup.sh was copied to the node on its own, without the repo
        echo "  Seeded $CONFIG_DIR/config.yml from GitHub (config.example.yml)"
    else
        sudo rm -f "$CONFIG_DIR/config.yml"
        echo "  WARNING: config.example.yml not found next to this script and could not"
        echo "           be downloaded. Copy frigate/config/config.example.yml from the repo to"
        echo "           $CONFIG_DIR/config.yml before starting the stack."
    fi
else
    echo "  $CONFIG_DIR/config.yml already exists — left untouched."
fi
echo "  config: $CONFIG_DIR"
echo "  media:  $MEDIA_DIR"
echo ""

echo "=== Done ==="
echo "Next:"
echo "  1. Edit $CONFIG_DIR/config.yml — set your camera streams"
echo "  2. In Portainer: Stacks -> Add stack -> Repository, compose path frigate/docker-compose.yml"
echo "     and add the variables from .env.example (MQTT host/user/password + camera credentials)"
echo "  3. Get the admin password from the container log, then open http://<this-host>:8971"
