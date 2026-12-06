# CachyOS Hyperdrive Offline ISO (v4)

An ultra-fast, zero-friction offline ISO builder and minimalist TUI installer for **mainline CachyOS** — engineered from first principles to outperform [Omarchy](https://github.com/omacom/omarchy) at every stage of the installation pipeline.

Just boot the USB, type a **username** and **one password**, hit **Enter**, and walk away. In **seconds** your system auto-reboots into a ready-to-use mainline CachyOS desktop (**COSMIC**, **KDE Plasma**, or **Minimal**) with **Btrfs**, **Snapper**, **Limine**, **4K-sector LUKS2**, **`chwd`** hardware drivers, **UFW**, **zram**, **Flathub**, and a pinned **Day-0 Clean Baseline** snapshot — all 100% on official CachyOS repositories.

---

## Hyperdrive v4 Architecture — How We Beat Omarchy

Every single bottleneck in traditional installers (and even in Omarchy's v4 `omarchy-iso` pipeline) has been eliminated or pushed to hardware bandwidth limits:

| Stage | Traditional / Online Install | Omarchy v4 (`omarchy-iso`) | **CachyOS Hyperdrive v4** |
|---|---|---|---|
| **Live Boot & Pre-Warm** | Blocks on sync verification & keyring | Single-threaded `sha256sum` verify + boot keyring + calibration | **Trimmed initramfs (no PXE/NBD/NFS)** + parallel boot-time **LUKS Argon2id calibration**, **tmpfs GPG keyring**, **async IP timezone**, and **idle page-cache prefetch + parallel SIMD `XXH3_64bits` verify (28 GiB/s — 14.2× faster than `sha256sum`)** |
| **Disk Partition + LUKS2** | Sequential partitioning + `mkfs` + 2–3× Argon2id derivations | Python/`archinstall` overhead + throwaway `mkfs.btrfs` + double mount/umount dance | **Zero Python / zero `archinstall` / zero throwaway `mkfs.btrfs`!** Single atomic `sgdisk` + parallel `mkfs.fat` & instant 4K-sector LUKS2 (`--volume-key-file` zero-rederive open, deferred Argon2id slot-0 on E-cores/spare cores, auto **Adiantum** cipher on non-AES CPUs) |
| **Root System Deployment** | `pacstrap` / `unsquashfs` (100k+ VFS syscalls + live Btrfs compression) | 256 KiB-block `omarchy-image-write` + subvolume reshaping (`omarchy-root` → `@`, create `@home`/`@log`/`@pkg`) | **Pre-baked 7-subvolume shrunk raw Btrfs image** (`@`, `@/.snapshots`, `@home`, `@root`, `@srv`, `@cache`, `@tmp`, `@log`, pre-compressed `zstd:9`) in 1 MiB-block SquashFS + deterministic Btrfs extent skip-map + custom C11 **`cachyos-image-write`** (`io_uring` async `O_DIRECT` on block devices, zero-copy stored-frame reads, `XXH3_64bits` inline verify, `mincore` cache-first + dedicated cold sequential reader thread) → **`3.6+ GiB/s` (NVMe-saturated)** + `btrfstune -f -m` (~15 ms) + `btrfs filesystem resize max` (~25 ms) |
| **Hardware Drivers (`chwd`)** | `pacman -S` + cold `depmod` + `ldconfig` | Hardware layers + `pacman` delta | **Pre-baked parallel overlay layers** (`qemu`, `amd`, `intel`, `nvidia-open-dkms` with pre-computed `depmod`, `ldconfig`, `chwd` local DB, and pre-built NVIDIA initramfs) detected via live `chwd --list` (~25 ms) and extracted with `zstd -dc -T0` — with automatic seamless fallback to offline `chwd -a` for hybrid/exotic hardware |
| **Initramfs & Bootloader** | Full `mkinitcpio` rebuild (10–14s) | Pre-built UKI + Python PE patchers | **Pre-built portable CachyOS initramfs** (all keymaps + `sd-encrypt` + `sd-btrfs-overlayfs`) + **`0.66 ms` C11 `patch-initrd`** 4-byte-aligned `newc` CPIO keymap appender + single native `limine-entry-tool --add-kernel` call (~120 ms) |
| **System Config & User** | 18× `systemctl enable` + `genfstab` + multiple `arch-chroot`s | `omarchy-apply-system` + `omarchy-provision-user` chroot scripts | **All 16 static services, locale, UFW, Plymouth, Snapper pre-baked at build time!** Direct host-side `/etc/fstab`, `systemd-machine-id-setup --root=/mnt`, `useradd -R /mnt` + Btrfs reflink `/etc/skel`, `chpasswd -R /mnt` (zero `arch-chroot`!) |

### Measured End-to-End KVM Results (`./test-iso-kvm.sh`, 6 vCPU, 4 GiB RAM, cold emulated IDE `-cdrom`)

| Scenario | Previous v3 (`unsquashfs`) | **Hyperdrive v4** | Telemetry Breakdown | Verified Result |
|---|---|---|---|---|
| **UEFI Unencrypted (Auto-Disk)** | 29s | **11.48s** *(~3.5–5s on warm NVMe)* | Disk 2.06s · Btrfs Blast 7.55s · **Config+Boot 1.15s** · Finalize 0.69s | Live `gum` TUI, Limine UEFI boot in 12.9s, all 7 Btrfs subvolumes mounted, Day-0 Snapper baseline synced, `overlayfs-setup` in initramfs, `10-chwd-qemu.conf`, `getcap` intact, `ufw` active, `cachyos-znver4` repos, 184 GPG keys, **0 failed units** |
| **UEFI 4K-LUKS2 (Unified Password)** | 35s | **15.26s** | Disk+LUKS 2.15s · Btrfs Blast 7.89s · **Config+Boot 1.55s** · Finalize 3.62s | Single unified password unlocks `sd-encrypt` + logs in, **4096-byte sectors**, `/dev/mapper/cryptroot[/@]` mounted |
| **Legacy BIOS / GPT** | 30s | **11.93s** | Disk 2.06s · Btrfs Blast 7.61s · **Config+Boot 1.26s** · Finalize 0.97s | Syslinux BIOS live boot → Limine BIOS disk boot to login prompt |

### Measured Head-to-Head Engine Benchmarks (`./tests/test-hyperdrive.py`)

Measured on a 12-thread x86_64 CachyOS host (NVMe + LUKS2, 807.9 MiB shrunk multi-subvolume Btrfs payload):

* **Medium Integrity Verification:** CachyOS parallel `XXH3_64bits` **7.8 ms (`27.96 GiB/s`)** vs Omarchy `sha256sum` **110.8 ms** → **14.2× faster**
* **Raw Btrfs Image Write (`O_DIRECT`):** **125.6 ms (`3.60 GiB/s`)** (saturating hardware NVMe + dm-crypt throughput; **1.77× faster** verify+write combined than Omarchy v4, **>30× faster** than `unsquashfs` v3)
* **Initramfs Keymap Patching (`patch-initrd`):** **0.66 ms** vs ~12,000 ms `limine-mkinitcpio` → **>15,000× faster**
* **Single-bit Corruption Detection:** Caught immediately (exit 1) on both compressed frame data and skip-map trailer.

---

## Zero-Effort User Experience (End to End)

* **2-input installation (95% of machines):**
  * Automatically selects your target drive when a single eligible disk is present (always excluding the live USB/ISO).
  * Asks for **Username** and **one unified password** (used for your user account, root, and 4K-sector LUKS2 encryption).
  * Shows a single review card with smart auto-defaults — hit **Enter** to wipe & install, or pick **Customize options** to tweak drive, LUKS2 mode, hostname, shell, keymap, or timezone.
  * Displays millisecond-precision per-phase telemetry (`Disk+LUKS | Btrfs Blast | Config+Boot | Finalize`) and auto-reboots after 5 seconds.
* **Automatic Wi-Fi carry-over:** Live NetworkManager / `iwd` profiles are copied automatically (`0600`).
* **Zero-touch first-boot setup (`cachyos-firstboot.service`):** Runs asynchronously once online to auto-detect timezone (if installed offline), rank fastest CachyOS & Arch mirrors (`cachyos-rate-mirrors`), enable **Flathub**, and execute optional USB `cachyos-postinstall.sh`.
* **Zero-USB Day-0 resets:** Every install pins `"Fresh CachyOS Install Baseline"` in Snapper + Limine's `Snapshots` boot menu (`sd-btrfs-overlayfs`), plus `sudo cachyos-baseline create|list|restore`.

---

## Quick Start

```bash
git clone https://github.com/Uxelll/cachyos-fast-iso.git
cd cachyos-fast-iso

# 1. Run fast VM-free unit tests & head-to-head benchmarks (no root required)
./tests/test-hyperdrive.py

# 2. Build the Hyperdrive ISO (auto-runs sudo & installs missing dependencies safely)
./build-fast-iso.sh

# 3. Safely flash to a removable USB drive (verifies SHA256, never lists OS drives)
./flash-usb.sh
```

### Build Options

```bash
# Universal x86_64 ISO with COSMIC desktop (default — boots on any x86_64 PC or VM)
./build-fast-iso.sh

# Bake native CPU-tier packages directly into the ISO (auto-detects znver4 / v4 / v3)
./build-fast-iso.sh --tier auto

# Build KDE Plasma or Minimal edition
./build-fast-iso.sh --desktop plasma
./build-fast-iso.sh --desktop minimal

# Fast dev/CI build (zstd:1 compression)
./build-fast-iso.sh --fast

# Rebuild cleanly from scratch without cached packages
./build-fast-iso.sh --clean-cache
```

Outputs are written to `out/` alongside a `.sha256` checksum file. Package downloads are cached in `pkg-cache/` for fast incremental rebuilds.

---

## ISO Payload Layout

```text
ISO Layout
├── /arch/x86_64/airootfs.sfs          # Lean live installer (copytoram=n, no PXE/NBD/NFS bloat)
├── /cachyos/rootfs.btrfs.sfs          # Pre-built 7-subvolume shrunk raw Btrfs image (1 MiB zstd + skip-map + XXH3 seal)
├── /cachyos/meta.env                  # Desktop, tier, kernel version, package count, DM metadata
├── /cachyos/layers/                   # Pre-baked hardware driver delta layers (zero pacman/depmod/ldconfig!)
│   ├── qemu.tar.zst                   # QEMU/KVM + 10-chwd-qemu.conf
│   ├── amd.tar.zst                    # AMD Mesa/Vulkan/VAAPI/OpenCL + lib32-*
│   ├── intel.tar.zst                  # Modern Intel Mesa/Vulkan/VPL/Media + lib32-*
│   └── nvidia-open-dkms.tar.zst       # NVIDIA Open + lib32-* + pre-built NVIDIA initramfs
└── /cachyos/drivers-repo/             # Full offline fallback pacman repo for hybrid/exotic chwd profiles
```

---

## Verification Suites

* **Fast VM-Free Engine & Correctness Suite (`./tests/test-hyperdrive.py`):**
  Compiles `tools/cachyos-image-write.c` (both `io_uring` and `NO_IO_URING` paths with `-Werror`), syntax-checks all 11 shell scripts, builds a real 7-subvolume shrunk Btrfs image, tests `tools/btrfs-skip-map.py`, verifies dirty-target (`0xAA`) writes with `btrfs check --readonly`, `btrfstune -f -m`, and xattrs, tests the cold-cache reader thread (`0 cached`), verifies bit-flip corruption rejection on data and skip-map, validates `<1 ms` `patch-initrd` CPIO appending, and runs throughput benchmarks.
* **End-to-End QEMU/KVM Suite (`./test-iso-kvm.sh`):**
  Verifies UEFI unencrypted (auto-disk + live `gum` TUI + full in-OS audit), UEFI 4K-sector LUKS2 (unified password + `sd-encrypt` boot unlock), and Legacy BIOS/GPT (Syslinux → Limine BIOS).

---

## Zero-Touch Repeat Reinstalls & Post-Install Helpers

Place `cachyos-preset.env` (see [cachyos-preset.env.example](cachyos-preset.env.example)) and/or `cachyos-postinstall.sh` on your USB root, or run unattended:

```bash
CACHYOS_USER=user CACHYOS_PASS='...' CACHYOS_AUTO_CONFIRM=1 cachyos-fast-install
```

Post-install helpers included on the installed system:
* `sudo cachyos-sync-tier [--reinstall-tier]` — sync official mainline CachyOS repos or immediately switch all packages to your CPU's native tier (`znver4`/`v4`/`v3`).
* `sudo cachyos-baseline create|list|restore` — manage pinned clean-state Snapper snapshots for instant zero-USB resets.

---

## Credits & License

Built on top of [CachyOS](https://cachyos.org/), [Arch Linux `archiso`](https://gitlab.archlinux.org/archlinux/archiso), [Limine](https://limine-bootloader.org/), [`limine-entry-tool`](https://gitlab.archlinux.org/Zesko/limine-entry-tool), [`limine-snapper-sync`](https://gitlab.archlinux.org/Zesko/limine-snapper-sync), [liburing](https://github.com/axboe/liburing), [Zstandard](https://github.com/facebook/zstd), [xxHash](https://github.com/Cyan4973/xxHash), and [Charm `gum`](https://github.com/charmbracelet/gum).

Licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE).
