#!/usr/bin/env bash
# flash-usb.sh — Safe, zero-hassle USB flasher for CachyOS Fast Offline ISO.
# Automatically finds the newest built ISO in out/, verifies its SHA256 checksum,
# and ONLY lists removable USB drives (never internal OS drives).
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/out"

ISO_PATH="${1:-}"
if [[ -z "$ISO_PATH" ]]; then
    ISO_PATH="$(ls -t "${OUT_DIR}"/*.iso 2>/dev/null | head -n1 || true)"
fi

if [[ -z "$ISO_PATH" || ! -f "$ISO_PATH" ]]; then
    echo "ERROR: No ISO found in ${OUT_DIR}." >&2
    echo "Run ./build-fast-iso.sh first, or pass an ISO path: ./flash-usb.sh /path/to/file.iso" >&2
    exit 1
fi

if (( EUID != 0 )); then
    exec sudo "$0" "$ISO_PATH"
fi

# Verify SHA256 if checksum file exists alongside ISO
if [[ -f "${ISO_PATH}.sha256" ]]; then
    echo "==> Verifying ISO integrity (SHA256)..."
    ( cd "$(dirname "$ISO_PATH")" && sha256sum -c "$(basename "$ISO_PATH").sha256" )
fi

# Find ONLY removable USB disks (NEVER internal NVMe/SATA OS drives!)
mapfile -t USB_DISKS < <(
    lsblk -dpno NAME,SIZE,TRAN,RM,MODEL | awk '$3=="usb" || $4=="1" {print}' | sed 's/  */ /g'
)

if (( ${#USB_DISKS[@]} == 0 )); then
    echo "ERROR: No removable USB drives detected. Plug in a USB drive and try again." >&2
    exit 1
fi

echo ""
echo "==> ISO to flash: $(basename "$ISO_PATH") ($(du -h "$ISO_PATH" | cut -f1))"
echo ""

TARGET_CHOICE=""
if command -v gum >/dev/null 2>&1; then
    TARGET_CHOICE=$(printf '%s\n' "${USB_DISKS[@]}" | gum choose --header "Select removable USB drive to flash (ALL DATA ON USB WILL BE WIPED):")
else
    echo "Available removable USB drives:"
    select opt in "${USB_DISKS[@]}"; do
        [[ -n "${opt:-}" ]] && TARGET_CHOICE="$opt" && break
    done
fi

USB_DEV="${TARGET_CHOICE%% *}"
if [[ ! -b "$USB_DEV" ]]; then
    echo "Aborted."
    exit 1
fi

echo ""
echo "  ISO : ${ISO_PATH}"
echo "  USB : ${TARGET_CHOICE}"
echo ""
if command -v gum >/dev/null 2>&1; then
    if ! gum confirm --default=no --affirmative="FLASH USB" --negative="Cancel" \
        "Erase ${USB_DEV} and write ISO?"; then
        echo "Aborted."
        exit 0
    fi
else
    read -rp "Erase ${USB_DEV} and write ISO? [y/N]: " ans
    [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]] || { echo "Aborted."; exit 0; }
fi

echo "==> Unmounting any mounted partitions on ${USB_DEV}..."
while IFS= read -r part; do
    umount "$part" 2>/dev/null || true
done < <(lsblk -pno NAME "$USB_DEV" | tail -n +2)

echo "==> Flashing $(basename "$ISO_PATH") to ${USB_DEV}..."
dd bs=4M if="$ISO_PATH" of="$USB_DEV" status=progress oflag=sync
sync

echo ""
echo "Done! ${USB_DEV} is ready to boot (UEFI, BIOS, or Ventoy)."
