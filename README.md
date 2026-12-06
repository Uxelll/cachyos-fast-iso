# CachyOS Fast Offline ISO

An Omarchy-inspired, zero-hassle offline ISO builder and minimalist TUI installer for **mainline CachyOS** — engineered for maximum automation, minimum user effort, and ~30-second reinstalls.

Just boot the USB, type a **username** and **one password**, hit **Enter**, and walk away. In ~30 seconds your system auto-reboots into a ready-to-use mainline CachyOS desktop (**COSMIC**, **KDE Plasma**, or **Minimal**) with **Btrfs**, **Snapper**, **Limine**, **LUKS2**, **`chwd`** hardware drivers, **UFW**, **zram**, **Flathub**, and a pinned **Day-0 Clean Baseline** snapshot — all 100% on official CachyOS repositories.

---

## Zero-Effort Experience (End to End)

* **2-input installation (95% of machines):**
  * Automatically selects your target drive when a single eligible disk is present (always excluding the live USB/ISO).
  * Asks for **Username** and **one unified password** (used for your user account, root, and LUKS2 encryption).
  * Shows a single review card with smart auto-defaults — hit **Enter** to wipe & install, or pick **Customize options** if you want to tweak drive, LUKS2 mode, hostname, shell, keymap, or timezone.
  * Automatically reboots after a 5-second countdown (press any key to cancel).
* **~30-second offline installs:** Pre-built mainline CachyOS `rootfs.sfs` extracts across all CPU cores (`unsquashfs -xattrs`) directly into CachyOS's Btrfs subvolumes while `pacman-key` initializes in parallel with `limine-mkinitcpio`.
* **Automatic Wi-Fi carry-over:** If you connect to Wi-Fi in the live environment, your NetworkManager / `iwd` profiles are carried into the installed system automatically (`0600` permissions) — no re-typing Wi-Fi passwords after reboot.
* **Zero-touch first-boot setup (`cachyos-firstboot.service`):** Runs asynchronously in the background (never blocking login) as soon as internet is detected:
  1. Auto-detects and sets your local timezone if you installed offline.
  2. Ranks the fastest CachyOS & Arch mirrors (`cachyos-rate-mirrors`).
  3. Enables **Flathub** so COSMIC Store / Discover install Flatpaks immediately.
  4. Automatically runs your optional `cachyos-postinstall.sh` hook from USB (dotfiles, favorite packages, etc.).
* **Zero-USB Day-0 resets:** Every install pins a `"Fresh CachyOS Install Baseline"` Snapper snapshot synced into Limine's `Snapshots` boot menu (`sd-btrfs-overlayfs` enabled), plus `cachyos-baseline` to create or restore clean states in seconds without a USB stick.
* **Safe one-command host tooling:**
  * `./build-fast-iso.sh` — Auto-elevates with `sudo`, auto-installs missing build tools safely, supports `--tier auto` and `--desktop cosmic|plasma|minimal`.
  * `./flash-usb.sh` — Auto-picks the newest ISO, verifies SHA256, and **only** lists removable USB drives (never internal OS disks).
  * `./test-iso-kvm.sh` — Runs the full automated UEFI, LUKS2, and Legacy BIOS QEMU/KVM verification suite.

---

## Quick Start

```bash
git clone https://github.com/Uxelll/cachyos-fast-iso.git
cd cachyos-fast-iso

# 1. Build the ISO (auto-runs sudo & installs missing dependencies safely)
./build-fast-iso.sh

# 2. Safely flash to a removable USB drive (verifies SHA256, never lists OS drives)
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

# Rebuild cleanly from scratch without cached packages
./build-fast-iso.sh --clean-cache
```

Outputs are written to `out/` alongside a `.sha256` checksum file. Package downloads are cached in `pkg-cache/` for fast incremental rebuilds.

---

## Architecture

```text
ISO Layout
├── /arch/x86_64/airootfs.sfs          # Lean live installer (~927 MiB, copytoram=n)
├── /cachyos/rootfs.sfs                # Pre-built mainline CachyOS rootfs (zstd-9, xattrs preserved)
├── /cachyos/rootfs.sfs.sha256         # Integrity checksum
├── /cachyos/meta.env                  # Desktop, tier, package count, display manager metadata
└── /cachyos/drivers-repo/             # Offline delta pacman repo for chwd (incl. lib32-*)
```

### Standard CachyOS Stack Included Out of the Box
* **Bootloader:** Limine (UEFI NVRAM + fallback `BOOTX64.EFI`, plus Legacy BIOS/GPT)
* **Storage:** Auto-sized FAT32 ESP (`4 GiB` on ≥40 GiB disks, `2 GiB` on smaller disks) + optional **LUKS2 (`argon2id`)** + **Btrfs (`compress=zstd:1`)** subvolumes (`@`, `@home`, `@root`, `@srv`, `@cache`, `@tmp`, `@log`)
* **Snapshots:** Snapper (`cachyos-snapper-support` + `snap-pac`) + `limine-snapper-sync` + `sd-btrfs-overlayfs` + automatic pinned Day-0 baseline
* **Drivers (`chwd` offline in chroot):** AMD, Intel (`vpl-gpu-rt`, `intel-media-sdk`, `intel-media-driver`, `libva-intel-driver-irql`, `intel-lpmd`), NVIDIA Open (`linux-cachyos-nvidia-open`, `nvidia-utils`, PRIME), Nouveau, QEMU/KVM, VirtualBox, VMware, Broadcom, Marvell, and full `lib32-*` 32-bit Vulkan/Mesa/NVIDIA support
* **Security & Tuning:** Active **UFW** firewall (default deny incoming), **zram-generator**, **ananicy-cpp**, **Plymouth** (`cachyos`), **PipeWire**, **Bluetooth**, **NetworkManager** + **`iwd`**
* **Repositories:** Official mainline CachyOS repos auto-matched to target CPU (`znver4`, `v4`, `v3`, or base `x86_64`) with a fresh unique local `pacman-key` GPG master key per install

---

## Post-Install Commands (Optional)

Everything works automatically after boot. These helpers are pre-installed whenever you want them:

```bash
# Update from mainline CachyOS repos
sudo cachyos-sync-tier

# If installed from a universal x86_64 ISO on a v3/v4/znver4 CPU,
# immediately switch all existing packages to your CPU's optimized tier:
sudo cachyos-sync-tier --reinstall-tier

# Create a new clean-state snapshot after installing your apps/dotfiles:
sudo cachyos-baseline create "Post-Setup Clean Baseline"

# Roll back to any baseline snapshot later (no USB required):
sudo cachyos-baseline restore
```

---

## Zero-Touch Repeat Reinstalls (Presets & Hooks)

Place either or both files on your install USB root:
* **`cachyos-preset.env`** (see [cachyos-preset.env.example](cachyos-preset.env.example)) — pre-fills non-secret defaults (`CACHYOS_USER`, `CACHYOS_HOSTNAME`, `CACHYOS_KEYMAP`, `CACHYOS_TZ`, `CACHYOS_SHELL`, `CACHYOS_LUKS`, `CACHYOS_DISK`).
* **`cachyos-postinstall.sh`** — automatically installed and executed once online by `cachyos-firstboot.service` to restore dotfiles or install your personal apps.

Fully unattended scripted mode is also supported via `CACHYOS_*` environment variables:

```bash
CACHYOS_USER=user \
CACHYOS_PASS='...' \
CACHYOS_AUTO_CONFIRM=1 \
cachyos-fast-install
```

---

## Automated Verification (`./test-iso-kvm.sh`)

Verified end-to-end on QEMU/KVM (6 vCPU, 4 GiB RAM):

| Scenario | Install Time | Verified Result |
|---|---|---|
| UEFI Unencrypted (Auto-Disk) | **29s** | Single-disk auto-select, live `gum` TUI rendered, Limine UEFI boot in 12.9s, 0 failed systemd units, `cachyos-firstboot.service` enabled, Day-0 snapshot synced, `sd-btrfs-overlayfs` in initramfs, `chwd` + `lib32-*` installed, `ufw` active, `getcap` intact |
| UEFI LUKS2 (Unified Password) | **35s** | Single unified password unlocks `sd-encrypt` + logs in, `/dev/mapper/cryptroot[/@]` mounted, `zram0` active |
| Legacy BIOS / GPT | **30s** | Syslinux BIOS live boot → Limine BIOS disk boot to login prompt |

---

## Credits & License

Built on top of [CachyOS](https://cachyos.org/) ([CachyOS-Live-ISO](https://github.com/CachyOS/CachyOS-Live-ISO), `chwd`, `cachyos-settings`), [Arch Linux `archiso`](https://gitlab.archlinux.org/archlinux/archiso), [Limine](https://limine-bootloader.org/), [`limine-mkinitcpio-hook`](https://gitlab.archlinux.org/Zesko/limine-entry-tool), [`limine-snapper-sync`](https://gitlab.archlinux.org/Zesko/limine-snapper-sync), and [Charm `gum`](https://github.com/charmbracelet/gum).

Licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE).
