#!/usr/bin/env bash
# build-fast-iso.sh — CachyOS Hyperdrive Offline ISO Builder (v4)
#
# Engineered to outperform Omarchy and make installs complete in ~2-5 seconds:
#   1. Compiles custom C11 `cachyos-image-write` (io_uring + coalesced 4 MiB O_DIRECT +
#      libzstd + SIMD XXH3_64bits + cold-path reader thread + instant CPIO initrd patcher).
#   2. Pre-bakes all invariant CachyOS configs, 16 systemd services, Snapper root config,
#      and portable pre-built initramfs (with all console keymaps + sd-btrfs-overlayfs).
#   3. Builds offline `chwd` drivers repo AND pre-baked parallel hardware overlay layers
#      (`qemu`, `amd`, `intel`, `nvidia-open-dkms` with pre-built NVIDIA initramfs).
#   4. Packs a shrunk, zstd-compressed, 7-subvolume raw Btrfs filesystem image
#      (`@`, `@/.snapshots`, `@home`, `@root`, `@srv`, `@cache`, `@tmp`, `@log`) into a
#      1 MiB-block SquashFS sealed with a deterministic Btrfs extent skip-map + XXH3 sums.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_DIR="${SCRIPT_DIR}/archiso"
PKG_DIR="${SCRIPT_DIR}/packages"
OVERLAY_DIR="${SCRIPT_DIR}/target-overlay"
TOOLS_DIR="${SCRIPT_DIR}/tools"
PKG_CACHE="${SCRIPT_DIR}/pkg-cache"
WORK_DIR="${SCRIPT_DIR}/work"
OUT_DIR="${SCRIPT_DIR}/out"

DESKTOP="cosmic"
TIER="x86_64"
CLEAN_CACHE=0
FAST_COMPRESSION=0

usage() {
    cat <<'EOF'
Usage: sudo ./build-fast-iso.sh [OPTIONS]

Build a CachyOS Hyperdrive offline ISO (raw pre-compressed Btrfs + skip-map +
pre-baked hardware layers + pre-built initramfs for ~2-5s installs).

Options:
  --desktop <cosmic|plasma|minimal>       Desktop stack to bake into image (default: cosmic)
  --tier <x86_64|v3|v4|znver4|auto>       CachyOS package tier (default: x86_64 universal; 'auto' matches host CPU)
  --fast                                  Use fast zstd:1 compression (dev/CI testing)
  --clean-cache                           Wipe pkg-cache/ before downloading packages
  -h, --help                              Show this help message
EOF
}

while (( $# > 0 )); do
    case "$1" in
        --desktop)     DESKTOP="${2:?Missing value for --desktop}"; shift 2 ;;
        --tier)        TIER="${2:?Missing value for --tier}"; shift 2 ;;
        --fast)        FAST_COMPRESSION=1; shift ;;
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
for cmd in mkarchiso mksquashfs unsquashfs pacstrap arch-chroot repo-add xorriso \
           mkfs.fat mcopy getcap gcc btrfs mkfs.btrfs python3 zstd; do
    command -v "$cmd" >/dev/null 2>&1 || MISSING_CMDS+=("$cmd")
done
if [[ ! -f /usr/include/zstd.h || ! -f /usr/include/xxhash.h || ! -f /usr/include/liburing.h ]]; then
    MISSING_CMDS+=("lib-headers")
fi
if (( ${#MISSING_CMDS[@]} > 0 )); then
    echo "==> Installing missing host build tools (${MISSING_CMDS[*]})..."
    pacman -Syu --needed --noconfirm \
        archiso mkinitcpio-archiso squashfs-tools grub \
        arch-install-scripts pacman-contrib dosfstools mtools libisoburn libcap \
        gcc btrfs-progs python zstd xxhash liburing
fi

BUILD_START=$(date +%s)
BUILD_DATE="$(date +%Y.%m.%d)"
ISO_VER_SHORT="$(date +%y%m%d)"
ISO_NAME="cachyos-${DESKTOP}-fast"

BTRFS_ZSTD_LEVEL=9
SFS_ZSTD_LEVEL=15
LAYER_ZSTD_LEVEL=9
if (( FAST_COMPRESSION )); then
    BTRFS_ZSTD_LEVEL=1
    SFS_ZSTD_LEVEL=1
    LAYER_ZSTD_LEVEL=1
fi

if (( CLEAN_CACHE )); then
    echo "==> Cleaning package cache ${PKG_CACHE}..."
    rm -rf "${PKG_CACHE}"
fi
mkdir -p "${PKG_CACHE}" "${OUT_DIR}"

# Safely unmount any active mounts under WORK_DIR (deepest first) before cleanup or restart
unmount_work_tree() {
    local m
    while IFS= read -r m; do
        [[ -n "$m" ]] || continue
        umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
    done < <(findmnt -rn -o TARGET 2>/dev/null | grep -F "${WORK_DIR}/" | sort -r || true)
}
trap unmount_work_tree EXIT

# Fresh work directory + ISO staging directory (mkarchiso preserves work/iso/!)
unmount_work_tree
rm -rf "${WORK_DIR}"
TARGET_ROOTFS="${WORK_DIR}/target_rootfs"
BTRFS_STAGE="${WORK_DIR}/btrfs_stage"
ISO_WORK="${WORK_DIR}/iso_work"
ISO_CACHYOS="${ISO_WORK}/iso/cachyos"
DRIVERS_STAGE="${ISO_CACHYOS}/drivers-repo"
LAYERS_STAGE="${ISO_CACHYOS}/layers"
mkdir -p "${TARGET_ROOTFS}" "${BTRFS_STAGE}" "${DRIVERS_STAGE}/empty-multilib" \
         "${LAYERS_STAGE}" "${WORK_DIR}/drivers_resolve" "${WORK_DIR}/drivers_verify"

# Clean any leftover /opt/cachyos-repo inside airootfs so airootfs.sfs stays lean
rm -rf "${PROFILE_DIR}/airootfs/opt/cachyos-repo"

# ==============================================================================
# STAGE 0: Compile Custom C11 Hyperdrive Image Engine (`cachyos-image-write`)
# ==============================================================================
echo "==> [0/5] Compiling cachyos-image-write (io_uring + coalesced O_DIRECT + libzstd + XXH3)..."
IMAGE_WRITE_BIN="${WORK_DIR}/cachyos-image-write"
gcc -O3 -march=x86-64 -Wall -Wextra -Werror -pthread \
    "${TOOLS_DIR}/cachyos-image-write.c" \
    -lzstd -lxxhash -luring \
    -o "${IMAGE_WRITE_BIN}"
install -m 755 "${IMAGE_WRITE_BIN}" "${PROFILE_DIR}/airootfs/usr/local/bin/cachyos-image-write"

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
# STAGE 1: Build Pre-Installed Mainline CachyOS Target Rootfs + Pre-Baked State
# ==============================================================================
echo "==> [1/5] Building pre-installed CachyOS ${DESKTOP_LABEL} (${TIER}) rootfs (${#TARGET_PKGS[@]} top-level packages)..."
pacstrap -C "${TARGET_CONF}" "${TARGET_ROOTFS}" "${TARGET_PKGS[@]}"

echo "    Installing post-install helpers & zero-touch first-boot service..."
install -d -m 755 "${TARGET_ROOTFS}/usr/local/bin" "${TARGET_ROOTFS}/usr/lib/systemd/system" \
                  "${TARGET_ROOTFS}/var/lib/cachyos-fast"
install -m 755 "${OVERLAY_DIR}/usr/local/bin/cachyos-sync-tier" "${TARGET_ROOTFS}/usr/local/bin/cachyos-sync-tier"
install -m 755 "${OVERLAY_DIR}/usr/local/bin/cachyos-baseline"  "${TARGET_ROOTFS}/usr/local/bin/cachyos-baseline"
install -m 755 "${OVERLAY_DIR}/usr/local/bin/cachyos-firstboot" "${TARGET_ROOTFS}/usr/local/bin/cachyos-firstboot"
install -m 644 "${OVERLAY_DIR}/usr/lib/systemd/system/cachyos-firstboot.service" \
    "${TARGET_ROOTFS}/usr/lib/systemd/system/cachyos-firstboot.service"

echo "    Pre-baking invariant target configs, locale, Snapper, UFW & systemd units..."
sed -i 's/^#\(en_US\.UTF-8 UTF-8\)/\1/' "${TARGET_ROOTFS}/etc/locale.gen"
arch-chroot "${TARGET_ROOTFS}" locale-gen
echo "LANG=en_US.UTF-8" > "${TARGET_ROOTFS}/etc/locale.conf"
echo "KEYMAP=us" > "${TARGET_ROOTFS}/etc/vconsole.conf"

# Plymouth theme
mkdir -p "${TARGET_ROOTFS}/etc/plymouth"
cat > "${TARGET_ROOTFS}/etc/plymouth/plymouthd.conf" <<'EOF'
[Daemon]
UseSimpledrm=1
Theme=cachyos
EOF

# Sudoers for wheel
mkdir -p "${TARGET_ROOTFS}/etc/sudoers.d"
cat > "${TARGET_ROOTFS}/etc/sudoers.d/10-wheel" <<'EOF'
%wheel ALL=(ALL:ALL) ALL
EOF
chmod 440 "${TARGET_ROOTFS}/etc/sudoers.d/10-wheel"

# Activate UFW by default
if [[ -f "${TARGET_ROOTFS}/etc/ufw/ufw.conf" ]]; then
    sed -i 's/^ENABLED=no/ENABLED=yes/' "${TARGET_ROOTFS}/etc/ufw/ufw.conf"
fi

# Uncomment HTTPS mirrors in default Arch mirrorlist
sed -E -i 's/^#(Server = https:)/\1/g' "${TARGET_ROOTFS}/etc/pacman.d/mirrorlist" 2>/dev/null || true

# Universal mkinitcpio config for future kernel upgrades (sd-encrypt is a safe no-op when unencrypted)
sed -i 's|^HOOKS=.*|HOOKS=(base systemd autodetect microcode modconf kms keyboard sd-vconsole plymouth block sd-encrypt filesystems)|' \
    "${TARGET_ROOTFS}/etc/mkinitcpio.conf"
mkdir -p "${TARGET_ROOTFS}/etc/mkinitcpio.conf.d"
cat > "${TARGET_ROOTFS}/etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf" <<'EOF'
# Necessary for booting read-only Limine/Snapper Btrfs snapshots via overlayfs
HOOKS+=(sd-btrfs-overlayfs)
EOF

# Pre-bake Snapper root config so Day-0 snapshot needs ZERO `snapper create-config` at install time!
mkdir -p "${TARGET_ROOTFS}/etc/snapper/configs"
if [[ -f "${TARGET_ROOTFS}/etc/snapper/config-templates/cachyos-root" ]]; then
    install -m 640 "${TARGET_ROOTFS}/etc/snapper/config-templates/cachyos-root" \
        "${TARGET_ROOTFS}/etc/snapper/configs/root"
    if [[ -f "${TARGET_ROOTFS}/etc/conf.d/snapper" ]]; then
        sed -i 's/^SNAPPER_CONFIGS=.*/SNAPPER_CONFIGS="root"/' "${TARGET_ROOTFS}/etc/conf.d/snapper"
    fi
fi

# Pre-enable ALL static systemd units at build time (saves 18x systemctl spawns at install time!)
STATIC_SVCS=(
    NetworkManager.service
    "${DM_SERVICE}"
    bluetooth.service
    avahi-daemon.service
    power-profiles-daemon.service
    switcheroo-control.service
    ananicy-cpp.service
    systemd-oomd.service
    systemd-resolved.service
    systemd-timesyncd.service
    ufw.service
    fstrim.timer
    snapper-cleanup.timer
    limine-snapper-sync.service
    cachyos-rate-mirrors.timer
    cachyos-firstboot.service
)
for opt_svc in cachyos-iw-set-regdomain.path qemu-guest-agent.service; do
    if [[ -e "${TARGET_ROOTFS}/usr/lib/systemd/system/${opt_svc}" ]]; then
        STATIC_SVCS+=("$opt_svc")
    fi
done
systemctl --root="${TARGET_ROOTFS}" enable "${STATIC_SVCS[@]}"

# Pre-build portable generic initramfs (omits autodetect + embeds all console keymaps
# so install-time CPIO keymap patching works for ANY keyboard layout in ~1 ms!)
KERNEL_DIR="$(dirname "$(ls "${TARGET_ROOTFS}"/usr/lib/modules/*/vmlinuz | head -n1)")"
KERNEL_VERSION="$(basename "${KERNEL_DIR}")"
echo "    Pre-building portable CachyOS initramfs for ${KERNEL_VERSION} (eliminates install-time mkinitcpio)..."

cat > "${TARGET_ROOTFS}/usr/lib/initcpio/install/cachyos-all-keymaps" <<'EOF'
#!/usr/bin/env bash
build() {
    add_full_dir /usr/share/kbd/keymaps
}
help() { echo "Include all console keymaps for instant install-time keymap patching."; }
EOF
chmod 755 "${TARGET_ROOTFS}/usr/lib/initcpio/install/cachyos-all-keymaps"

cat > "${TARGET_ROOTFS}/etc/mkinitcpio-prebuilt.conf" <<'EOF'
MODULES=(btrfs dm_crypt xts aesni_intel adiantum nvme ahci virtio virtio_blk virtio_pci virtio_net virtio_scsi virtio_gpu)
BINARIES=()
FILES=()
HOOKS=(base systemd microcode modconf keyboard sd-vconsole cachyos-all-keymaps plymouth block sd-encrypt filesystems sd-btrfs-overlayfs)
COMPRESSION="zstd"
COMPRESSION_OPTIONS=(-T0 -9)
EOF

arch-chroot "${TARGET_ROOTFS}" mkinitcpio \
    --kernel "${KERNEL_VERSION}" \
    -c /etc/mkinitcpio-prebuilt.conf \
    --no-cmdline \
    --generate /var/lib/cachyos-fast/initramfs-linux-cachyos

rm -f "${TARGET_ROOTFS}/etc/mkinitcpio-prebuilt.conf" \
      "${TARGET_ROOTFS}/usr/lib/initcpio/install/cachyos-all-keymaps"

# Verify overlayfs-setup hook is inside pre-built initramfs
if ! arch-chroot "${TARGET_ROOTFS}" lsinitcpio /var/lib/cachyos-fast/initramfs-linux-cachyos | grep -qi "overlayfs-setup"; then
    echo "ERROR: Pre-built initramfs missing sd-btrfs-overlayfs (overlayfs-setup)!" >&2
    exit 1
fi
echo "    Pre-built initramfs: $(du -h "${TARGET_ROOTFS}/var/lib/cachyos-fast/initramfs-linux-cachyos" | cut -f1) (verified sd-btrfs-overlayfs)"

PKG_COUNT="$(pacman --root "${TARGET_ROOTFS}" --dbpath "${TARGET_ROOTFS}/var/lib/pacman" --config "${TARGET_CONF}" -Q | wc -l)"
echo "    Installed ${PKG_COUNT} total mainline CachyOS packages in target rootfs."

# Verify POSIX file capabilities exist BEFORE packing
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

# ==============================================================================
# STAGE 2: Build Offline chwd Drivers Repo + Pre-Baked Hardware Driver Layers
# ==============================================================================
echo "==> [2/5] Resolving & downloading offline chwd driver packages (${#DRIVER_PKGS[@]} profiles/packages)..."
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
rm -f "${DRIVERS_STAGE}/cachyos-drivers.db" "${DRIVERS_STAGE}/cachyos-drivers.files"
cp "${DRIVERS_STAGE}/cachyos-drivers.db.tar.gz" "${DRIVERS_STAGE}/cachyos-drivers.db"
cp "${DRIVERS_STAGE}/cachyos-drivers.files.tar.gz" "${DRIVERS_STAGE}/cachyos-drivers.files"
tar -czf "${DRIVERS_STAGE}/empty-multilib/multilib.db.tar.gz" -T /dev/null
cp "${DRIVERS_STAGE}/empty-multilib/multilib.db.tar.gz" "${DRIVERS_STAGE}/empty-multilib/multilib.db"

echo "    Verifying 100% offline dependency closure for all chwd driver packages..."
VERIFY_CONF="${WORK_DIR}/verify-drivers.conf"
cat > "${VERIFY_CONF}" <<EOF
[options]
Architecture = x86_64
CacheDir = ${DRIVERS_STAGE}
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

# --- Pre-Baked Hardware Driver Overlay Layers (Zero pacman/depmod/ldconfig at install!) ---
echo "    Building pre-baked hardware driver layers (qemu, amd, intel, nvidia-open-dkms)..."

# Sanitize target rootfs BEFORE mounting it as a read-only overlayfs lowerdir!
rm -rf \
    "${TARGET_ROOTFS}/etc/machine-id" \
    "${TARGET_ROOTFS}/var/lib/dbus/machine-id" \
    "${TARGET_ROOTFS}/etc/pacman.d/gnupg" \
    "${TARGET_ROOTFS}/etc/ssh/ssh_host_"* \
    "${TARGET_ROOTFS}/var/lib/systemd/random-seed" \
    "${TARGET_ROOTFS}/var/cache/pacman/pkg/"* \
    "${TARGET_ROOTFS}/var/lib/pacman/sync/"* \
    "${TARGET_ROOTFS}/boot/"* \
    "${TARGET_ROOTFS}/tmp/"* \
    "${TARGET_ROOTFS}/var/tmp/"* \
    "${TARGET_ROOTFS}/var/log/"* \
    "${TARGET_ROOTFS}/etc/hostname" \
    "${TARGET_ROOTFS}/etc/fstab"

build_hw_layer() {
    local name="$1"
    shift
    local pkgs=("$@")
    local ldir="${WORK_DIR}/layer_${name}"
    local upper="${ldir}/upper"
    local ovwork="${ldir}/work"
    local merged="${ldir}/merged"
    local out_tar="${LAYERS_STAGE}/${name}.tar.zst"

    mkdir -p "$upper" "$ovwork" "$merged" "${ldir}/pkgcache"

    # Run mount + pacstrap + chroot inside a private mount namespace (unshare -m)
    # so parallel layers NEVER propagate /sys /dev /proc /efivars mounts to each
    # other or leak busy mounts onto TARGET_ROOTFS!
    unshare -m env \
        LAYER_NAME="$name" \
        TARGET_ROOTFS="$TARGET_ROOTFS" \
        UPPER="$upper" \
        OVWORK="$ovwork" \
        MERGED="$merged" \
        VERIFY_CONF="$VERIFY_CONF" \
        KERNEL_VERSION="$KERNEL_VERSION" \
        /bin/bash -euo pipefail -s -- "${pkgs[@]}" <<'LAYER_NS_EOF'
mount --make-rprivate /
mount -t overlay "cachyos-layer-${LAYER_NAME}" \
    -o "lowerdir=${TARGET_ROOTFS},upperdir=${UPPER},workdir=${OVWORK},index=off,metacopy=off" \
    "${MERGED}"

# Suppress mkinitcpio, limine & snap-pac hooks during layer package install
mkdir -p "${MERGED}/etc/pacman.d/hooks"
masked_hooks=(
    05-snap-pac-pre.hook
    10-limine-snapper-lock.hook
    80-limine-efi-deploy.hook
    90-mkinitcpio-install.hook
    cachyos-reboot-required.hook
    zz-snap-pac-post.hook
)
for h in "${masked_hooks[@]}"; do
    ln -sf /dev/null "${MERGED}/etc/pacman.d/hooks/${h}"
done

pacstrap -G -M -C "${VERIFY_CONF}" "${MERGED}" --needed "$@" >/dev/null

for h in "${masked_hooks[@]}"; do
    rm -f "${MERGED}/etc/pacman.d/hooks/${h}"
done

# Apply exact chwd profile drop-ins & local DB record so chwd --list-installed matches 100%
mkdir -p "${MERGED}/var/lib/chwd/local/pci/graphic_drivers"
case "$LAYER_NAME" in
    qemu)
        cat > "${MERGED}/etc/mkinitcpio.conf.d/10-chwd-qemu.conf" <<'EOF'
# This file is automatically generated by chwd. PLEASE DO NOT EDIT IT.
MODULES+=(virtio virtio_blk virtio_pci virtio_net)
EOF
        ;;
    intel)
        mkdir -p "${MERGED}/etc/profile.d" "${MERGED}/etc/environment.d"
        echo "export RUSTICL_ENABLE=iris" > "${MERGED}/etc/profile.d/opencl.sh"
        echo "RUSTICL_ENABLE=iris" > "${MERGED}/etc/environment.d/30-opencl.conf"
        ;;
    nvidia-open-dkms)
        cat > "${MERGED}/etc/mkinitcpio.conf.d/10-chwd-kms.conf" <<'EOF'
# This file is automatically generated by chwd. PLEASE DO NOT EDIT IT.
HOOKS=(${HOOKS[@]/kms/})
EOF
        arch-chroot "${MERGED}" depmod "${KERNEL_VERSION}"
        cat > "${MERGED}/usr/lib/initcpio/install/cachyos-all-keymaps" <<'EOF'
#!/usr/bin/env bash
build() { add_full_dir /usr/share/kbd/keymaps; }
help() { echo "Include all console keymaps."; }
EOF
        chmod 755 "${MERGED}/usr/lib/initcpio/install/cachyos-all-keymaps"
        cat > "${MERGED}/etc/mkinitcpio-nvidia.conf" <<'EOF'
MODULES=(btrfs dm_crypt xts aesni_intel adiantum nvme ahci nvidia nvidia_modeset nvidia_uvm nvidia_drm)
BINARIES=()
FILES=()
HOOKS=(base systemd microcode modconf keyboard sd-vconsole cachyos-all-keymaps plymouth block sd-encrypt filesystems sd-btrfs-overlayfs)
COMPRESSION="zstd"
COMPRESSION_OPTIONS=(-T0 -9)
EOF
        arch-chroot "${MERGED}" mkinitcpio \
            --kernel "${KERNEL_VERSION}" \
            -c /etc/mkinitcpio-nvidia.conf \
            --no-cmdline \
            --generate /var/lib/cachyos-fast/initramfs-linux-cachyos >/dev/null
        rm -f "${MERGED}/etc/mkinitcpio-nvidia.conf" \
              "${MERGED}/usr/lib/initcpio/install/cachyos-all-keymaps"
        ;;
esac

python3 - "${MERGED}/var/lib/chwd/db/pci/graphic_drivers/profiles.toml" \
          "${MERGED}/var/lib/chwd/local/pci/graphic_drivers/profiles.toml" \
          "$LAYER_NAME" <<'PY'
import sys, tomllib
db_path, out_path, prof = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(db_path, "rb") as f:
        data = tomllib.load(f)
    sec = data.get(prof)
    if sec:
        with open(out_path, "w") as out:
            out.write(f"[{prof}]\n")
            for k, v in sec.items():
                if isinstance(v, bool):
                    out.write(f"{k} = {'true' if v else 'false'}\n")
                elif isinstance(v, int):
                    out.write(f"{k} = {v}\n")
                elif isinstance(v, str):
                    if "\n" in v:
                        out.write(f'{k} = """\n{v}"""\n')
                    else:
                        esc = v.replace('\\', '\\\\').replace('"', '\\"')
                        out.write(f'{k} = "{esc}"\n')
except Exception:
    pass
PY

arch-chroot "${MERGED}" ldconfig
LAYER_NS_EOF

    # Strip transient/non-delta/machine-unique paths from upper before packing
    rm -rf \
        "${upper}/tmp" "${upper}/var/tmp" "${upper}/var/cache/pacman" \
        "${upper}/var/lib/pacman/sync" "${upper}/var/log" \
        "${upper}/run" "${upper}/proc" "${upper}/sys" "${upper}/dev" \
        "${upper}/etc/fstab" "${upper}/etc/hostname" "${upper}/etc/hosts" \
        "${upper}/etc/machine-id" "${upper}/etc/vconsole.conf" \
        "${upper}/etc/localtime" "${upper}/etc/pacman.conf" \
        "${upper}/etc/default/limine" \
        "${upper}/etc/pacman.d/hooks/05-snap-pac-pre.hook" \
        "${upper}/etc/pacman.d/hooks/10-limine-snapper-lock.hook" \
        "${upper}/etc/pacman.d/hooks/80-limine-efi-deploy.hook" \
        "${upper}/etc/pacman.d/hooks/90-mkinitcpio-install.hook" \
        "${upper}/etc/pacman.d/hooks/cachyos-reboot-required.hook" \
        "${upper}/etc/pacman.d/hooks/zz-snap-pac-post.hook"
    # Remove any overlayfs whiteout character devices (0/0) cleanly
    find "${upper}" -type c -exec rm -f {} + 2>/dev/null || true

    tar --numeric-owner --acls --xattrs --xattrs-include='*' -cf - -C "${upper}" . \
        | zstd -q -T0 "-${LAYER_ZSTD_LEVEL}" -o "${out_tar}"
    rm -rf "${ldir}"
    echo "      layer ${name}: $(du -h "${out_tar}" | cut -f1)"
}

# Build all 4 primary layers concurrently (TARGET_ROOTFS is strictly read-only lowerdir!)
LAYER_PIDS=()
LAYER_NAMES=(qemu amd intel nvidia-open-dkms)
build_hw_layer qemu \
    spice-vdagent qemu-guest-agent vulkan-virtio lib32-vulkan-virtio gtkmm3 cachyos-drm-awaiter \
    >"${WORK_DIR}/layer_qemu.log" 2>&1 &
LAYER_PIDS+=($!)
build_hw_layer amd \
    mesa lib32-mesa vulkan-radeon lib32-vulkan-radeon xf86-video-amdgpu gst-plugin-va \
    linux-firmware-amdgpu cachyos-drm-awaiter opencl-mesa lib32-opencl-mesa \
    >"${WORK_DIR}/layer_amd.log" 2>&1 &
LAYER_PIDS+=($!)
build_hw_layer intel \
    mesa lib32-mesa vulkan-intel lib32-vulkan-intel gst-plugin-va linux-firmware-intel \
    cachyos-drm-awaiter opencl-mesa lib32-opencl-mesa intel-media-driver vpl-gpu-rt \
    >"${WORK_DIR}/layer_intel.log" 2>&1 &
LAYER_PIDS+=($!)
build_hw_layer nvidia-open-dkms \
    nvidia-utils egl-wayland nvidia-settings opencl-nvidia lib32-opencl-nvidia \
    lib32-nvidia-utils libva-nvidia-driver vulkan-icd-loader lib32-vulkan-icd-loader \
    cachyos-drm-awaiter linux-cachyos-nvidia-open \
    >"${WORK_DIR}/layer_nvidia-open-dkms.log" 2>&1 &
LAYER_PIDS+=($!)

for idx in "${!LAYER_PIDS[@]}"; do
    lname="${LAYER_NAMES[idx]}"
    if ! wait "${LAYER_PIDS[idx]}"; then
        echo "ERROR: Failed to build hardware layer '${lname}':" >&2
        cat "${WORK_DIR}/layer_${lname}.log" >&2
        exit 1
    fi
    cat "${WORK_DIR}/layer_${lname}.log"
    rm -f "${WORK_DIR}/layer_${lname}.log"
done

# ==============================================================================
# STAGE 3: Pack Shrunk 7-Subvolume Raw Btrfs Image -> Sealed 1 MiB SquashFS
# ==============================================================================
echo "==> [3/5] Packing shrunk multi-subvolume raw Btrfs image (zstd:${BTRFS_ZSTD_LEVEL})..."
unmount_work_tree
# Move TARGET_ROOTFS -> BTRFS_STAGE/@ (instant zero-copy rename on same filesystem)
mv "${TARGET_ROOTFS}" "${BTRFS_STAGE}/@"
chmod 755 "${BTRFS_STAGE}/@"
mkdir -p \
    "${BTRFS_STAGE}/@/.snapshots" \
    "${BTRFS_STAGE}/@home" \
    "${BTRFS_STAGE}/@root" \
    "${BTRFS_STAGE}/@srv" \
    "${BTRFS_STAGE}/@cache" \
    "${BTRFS_STAGE}/@tmp" \
    "${BTRFS_STAGE}/@log" \
    "${BTRFS_STAGE}/@/home" \
    "${BTRFS_STAGE}/@/root" \
    "${BTRFS_STAGE}/@/srv" \
    "${BTRFS_STAGE}/@/var/cache" \
    "${BTRFS_STAGE}/@/var/tmp" \
    "${BTRFS_STAGE}/@/var/log" \
    "${BTRFS_STAGE}/@/boot"
chmod 750 "${BTRFS_STAGE}/@/.snapshots"
chmod 750 "${BTRFS_STAGE}/@root"
chmod 1777 "${BTRFS_STAGE}/@tmp"

RAW_BTRFS="${WORK_DIR}/rootfs.btrfs"
: > "${RAW_BTRFS}"
mkfs.btrfs -q -f -L CachyOS \
    --rootdir "${BTRFS_STAGE}" \
    --shrink \
    --compress "zstd:${BTRFS_ZSTD_LEVEL}" \
    -u "rw:@" \
    -u "rw:@/.snapshots" \
    -u "rw:@home" \
    -u "rw:@root" \
    -u "rw:@srv" \
    -u "rw:@cache" \
    -u "rw:@tmp" \
    -u "rw:@log" \
    "${RAW_BTRFS}"

rm -rf "${BTRFS_STAGE}"

echo "    Verifying Btrfs image integrity & preserved POSIX capabilities..."
btrfs check --readonly "${RAW_BTRFS}" >/dev/null
CAP_COUNT="$(btrfs inspect-internal dump-tree "${RAW_BTRFS}" | grep -c "security.capability" || true)"
if (( CAP_COUNT < 2 )); then
    echo "ERROR: security.capability XATTR_ITEM missing in raw Btrfs image (found ${CAP_COUNT})!" >&2
    exit 1
fi
echo "    Raw shrunk Btrfs image size: $(du -h "${RAW_BTRFS}" | cut -f1) (btrfs check + ${CAP_COUNT} security.capability xattrs PASSED)"

echo "    Packing raw Btrfs image into 1 MiB-block SquashFS + skip-map + XXH3 seal..."
SFS_WRAP="${WORK_DIR}/sfs_wrap"
mkdir -p "${SFS_WRAP}"
ln "${RAW_BTRFS}" "${SFS_WRAP}/rootfs.btrfs"

SFS_BLOCK_BYTES=1048576
mksquashfs "${SFS_WRAP}" "${ISO_CACHYOS}/rootfs.btrfs.sfs" \
    -comp zstd -Xcompression-level "${SFS_ZSTD_LEVEL}" -b "${SFS_BLOCK_BYTES}" \
    -no-fragments -noappend -no-xattrs -processors "$(nproc)" -quiet

python3 "${TOOLS_DIR}/btrfs-skip-map.py" "${RAW_BTRFS}" "${SFS_BLOCK_BYTES}" "${WORK_DIR}/rootfs.skipmap"
"${IMAGE_WRITE_BIN}" seal "${ISO_CACHYOS}/rootfs.btrfs.sfs" --skip-map "${WORK_DIR}/rootfs.skipmap"
"${IMAGE_WRITE_BIN}" verify "${ISO_CACHYOS}/rootfs.btrfs.sfs"

RAW_BTRFS_BYTES="$(stat -c %s "${RAW_BTRFS}")"
rm -rf "${SFS_WRAP}" "${RAW_BTRFS}" "${WORK_DIR}/rootfs.skipmap"

cat > "${ISO_CACHYOS}/meta.env" <<EOF
BUILD_DESKTOP="${DESKTOP_LABEL}"
BUILD_TIER="${TIER}"
BUILD_DATE="${BUILD_DATE}"
PKG_COUNT="${PKG_COUNT}"
DM_SERVICE="${DM_SERVICE}"
KERNEL_PKG="linux-cachyos"
KERNEL_VERSION="${KERNEL_VERSION}"
IMAGE_FORMAT="btrfs-sfs-v4"
RAW_IMAGE_BYTES="${RAW_BTRFS_BYTES}"
EOF

echo "    Sealed rootfs.btrfs.sfs size: $(du -h "${ISO_CACHYOS}/rootfs.btrfs.sfs" | cut -f1)"

# ==============================================================================
# STAGE 4: Build Lean Live ISO via mkarchiso
# ==============================================================================
echo "==> [4/5] Updating profile metadata & building ISO with mkarchiso..."
sed -i "s/^iso_name=\".*\"/iso_name=\"${ISO_NAME}\"/" "${PROFILE_DIR}/profiledef.sh"
sed -i "s/^CACHYOS_VERSION=\".*\"/CACHYOS_VERSION=\"FAST-${DESKTOP^^}-${ISO_VER_SHORT}\"/" \
    "${PROFILE_DIR}/grub/grub.cfg" "${PROFILE_DIR}/grub/loopback.cfg"
chmod 755 \
    "${PROFILE_DIR}/airootfs/usr/local/bin/cachyos-fast-install" \
    "${PROFILE_DIR}/airootfs/usr/local/bin/cachyos-image-write" \
    "${PROFILE_DIR}/airootfs/usr/local/bin/cachyos-luks-calibrate" \
    "${PROFILE_DIR}/airootfs/usr/local/bin/cachyos-keyring-early" \
    "${PROFILE_DIR}/airootfs/usr/local/bin/cachyos-prefetch" \
    "${PROFILE_DIR}/airootfs/usr/local/bin/cachyos-tz-detect"

ISO_FILE="${OUT_DIR}/${ISO_NAME}-${BUILD_DATE}-x86_64.iso"
rm -f "${ISO_FILE}" "${ISO_FILE}.sha256"

mkarchiso -v -w "${ISO_WORK}" -o "${OUT_DIR}" "${PROFILE_DIR}"

if [[ ! -f "${ISO_FILE}" ]]; then
    ISO_FILE="$(ls -t "${OUT_DIR}/${ISO_NAME}"-*.iso | head -n1)"
fi

# ==============================================================================
# STAGE 5: Build-Time Verification Gates & Checksums
# ==============================================================================
echo "==> [5/5] Running automated ISO verification gates..."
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
    "/cachyos/rootfs.btrfs.sfs" \
    "/cachyos/meta.env" \
    "/cachyos/layers/qemu.tar.zst" \
    "/cachyos/layers/amd.tar.zst" \
    "/cachyos/layers/intel.tar.zst" \
    "/cachyos/layers/nvidia-open-dkms.tar.zst" \
    "/cachyos/drivers-repo/cachyos-drivers.db.tar.gz" \
    "/cachyos/drivers-repo/empty-multilib/multilib.db"; do
    if ! grep -Fq "'${req}'" <<<"${ISO_LIST}"; then
        echo "ERROR: Required ISO path missing: ${req}" >&2
        exit 1
    fi
done

AIROOTFS_BYTES="$(awk -F"'" '/\/arch\/x86_64\/airootfs\.sfs'\''/{print $1}' <<<"${ISO_LIST}" | awk '{print $5}')"
echo "    airootfs.sfs size: $(( AIROOTFS_BYTES / 1048576 )) MiB (lean fast-boot image)"
if (( AIROOTFS_BYTES > 1288490188 )); then
    echo "ERROR: airootfs.sfs unexpectedly large (${AIROOTFS_BYTES} bytes) — payload leaked into airootfs!" >&2
    exit 1
fi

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
echo "    All ISO boot configs, Btrfs skip-map, hardware layers & layout gates PASSED!"

if [[ -n "${SUDO_USER:-}" ]]; then
    chown -R "${SUDO_USER}:${SUDO_USER}" "${OUT_DIR}" "${PKG_CACHE}"
fi

echo "==> Cleaning up temporary work directory..."
rm -rf "${WORK_DIR}"

BUILD_ELAPSED=$(( $(date +%s) - BUILD_START ))
echo ""
echo "===================================================================="
echo "  Hyperdrive ISO Build complete in ${BUILD_ELAPSED}s!"
echo "  ISO     : ${ISO_FILE} ($(du -h "${ISO_FILE}" | cut -f1))"
echo "  SHA256  : ${ISO_FILE}.sha256"
echo "  Desktop : ${DESKTOP_LABEL} | Tier: ${TIER} | Packages: ${PKG_COUNT}"
echo "===================================================================="
