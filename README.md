# CachyOS Fast Offline ISO

An Omarchy-inspired, ultra-fast offline ISO builder and streamlined TUI installer for **mainline CachyOS** — engineered for people who frequently reinstall their systems.

It installs a complete, genuine mainline CachyOS system (**COSMIC**, **KDE Plasma**, or **Minimal** + **Btrfs** + **Snapper** + **Limine** + **`chwd`** hardware drivers + optional **LUKS2**) in **~30 seconds** with zero internet required during installation, while keeping you 100% on official CachyOS repositories.

---

## Why This Exists

The official CachyOS ISO is a netinstall: every reinstall downloads hundreds of packages live and walks through a multi-step wizard. **CachyOS Fast Offline ISO** eliminates both bottlenecks without diverging from upstream CachyOS:

* **~30-second offline installs:** Instead of running `pacstrap` over 800+ packages on every install, `build-fast-iso.sh` pre-builds a clean, signature-verified mainline CachyOS rootfs (`rootfs.sfs`) and extracts it across all CPU cores (`unsquashfs -xattrs`) directly into CachyOS's Btrfs subvolumes.
* **Fast boot (no 4 GB RAM copy):** `rootfs.sfs` and the offline `chwd` driver repository live outside `airootfs.sfs` on `/cachyos/` with `copytoram=n`, keeping the live environment lean and boot times short.
* **100% mainline CachyOS:** Intact `/var/lib/pacman/local` database, fresh unique `/etc/machine-id` and `pacman-key` GPG master key per install, official CachyOS repositories auto-matched to your CPU microarchitecture tier (`znver4`, `x86-64-v4`, `x86-64-v3`, or base `x86_64`).
* **Zero-USB Day-0 resets:** Every installation automatically creates a pinned Snapper snapshot (`Fresh CachyOS Install Baseline`) synced into Limine's `Snapshots` boot menu (with `sd-btrfs-overlayfs` in initramfs), plus a `cachyos-baseline` CLI so you can reset back to a clean slate in seconds without plugging in a USB stick.

---

## Features

* **Streamlined `gum` TUI (`cachyos-fast-install`):** Auto-launches on `tty1` with 4 minimal prompts (Target Drive, LUKS2 Encryption, Account & Hostname, Keymap & Timezone) and automatically excludes the live USB/ISO backing disk from the wipe picker.
* **Offline Hardware Detection (`chwd`):** Runs inside `arch-chroot /mnt` against a bundled offline driver repository covering AMD, Intel (`vpl-gpu-rt`, `intel-media-sdk`, `intel-media-driver`, `libva-intel-driver-irql`, `intel-lpmd`), NVIDIA Open (`linux-cachyos-nvidia-open`, `nvidia-utils`, PRIME), Nouveau, QEMU/KVM, VirtualBox, VMware, Broadcom, and Marvell — preserving all `lib32-*` 32-bit Vulkan/Mesa/NVIDIA packages.
* **Standard CachyOS Storage & Boot Stack:**
  * Auto-sized FAT32 ESP (`4 GiB` on ≥40 GiB disks, `2 GiB` on smaller disks) mounted at `/boot`
  * Optional **LUKS2 (`argon2id`)** full-disk encryption
  * **Btrfs (`noatime,compress=zstd:1,space_cache=v2`)** with `@`, `@home`, `@root`, `@srv`, `@cache`, `@tmp`, `@log`
  * **Limine** bootloader (UEFI NVRAM + fallback `BOOTX64.EFI`, plus Legacy BIOS/GPT support)
  * **Snapper** (`cachyos-snapper-support` + `snap-pac`) + **`limine-snapper-sync`** + **`sd-btrfs-overlayfs`**
  * **UFW** firewall enabled and active out of the box, **zram-generator**, **ananicy-cpp**, **Plymouth** (`cachyos` theme)
* **Boot Compatibility:** Hybrid UEFI GRUB + Legacy BIOS Syslinux + GRUB Loopback (Ventoy GRUB2 mode) + Serial Console (`ttyS0`).
* **Post-Install Helpers:**
  * `cachyos-sync-tier` — Update from mainline CachyOS repos and optionally switch all native packages immediately to your CPU's optimized tier (`--reinstall-tier`).
  * `cachyos-baseline` — Create, list, or restore pinned clean-state Btrfs baseline snapshots.
* **Repeat-Reinstall Presets & Unattended Mode:** Load non-secret defaults from `cachyos-preset.env` (see `cachyos-preset.env.example`) or drive fully unattended installs via `CACHYOS_*` environment variables.

---

## Architecture

```text
ISO Layout
├── /arch/x86_64/airootfs.sfs          # Lean live installer environment (~927 MiB, copytoram=n)
├── /cachyos/rootfs.sfs                # Pre-built mainline CachyOS rootfs (zstd-9, xattrs preserved)
├── /cachyos/rootfs.sfs.sha256         # Integrity checksum
├── /cachyos/meta.env                  # Desktop, tier, package count, display manager metadata
└── /cachyos/drivers-repo/             # Offline delta pacman repo for chwd (incl. lib32-*)
```

During installation:
1. Partition disk (GPT), format ESP + optional LUKS2 + Btrfs subvolumes.
2. Extract `/cachyos/rootfs.sfs` across all CPU cores (`unsquashfs -f -xattrs -strict-errors`), then mount `/mnt/boot`.
3. Run `chwd` offline inside `arch-chroot /mnt` (with premature `mkinitcpio` suppressed).
4. Configure `fstab`, hostname, locale, `ufw`, `mkinitcpio` (`sd-btrfs-overlayfs` + `sd-encrypt` if LUKS), Limine, official CachyOS `pacman.conf`, and user/root passwords.
5. In parallel: initialize a fresh unique `pacman-key` GPG keyring while installing Limine, building initramfs once (`limine-mkinitcpio`), creating & syncing the Day-0 baseline snapshot, and enabling services.
6. Flush buffers and cleanly unmount.

---

## Prerequisites

Build on an Arch Linux or CachyOS `x86_64` host with:

```bash
sudo pacman -Syu --needed \
  archiso mkinitcpio-archiso squashfs-tools grub \
  arch-install-scripts pacman-contrib dosfstools mtools libisoburn libcap
```

---

## Building the ISO

```bash
git clone https://github.com/Uxelll/cachyos-fast-iso.git
cd cachyos-fast-iso

# Default: COSMIC desktop, universal x86_64 tier (works on any x86_64 PC or VM)
sudo ./build-fast-iso.sh
```

### Build Options

```bash
# Build KDE Plasma edition
sudo ./build-fast-iso.sh --desktop plasma

# Build Minimal (CLI/base) edition
sudo ./build-fast-iso.sh --desktop minimal

# Bake native CPU-tier packages directly into rootfs.sfs (e.g. AMD Zen 4/5)
sudo ./build-fast-iso.sh --desktop cosmic --tier znver4

# Supported tiers: x86_64 (default), v3, v4, znver4
# Wipe cached packages before rebuilding:
sudo ./build-fast-iso.sh --clean-cache
```

Outputs are written to `out/` alongside a `.sha256` checksum file. Package downloads are cached in `pkg-cache/` so subsequent rebuilds are fast and never leave stale packages in the offline repo.

---

## Flashing & Installing

Write the ISO to a USB drive (replace `/dev/sdX` with your USB stick) or copy it onto a **Ventoy** drive:

```bash
sudo dd bs=4M if=out/cachyos-cosmic-fast-YYYY.MM.DD-x86_64.iso of=/dev/sdX status=progress oflag=sync
```

Boot the USB — it auto-launches `cachyos-fast-install` on `tty1`.

### First Boot After Installing

```bash
# Sync and update from official mainline CachyOS repos
sudo cachyos-sync-tier --rate-mirrors

# Optional: if installed from a universal x86_64 ISO on a v3/v4/znver4 CPU,
# switch all unchanged packages immediately to your CPU's optimized tier:
sudo cachyos-sync-tier --reinstall-tier

# Create an additional clean-state snapshot after applying your personal dotfiles:
sudo cachyos-baseline create "Post-Dotfiles Clean Baseline"

# Roll back to any baseline snapshot later (no USB required):
sudo cachyos-baseline restore
```

### Unattended / Scripted Installs

All prompts can be pre-seeded via `cachyos-preset.env` (see [cachyos-preset.env.example](cachyos-preset.env.example)) or environment variables:

```bash
CACHYOS_DISK=/dev/nvme0n1 \
CACHYOS_LUKS=1 \
CACHYOS_LUKS_PASS='...' \
CACHYOS_USER=user \
CACHYOS_PASS='...' \
CACHYOS_HOSTNAME=cachyos \
CACHYOS_SHELL=fish \
CACHYOS_KEYMAP=us \
CACHYOS_TZ=UTC \
CACHYOS_AUTO_CONFIRM=1 \
CACHYOS_NO_REBOOT=1 \
cachyos-fast-install
```

---

## Benchmarks (QEMU/KVM, 6 vCPU, 4 GiB RAM)

| Scenario | Install Time | Verified Result |
|---|---|---|
| UEFI Unencrypted (COSMIC) | **29s** | Limine UEFI boot in 11.9s, 0 failed systemd units, Day-0 snapshot synced, `sd-btrfs-overlayfs` in initramfs, `chwd` + `lib32-*` installed, `ufw` active, `getcap` intact |
| UEFI LUKS2 Encrypted | **35s** | Limine UEFI boot, `sd-encrypt` passphrase unlock, `/dev/mapper/cryptroot[/@]` mounted, `zram0` active |
| Legacy BIOS / GPT | **28s** | Syslinux BIOS live boot → Limine BIOS disk boot to login prompt |

---

## Credits & License

Built on top of the incredible work of the [CachyOS](https://cachyos.org/) team ([CachyOS-Live-ISO](https://github.com/CachyOS/CachyOS-Live-ISO), `chwd`, `cachyos-settings`), [Arch Linux `archiso`](https://gitlab.archlinux.org/archlinux/archiso), [Limine](https://limine-bootloader.org/), [`limine-mkinitcpio-hook`](https://gitlab.com/Zesko/limine-entry-tool), [`limine-snapper-sync`](https://gitlab.com/Zesko/limine-snapper-sync), and [Charm `gum`](https://github.com/charmbracelet/gum).

Licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE).
