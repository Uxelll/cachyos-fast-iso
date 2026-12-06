#!/usr/bin/env bash
# shellcheck disable=SC2034

iso_name="cachyos-cosmic-fast"
iso_label="COS_FAST_$(date --date="@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y%m)"
iso_publisher="CachyOS Fast Installer <https://cachyos.org>"
iso_application="CachyOS Fast Offline Installer"
iso_version="$(date --date="@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y.%m.%d)"
install_dir="arch"
bootmodes=('bios.syslinux' 'uefi.grub')
arch="x86_64"
pacman_conf="pacman.conf"
airootfs_image_type="squashfs"
airootfs_image_tool_options=('-comp' 'zstd' '-Xcompression-level' '3' '-b' '1M')
file_permissions=(
  ["/etc/shadow"]="0:0:400"
  ["/etc/gshadow"]="0:0:400"
  ["/root"]="0:0:750"
  ["/etc/sudoers.d"]="0:0:750"
  ["/etc/sudoers.d/g_wheel"]="0:0:440"
  ["/root/.bash_profile"]="0:0:644"
  ["/usr/local/bin/cachyos-fast-install"]="0:0:755"
  ["/usr/local/bin/cachyos-image-write"]="0:0:755"
  ["/usr/local/bin/cachyos-luks-calibrate"]="0:0:755"
  ["/usr/local/bin/cachyos-keyring-early"]="0:0:755"
  ["/usr/local/bin/cachyos-prefetch"]="0:0:755"
  ["/usr/local/bin/cachyos-tz-detect"]="0:0:755"
)
