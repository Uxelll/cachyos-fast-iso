#!/usr/bin/env bash
# build-fast-iso.sh — CachyOS Fast Offline ISO Builder (v2 — Pre-Built SquashFS + chwd Drivers Repo)
# Builds a lean, ultra-fast booting, sub-minute installing mainline CachyOS ISO.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_DIR="${SCRIPT_DIR}/archiso"
PKG_DIR="${SCRIPT_DIR}/packages"
OVERLAY_DIR="${SCRIPT_DIR}/target-overlay"
PKG_CACHE="${SCRIPT_DIR}/pkg-cache"
WORK_DIR="${SCRIPT_DIR}/work"
OUT_DIR="${SCRIPT_DIR}/out"

DESKTOP="cosmic"
TIER="x86_64"
CLEAN_CACHE=0

usage() {
    cat <<'EOF'
Usage: sudo ./build-fast-iso.sh [OPTIONS]

Build a fast, Omarchy-style offline mainline CachyOS ISO.

Options:
  --desktop <cosmic|plasma|minimal>       Desktop stack to bake into rootfs.sfs (default: cosmic)
  --tier <x86_64|v3|v4|znver4|auto>       CachyOS package tier (default: x86_64 universal; 'auto' matches host CPU)
  --clean-cache                           Wipe pkg-cache/ before downloading packages
  -h, --help                              Show this help message
EOF
}

while (( $# > 0 )); do
    case "$1" in
        --desktop)     DESKTOP="${2:?Missing value for --desktop}"; shift 2 ;;
        --tier)        TIER="${2:?Missing value for --tier}"; shift 2 ;;
        --clean-cache) CLEAN_CACHE=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        *)             echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

case "$DESKTOP" in
    cosmic)
        DESKTOP_LABEL="COSMIC"
        DESKTOP_PKG_FILE="${PKG_DIR}/desktop-cosmic.txt"
        DM_SERVICE="cosmic-greeter.service"
        ;;
    plasma)
        DESKTOP_LABEL="KDE Plasma"
        DESKTOP_PKG_FILE="${PKG_DIR}/desktop-plasma.txt"
        DM_SERVICE="sddm.service"
        ;;
    minimal)
        DESKTOP_LABEL="Minimal"
        DESKTOP_PKG_FILE=""
        DM_SERVICE="getty@tty1.service"
        ;;
    *)
        echo "ERROR: Unsupported --desktop '${DESKTOP}' (expected: cosmic, plasma, minimal)." >&2
        exit 1
        ;;
esac

detect_host_tier() {
    local ld_help cpuinfo
    ld_help="$(/usr/lib/ld-linux-x86-64.so.2 --help 2>/dev/null || true)"
    cpuinfo="$(cat /proc/cpuinfo 2>/dev/null || true)"
    if grep -q "x86-64-v4 (supported" <<<"$ld_help"; then
        if grep -q "AuthenticAMD" <<<"$cpuinfo" && grep -qw "avx512f" <<<"$cpuinfo"; then
            echo "znver4"
        else
            echo "v4"
        fi
    elif grep -q "x86-64-v3 (supported" <<<"$ld_help"; then
        echo "v3"
    else
        echo "x86_64"
    fi
}

if [[ "$TIER" == "auto" ]]; then
    TIER="$(detect_host_tier)"
    echo "==> Auto-detected host CachyOS CPU tier: ${TIER}"
fi

case "$TIER" in
    x86_64|v3|v4|znver4) ;;
    *)
        echo "ERROR: Unsupported --tier '${TIER}' (expected: x86_64, v3, v4, znver4, auto)." >&2
        exit 1
        ;;
esac

if (( EUID != 0 )); then
    exec sudo "$0" "$@"
fi

# Verify host tools and safely auto-install missing ones via full sync+upgrade (never partial -Sy)
echo "==> Checking host build dependencies..."
MISSING_CMDS=()
for cmd in mkarchiso mksquashfs unsquashfs pacstrap arch-chroot repo-add xorriso mkfs.fat mcopy getcap; do
    command -v "$cmd" >/dev/null 2>&1 || MISSING_CMDS+=("$cmd")
done
if (( ${#MISSING_CMDS[@]} > 0 )); then
    echo "==> Installing missing host build tools (${MISSING_CMDS[*]})..."
    pacman -Syu --needed --noconfirm \
        archiso mkinitcpio-archiso squashfs-tools grub \
        arch-install-scripts pacman-contrib dosfstools mtools libisoburn libcap
fi

BUILD_START=$(date +%s)
BUILD_DATE="$(date +%Y.%m.%d)"
ISO_VER_SHORT="$(date +%y%m%d)"
ISO_NAME="cachyos-${DESKTOP}-fast"

if (( CLEAN_CACHE )); then
    echo "==> Cleaning package cache ${PKG_CACHE}..."
    rm -rf "${PKG_CACHE}"
fi
mkdir -p "${PKG_CACHE}" "${OUT_DIR}"

# Fresh work directory + ISO staging directory (mkarchiso preserves work/iso/!)
rm -rf "${WORK_DIR}"
TARGET_ROOTFS="${WORK_DIR}/target_rootfs"
ISO_WORK="${WORK_DIR}/iso_work"
ISO_CACHYOS="${ISO_WORK}/iso/cachyos"
DRIVERS_STAGE="${ISO_CACHYOS}/drivers-repo"
mkdir -p "${TARGET_ROOTFS}" "${DRIVERS_STAGE}/empty-multilib" "${WORK_DIR}/drivers_resolve" "${WORK_DIR}/drivers_verify"

# Clean any leftover /opt/cachyos-repo inside airootfs so airootfs.sfs stays lean
rm -rf "${PROFILE_DIR}/airootfs/opt/cachyos-repo"

# Generate build-time pacman.conf pointing at official mainline CachyOS repos + local CacheDir
TARGET_CONF="${WORK_DIR}/pacman-target.conf"
EXTRA_REPOS=""
case "$TIER" in
    znver4)
        EXTRA_REPOS='[cachyos-znver4]
Server = https://cdn77.cachyos.org/repo/$arch_v4/$repo
Server = https://us.cachyos.org/repo/$arch_v4/$repo

[cachyos-core-znver4]
Server = https://cdn77.cachyos.org/repo/$arch_v4/$repo
Server = https://us.cachyos.org/repo/$arch_v4/$repo

[cachyos-extra-znver4]
Server = https://cdn77.cachyos.org/repo/$arch_v4/$repo
Server = https://us.cachyos.org/repo/$arch_v4/$repo

'
        ;;
    v4)
        EXTRA_REPOS='[cachyos-v4]
Server = https://cdn77.cachyos.org/repo/$arch_v4/$repo
Server = https://us.cachyos.org/repo/$arch_v4/$repo

[cachyos-core-v4]
Server = https://cdn77.cachyos.org/repo/$arch_v4/$repo
Server = https://us.cachyos.org/repo/$arch_v4/$repo

[cachyos-extra-v4]
Server = https://cdn77.cachyos.org/repo/$arch_v4/$repo
Server = https://us.cachyos.org/repo/$arch_v4/$repo

'
        ;;
    v3)
        EXTRA_REPOS='[cachyos-v3]
Server = https://cdn77.cachyos.org/repo/$arch_v3/$repo
Server = https://us.cachyos.org/repo/$arch_v3/$repo

[cachyos-core-v3]
Server = https://cdn77.cachyos.org/repo/$arch_v3/$repo
Server = https://us.cachyos.org/repo/$arch_v3/$repo

[cachyos-extra-v3]
Server = https://cdn77.cachyos.org/repo/$arch_v3/$repo
Server = https://us.cachyos.org/repo/$arch_v3/$repo

'
        ;;
esac

cat > "${TARGET_CONF}" <<EOF
[options]
HoldPkg     = pacman glibc
Architecture = x86_64
CacheDir    = ${PKG_CACHE}
Color
VerbosePkgLists
DisableDownloadTimeout
ParallelDownloads = 10
DisableSandbox
SigLevel    = Required DatabaseOptional
LocalFileSigLevel = Optional

${EXTRA_REPOS}[cachyos]
Server = https://cdn77.cachyos.org/repo/\$arch/\$repo
Server = https://us.cachyos.org/repo/\$arch/\$repo

[core]
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/mirrorlist

[multilib]
Include = /etc/pacman.d/mirrorlist
EOF

# Load target package lists
mapfile -t BASE_PKGS < <(grep -vE '^\s*(#|$)' "${PKG_DIR}/base.txt")
TARGET_PKGS=("${BASE_PKGS[@]}")
if [[ -n "$DESKTOP_PKG_FILE" ]]; then
    mapfile -t DESKTOP_PKGS < <(grep -vE '^\s*(#|$)' "${DESKTOP_PKG_FILE}")
    TARGET_PKGS+=("${DESKTOP_PKGS[@]}")
fi
mapfile -t DRIVER_PKGS < <(grep -vE '^\s*(#|$)' "${PKG_DIR}/drivers-chwd.txt")

# ==============================================================================
# STAGE 1: Build Pre-Installed Mainline CachyOS Target Rootfs -> rootfs.sfs
# ==============================================================================
echo "==> [1/4] Building pre-installed CachyOS ${DESKTOP_LABEL} (${TIER}) rootfs (${#TARGET_PKGS[@]} top-level packages)..."
pacstrap -C "${TARGET_CONF}" "${TARGET_ROOTFS}" "${TARGET_PKGS[@]}"

echo "    Installing post-install helpers & zero-touch first-boot service..."
install -d -m 755 "${TARGET_ROOTFS}/usr/local/bin" "${TARGET_ROOTFS}/usr/lib/systemd/system"
install -m 755 "${OVERLAY_DIR}/usr/local/bin/cachyos-sync-tier" "${TARGET_ROOTFS}/usr/local/bin/cachyos-sync-tier"
install -m 755 "${OVERLAY_DIR}/usr/local/bin/cachyos-baseline"  "${TARGET_ROOTFS}/usr/local/bin/cachyos-baseline"
install -m 755 "${OVERLAY_DIR}/usr/local/bin/cachyos-firstboot" "${TARGET_ROOTFS}/usr/local/bin/cachyos-firstboot"
install -m 644 "${OVERLAY_DIR}/usr/lib/systemd/system/cachyos-firstboot.service" \
    "${TARGET_ROOTFS}/usr/lib/systemd/system/cachyos-firstboot.service"

echo "    Pre-generating en_US.UTF-8 locale inside target rootfs..."
sed -i 's/^#\(en_US\.UTF-8 UTF-8\)/\1/' "${TARGET_ROOTFS}/etc/locale.gen"
arch-chroot "${TARGET_ROOTFS}" locale-gen

PKG_COUNT="$(pacman --root "${TARGET_ROOTFS}" --dbpath "${TARGET_ROOTFS}/var/lib/pacman" --config "${TARGET_CONF}" -Q | wc -l)"
echo "    Installed ${PKG_COUNT} total mainline CachyOS packages in target rootfs."

# Verify POSIX file capabilities exist BEFORE squashing
echo "    Verifying POSIX file capabilities (getcap)..."
NEWUID_CAP="$(getcap "${TARGET_ROOTFS}/usr/bin/newuidmap" || true)"
NEWGID_CAP="$(getcap "${TARGET_ROOTFS}/usr/bin/newgidmap" || true)"
if [[ -z "$NEWUID_CAP" || -z "$NEWGID_CAP" ]]; then
    echo "ERROR: Expected POSIX file capabilities missing in target rootfs (newuidmap='${NEWUID_CAP}', newgidmap='${NEWGID_CAP}')." >&2
    exit 1
fi
echo "    Verified capabilities: ${NEWUID_CAP} | ${NEWGID_CAP}"

# Copy pacman local DB BEFORE stripping sync DBs, so Stage 2 resolves only delta driver packages
mkdir -p "${WORK_DIR}/drivers_resolve/var/lib/pacman" "${WORK_DIR}/drivers_verify/var/lib/pacman"
cp -a "${TARGET_ROOTFS}/var/lib/pacman/local" "${WORK_DIR}/drivers_resolve/var/lib/pacman/"
cp -a "${TARGET_ROOTFS}/var/lib/pacman/local" "${WORK_DIR}/drivers_verify/var/lib/pacman/"

echo "    Sanitizing machine-unique & transient files from target rootfs..."
rm -rf \
    "${TARGET_ROOTFS}/etc/machine-id" \
    "${TARGET_ROOTFS}/var/lib/dbus/machine-id" \
    "${TARGET_ROOTFS}/etc/pacman.d/gnupg" \
    "${TARGET_ROOTFS}/etc/ssh/ssh_host_"* \
    "${TARGET_ROOTFS}/var/lib/systemd/random-seed" \
    "${TARGET_ROOTFS}/var/cache/pacman/pkg/"* \
    "${TARGET_ROOTFS}/var/lib/pacman/sync/"* \
    "${TARGET_ROOTFS}/etc/snapper/configs/"* \
    "${TARGET_ROOTFS}/.snapshots" \
    "${TARGET_ROOTFS}/boot/"* \
    "${TARGET_ROOTFS}/tmp/"* \
    "${TARGET_ROOTFS}/var/tmp/"* \
    "${TARGET_ROOTFS}/var/log/"* \
    "${TARGET_ROOTFS}/etc/hostname" \
    "${TARGET_ROOTFS}/etc/fstab"
if [[ -f "${TARGET_ROOTFS}/etc/conf.d/snapper" ]]; then
    sed -i 's/^SNAPPER_CONFIGS=.*/SNAPPER_CONFIGS=""/' "${TARGET_ROOTFS}/etc/conf.d/snapper"
fi

echo "    Compressing target rootfs into ${ISO_CACHYOS}/rootfs.sfs (zstd level 9, xattrs)..."
mksquashfs "${TARGET_ROOTFS}" "${ISO_CACHYOS}/rootfs.sfs" \
    -comp zstd -Xcompression-level 9 -b 1M -xattrs -noappend -processors "$(nproc)"

(
    cd "${ISO_CACHYOS}"
    sha256sum rootfs.sfs > rootfs.sfs.sha256
)

cat > "${ISO_CACHYOS}/meta.env" <<EOF
BUILD_DESKTOP="${DESKTOP_LABEL}"
BUILD_TIER="${TIER}"
BUILD_DATE="${BUILD_DATE}"
PKG_COUNT="${PKG_COUNT}"
DM_SERVICE="${DM_SERVICE}"
KERNEL_PKG="linux-cachyos"
EOF

echo "    Target rootfs.sfs size: $(du -h "${ISO_CACHYOS}/rootfs.sfs" | cut -f1)"

# Free target_rootfs immediately to keep work disk footprint lean
rm -rf "${TARGET_ROOTFS}"

# ==============================================================================
# STAGE 2: Build Clean, Exact Offline chwd Drivers Repo (Zero Stale Packages!)
# ==============================================================================
echo "==> [2/4] Resolving & downloading offline chwd driver packages (${#DRIVER_PKGS[@]} profiles/packages)..."
# Download both top-level DRIVER_PKGS (so `pacman --needed -S <pkg>` never fails with "target not found"
# for packages already present in rootfs.sfs like mesa) AND all delta transitive dependencies.
pacman \
    --root "${WORK_DIR}/drivers_resolve" \
    --dbpath "${WORK_DIR}/drivers_resolve/var/lib/pacman" \
    --cachedir "${PKG_CACHE}" \
    --config "${TARGET_CONF}" \
    -Syw --needed --noconfirm "${DRIVER_PKGS[@]}"

pacman \
    --root "${WORK_DIR}/drivers_resolve" \
    --dbpath "${WORK_DIR}/drivers_resolve/var/lib/pacman" \
    --cachedir "${PKG_CACHE}" \
    --config "${TARGET_CONF}" \
    -Swdd --noconfirm "${DRIVER_PKGS[@]}"

# Collect exact filenames (delta deps + top-level DRIVER_PKGS) and hardlink ONLY those into drivers-repo
mapfile -t DRIVER_URLS < <(
    {
        pacman \
            --root "${WORK_DIR}/drivers_resolve" \
            --dbpath "${WORK_DIR}/drivers_resolve/var/lib/pacman" \
            --cachedir "${PKG_CACHE}" \
            --config "${TARGET_CONF}" \
            -Sp --needed "${DRIVER_PKGS[@]}"
        pacman \
            --root "${WORK_DIR}/drivers_resolve" \
            --dbpath "${WORK_DIR}/drivers_resolve/var/lib/pacman" \
            --cachedir "${PKG_CACHE}" \
            --config "${TARGET_CONF}" \
            -Spdd "${DRIVER_PKGS[@]}"
    } | sort -u
)

STAGED_PKGS=()
for url in "${DRIVER_URLS[@]}"; do
    fname="$(basename "$url")"
    if [[ -f "${PKG_CACHE}/${fname}" ]]; then
        ln -f "${PKG_CACHE}/${fname}" "${DRIVERS_STAGE}/${fname}"
        STAGED_PKGS+=("${DRIVERS_STAGE}/${fname}")
    else
        echo "ERROR: Expected cached driver package missing: ${PKG_CACHE}/${fname}" >&2
        exit 1
    fi
done

echo "    Building offline drivers database (${#STAGED_PKGS[@]} delta packages)..."
repo-add "${DRIVERS_STAGE}/cachyos-drivers.db.tar.gz" "${STAGED_PKGS[@]}"
# Replace repo-add symlinks with regular files so ISO9660/Joliet has zero symlink warnings
rm -f "${DRIVERS_STAGE}/cachyos-drivers.db" "${DRIVERS_STAGE}/cachyos-drivers.files"
cp "${DRIVERS_STAGE}/cachyos-drivers.db.tar.gz" "${DRIVERS_STAGE}/cachyos-drivers.db"
cp "${DRIVERS_STAGE}/cachyos-drivers.files.tar.gz" "${DRIVERS_STAGE}/cachyos-drivers.files"
# Empty [multilib] DB so chwd's check_on_multilib() returns true and preserves lib32-* packages!
tar -czf "${DRIVERS_STAGE}/empty-multilib/multilib.db.tar.gz" -T /dev/null
cp "${DRIVERS_STAGE}/empty-multilib/multilib.db.tar.gz" "${DRIVERS_STAGE}/empty-multilib/multilib.db"

echo "    Verifying 100% offline dependency closure for all chwd driver packages..."
VERIFY_CONF="${WORK_DIR}/verify-drivers.conf"
cat > "${VERIFY_CONF}" <<EOF
[options]
Architecture = x86_64
SigLevel = Optional TrustAll
[cachyos-drivers]
SigLevel = Optional TrustAll
Server = file://${DRIVERS_STAGE}
[multilib]
SigLevel = Optional TrustAll
Server = file://${DRIVERS_STAGE}/empty-multilib
EOF

pacman \
    --root "${WORK_DIR}/drivers_verify" \
    --dbpath "${WORK_DIR}/drivers_verify/var/lib/pacman" \
    --config "${VERIFY_CONF}" \
    -Sy --needed --print-format '%n-%v' --noconfirm "${DRIVER_PKGS[@]}" > "${WORK_DIR}/verified-drivers.txt"

echo "    Verified $(wc -l < "${WORK_DIR}/verified-drivers.txt") delta driver packages ($(du -sh "${DRIVERS_STAGE}" | cut -f1))."

# ==============================================================================
# STAGE 3: Build Lean Live ISO via mkarchiso
# ==============================================================================
echo "==> [3/4] Updating profile metadata & building ISO with mkarchiso..."
sed -i "s/^iso_name=\".*\"/iso_name=\"${ISO_NAME}\"/" "${PROFILE_DIR}/profiledef.sh"
sed -i "s/^CACHYOS_VERSION=\".*\"/CACHYOS_VERSION=\"FAST-${DESKTOP^^}-${ISO_VER_SHORT}\"/" \
    "${PROFILE_DIR}/grub/grub.cfg" "${PROFILE_DIR}/grub/loopback.cfg"
chmod 755 "${PROFILE_DIR}/airootfs/usr/local/bin/cachyos-fast-install"

# Remove previous ISO with identical target filename to prevent mkarchiso collision
ISO_FILE="${OUT_DIR}/${ISO_NAME}-${BUILD_DATE}-x86_64.iso"
rm -f "${ISO_FILE}" "${ISO_FILE}.sha256"

mkarchiso -v -w "${ISO_WORK}" -o "${OUT_DIR}" "${PROFILE_DIR}"

if [[ ! -f "${ISO_FILE}" ]]; then
    ISO_FILE="$(ls -t "${OUT_DIR}/${ISO_NAME}"-*.iso | head -n1)"
fi

# ==============================================================================
# STAGE 4: Build-Time Verification Gates & Checksums
# ==============================================================================
echo "==> [4/4] Running automated ISO verification gates..."
(
    cd "${OUT_DIR}"
    sha256sum "$(basename "${ISO_FILE}")" > "$(basename "${ISO_FILE}").sha256"
    sha256sum -c "$(basename "${ISO_FILE}").sha256"
)

ISO_LIST="$(xorriso -indev "${ISO_FILE}" -find / -exec lsdl 2>/dev/null)"
for req in \
    "/EFI/BOOT/BOOTx64.EFI" \
    "/boot/syslinux/isolinux.bin" \
    "/arch/boot/x86_64/vmlinuz-linux-cachyos" \
    "/arch/boot/x86_64/initramfs-linux-cachyos.img" \
    "/arch/x86_64/airootfs.sfs" \
    "/cachyos/rootfs.sfs" \
    "/cachyos/rootfs.sfs.sha256" \
    "/cachyos/meta.env" \
    "/cachyos/drivers-repo/cachyos-drivers.db.tar.gz" \
    "/cachyos/drivers-repo/empty-multilib/multilib.db"; do
    if ! grep -Fq "'${req}'" <<<"${ISO_LIST}"; then
        echo "ERROR: Required ISO path missing: ${req}" >&2
        exit 1
    fi
done

# Verify airootfs.sfs stayed lean (< 1.2 GiB)
AIROOTFS_BYTES="$(awk -F"'" '/\/arch\/x86_64\/airootfs\.sfs'\''/{print $1}' <<<"${ISO_LIST}" | awk '{print $5}')"
echo "    airootfs.sfs size: $(( AIROOTFS_BYTES / 1048576 )) MiB (lean fast-boot image)"
if (( AIROOTFS_BYTES > 1288490188 )); then
    echo "ERROR: airootfs.sfs unexpectedly large (${AIROOTFS_BYTES} bytes) — payload leaked into airootfs!" >&2
    exit 1
fi

# Verify boot configs inside ISO have zero stale LTS or copytoram=auto references
CHECK_TMP="${WORK_DIR}/iso_check"
mkdir -p "${CHECK_TMP}"
xorriso -osirrox on -indev "${ISO_FILE}" \
    -extract /boot/grub/grub.cfg "${CHECK_TMP}/grub.cfg" \
    -extract /boot/grub/loopback.cfg "${CHECK_TMP}/loopback.cfg" \
    -extract /boot/syslinux/archiso_sys.cfg "${CHECK_TMP}/archiso_sys.cfg" 2>/dev/null

if grep -q "vmlinuz-linux-cachyos-lts\|copytoram=auto" "${CHECK_TMP}/grub.cfg" "${CHECK_TMP}/loopback.cfg"; then
    echo "ERROR: Stale LTS kernel or copytoram=auto found in ISO GRUB configs!" >&2
    exit 1
fi
if ! grep -q "^DEFAULT cos64" "${CHECK_TMP}/archiso_sys.cfg"; then
    echo "ERROR: Syslinux default entry mismatch in archiso_sys.cfg!" >&2
    exit 1
fi
echo "    All ISO boot configs & layout verification gates PASSED!"

if [[ -n "${SUDO_USER:-}" ]]; then
    chown -R "${SUDO_USER}:${SUDO_USER}" "${OUT_DIR}" "${PKG_CACHE}"
fi

echo "==> Cleaning up temporary work directory..."
rm -rf "${WORK_DIR}"

BUILD_ELAPSED=$(( $(date +%s) - BUILD_START ))
echo ""
echo "===================================================================="
echo "  Build complete in ${BUILD_ELAPSED}s!"
echo "  ISO     : ${ISO_FILE} ($(du -h "${ISO_FILE}" | cut -f1))"
echo "  SHA256  : ${ISO_FILE}.sha256"
echo "  Desktop : ${DESKTOP_LABEL} | Tier: ${TIER} | Packages: ${PKG_COUNT}"
echo "===================================================================="
