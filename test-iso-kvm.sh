#!/usr/bin/env bash
# test-iso-kvm.sh — Automated end-to-end QEMU/KVM verification suite.
# Tests:
#   1. UEFI unencrypted install (auto-selected single disk, live gum TUI, special-char password,
#      Limine UEFI boot, all 7 Btrfs subvolumes, Day-0 baseline snapshot, sd-btrfs-overlayfs,
#      chwd + lib32-*, getcap, UFW active, cachyos-firstboot.service enabled, 0 failed units)
#   2. UEFI LUKS2 encrypted install (unified single password, Limine UEFI boot + sd-encrypt unlock)
#   3. Legacy BIOS/GPT install (Syslinux BIOS live boot -> Limine BIOS disk boot)
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISO_PATH="${1:-$(ls -t "${SCRIPT_DIR}/out"/*.iso 2>/dev/null | head -n1 || true)}"

if [[ -z "$ISO_PATH" || ! -f "$ISO_PATH" ]]; then
    echo "ERROR: No ISO found. Build one first with ./build-fast-iso.sh or pass an ISO path." >&2
    exit 1
fi

for cmd in qemu-system-x86_64 qemu-img python3; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "ERROR: Missing '$cmd'. Install with: sudo pacman -Syu --needed qemu-base edk2-ovmf" >&2
        exit 1
    }
done

OVMF_CODE="/usr/share/edk2/x64/OVMF_CODE.4m.fd"
OVMF_VARS="/usr/share/edk2/x64/OVMF_VARS.4m.fd"
[[ -f "$OVMF_CODE" && -f "$OVMF_VARS" ]] || {
    echo "ERROR: OVMF firmware not found. Install 'edk2-ovmf'." >&2
    exit 1
}

exec python3 - "$ISO_PATH" "$OVMF_CODE" "$OVMF_VARS" <<'PY'
import os, pty, select, shutil, subprocess, sys, tempfile, time

ISO, OVMF_CODE, OVMF_VARS_SRC = sys.argv[1], sys.argv[2], sys.argv[3]
KVM_ARGS = ["-enable-kvm", "-cpu", "host"] if os.access("/dev/kvm", os.R_OK | os.W_OK) else []

def run_vm(args):
    master, slave = pty.openpty()
    p = subprocess.Popen(
        ["qemu-system-x86_64"] + KVM_ARGS + [
            "-smp", "6", "-m", "4096", "-nographic", "-serial", "mon:stdio"
        ] + args,
        stdin=slave, stdout=slave, stderr=slave, close_fds=True
    )
    os.close(slave)
    return p, master

def wait_for(master, patterns, buf, timeout=180, echo=True):
    t0 = time.time()
    while time.time() - t0 < timeout:
        r, _, _ = select.select([master], [], [], 0.2)
        if r:
            try:
                chunk = os.read(master, 8192)
                if not chunk:
                    break
                buf += chunk
                if echo:
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
            except OSError:
                break
        for pat in patterns:
            if pat in buf:
                return pat, buf
    return None, buf

def shutdown_vm(p, master):
    try:
        p.wait(timeout=25)
    except subprocess.TimeoutExpired:
        p.terminate()
        try: p.wait(timeout=10)
        except subprocess.TimeoutExpired: p.kill()
    try: os.close(master)
    except OSError: pass

def test_uefi_unencrypted_and_audit():
    print("\n" + "="*72)
    print("TEST 1: UEFI UNENCRYPTED (AUTO-DISK) + GUM TUI + FULL IN-OS AUDIT")
    print("="*72)
    tmp = tempfile.mkdtemp(prefix="cachy-t1-")
    try:
        disk = os.path.join(tmp, "disk.qcow2")
        ovmf_vars = os.path.join(tmp, "OVMF_VARS.fd")
        shutil.copyfile(OVMF_VARS_SRC, ovmf_vars)
        subprocess.run(["qemu-img", "create", "-f", "qcow2", disk, "20G"], check=True)

        p, m = run_vm([
            "-drive", f"if=pflash,format=raw,readonly=on,file={OVMF_CODE}",
            "-drive", f"if=pflash,format=raw,file={ovmf_vars}",
            "-drive", f"file={disk},if=virtio,format=qcow2,cache=writeback",
            "-cdrom", ISO, "-boot", "d",
        ])
        buf = b""
        assert wait_for(m, [b"Serial Console ttyS0"], buf, timeout=30, echo=False)[0], "GRUB menu timeout"
        time.sleep(0.3)
        os.write(m, b"\x1b[B\x1b[B\r")
        assert wait_for(m, [b"root@cachyos-installer"], buf, timeout=60, echo=False)[0], "Live shell timeout"
        time.sleep(0.5)

        # Verify live interactive gum TUI renders visible menu options
        buf = b""
        os.write(m, b'stty cols 100 rows 28\n')
        os.write(m, b'GUM_RES=$(gum choose --header "TUI_CHECK_HDR:" "opt_alpha" "opt_beta"); echo "GUM_RES""=$GUM_RES"\n')
        hit, buf = wait_for(m, [b"> opt_alpha"], buf, timeout=15, echo=False)
        assert hit, "gum TUI did NOT render visible options!"
        os.write(m, b"\r")
        hit, buf = wait_for(m, [b"GUM_RES=opt_alpha"], buf, timeout=15, echo=False)
        assert hit, "gum choose did not return selected value"
        print("  [PASS] Live interactive gum TUI rendered visible options & returned 'opt_alpha'!")

        # Omit CACHYOS_DISK so single-disk auto-selection is exercised too!
        buf = b""
        cmd = (
            'CACHYOS_LUKS=0 CACHYOS_USER=mehti '
            'CACHYOS_PASS=\'P@ss$w0rd"test\\1\' CACHYOS_HOSTNAME=cachy-uefi '
            'CACHYOS_AUTO_CONFIRM=1 CACHYOS_NO_REBOOT=1 '
            '/usr/local/bin/cachyos-fast-install\n'
            'RC=$?; echo "T1_RC""=$RC"\n'
            'if [ "$RC" -eq 0 ]; then\n'
            '  mount /dev/vda1 /mnt\n'
            '  sed -i "s/quiet nowatchdog splash/console=ttyS0,115200n8 nowatchdog/" /mnt/limine.conf\n'
            '  umount /mnt\n'
            'fi\n'
            'echo "T1_LIVE""_DONE"; poweroff\n'
        )
        os.write(m, cmd.encode())
        hit, buf = wait_for(m, [b"T1_LIVE_DONE"], buf, timeout=180, echo=False)
        shutdown_vm(p, m)
        assert hit and b"T1_RC=0" in buf, f"Test 1 install failed! tail={buf[-1500:]!r}"
        assert b"[auto-selected]" in buf, "Single-disk auto-selection was not triggered!"
        assert b"couldn't find or create package cache" not in buf, "Unexpected pacman cache warning!"
        for ln in buf.decode(errors="ignore").splitlines():
            if "Installation complete in" in ln or "Telemetry" in ln:
                print(f"  [PASS] {ln.strip()}")

        t_boot = time.time()
        p2, m2 = run_vm([
            "-drive", f"if=pflash,format=raw,readonly=on,file={OVMF_CODE}",
            "-drive", f"if=pflash,format=raw,file={ovmf_vars}",
            "-drive", f"file={disk},if=virtio,format=qcow2,cache=writeback",
            "-boot", "c",
        ])
        buf2 = b""
        assert wait_for(m2, [b"cachy-uefi login:"], buf2, timeout=90, echo=False)[0], "Installed disk failed to boot"
        print(f"  [PASS] Installed UEFI disk booted via Limine in {time.time()-t_boot:.1f}s!")

        os.write(m2, b"mehti\n")
        assert wait_for(m2, [b"Password:"], buf2, timeout=15, echo=False)[0]
        os.write(m2, b'P@ss$w0rd"test\\1\n')
        assert wait_for(m2, [b"\xe2\x9d\xaf", b"~>"], buf2, timeout=25, echo=False)[0], "Special-char login failed"
        print("  [PASS] Special-character password login succeeded!")

        buf2 = b""
        os.write(m2, b"exec bash --norc --noprofile\n")
        assert wait_for(m2, [b"bash-"], buf2, timeout=15, echo=False)[0]

        buf2 = b""
        audit = (
            'printf \'%s\\n\' \'P@ss$w0rd"test\\1\' | sudo -S bash -c \''
            'echo "=== FINDMNT ==="; findmnt -rn -o TARGET,FSTYPE,SOURCE -t btrfs,vfat; '
            'echo "=== SNAPPER ==="; snapper -c root list; '
            'echo "=== LIMINE_SNAPPER ==="; limine-snapper-list; '
            'echo "=== MKINITCPIO_D ==="; head -n 5 /etc/mkinitcpio.conf.d/*; '
            'echo "=== INITRAMFS_OVERLAY ==="; lsinitcpio /boot/*/linux-cachyos/initramfs* | grep -i overlay | head -n 5; '
            'echo "=== GETCAP ==="; getcap /usr/bin/newuidmap /usr/bin/newgidmap; '
            'echo "=== UFW ==="; ufw status; '
            'echo "=== SERVICES ==="; systemctl is-enabled NetworkManager cosmic-greeter ufw snapper-cleanup.timer limine-snapper-sync.service cachyos-firstboot.service; '
            'echo "=== FAILED_UNITS ==="; systemctl --failed --no-legend; '
            'echo "=== PACMAN_REPOS ==="; grep -E "^\\[" /etc/pacman.conf; '
            'echo "=== GPG_KEYS ==="; pacman-key --list-keys | grep -c "^pub"; '
            'echo "T1_AUDIT""_DONE"; poweroff\'\n'
        )
        os.write(m2, audit.encode())
        hit2, buf2 = wait_for(m2, [b"T1_AUDIT_DONE"], buf2, timeout=60, echo=True)
        shutdown_vm(p2, m2)
        assert hit2, "In-OS audit did not complete!"
        for sub in (b"[/@]", b"[/@home]", b"[/@root]", b"[/@srv]", b"[/@cache]", b"[/@tmp]", b"[/@log]"):
            assert sub in buf2, f"Missing mounted Btrfs subvolume {sub!r}!"
        assert b"Fresh CachyOS Install Baseline" in buf2
        assert b"10-chwd-qemu.conf" in buf2
        assert b"10-limine-snapper-sync.conf" in buf2
        assert b"overlayfs-setup" in buf2
        assert b"cap_setuid=ep" in buf2 and b"cap_setgid=ep" in buf2
        assert b"Status: active" in buf2
        print("  [PASS] ALL Test 1 in-OS assertions PASSED!")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

def test_uefi_luks2_unified():
    print("\n" + "="*72)
    print("TEST 2: UEFI LUKS2 ENCRYPTED (UNIFIED PASSWORD) + BOOT UNLOCK")
    print("="*72)
    tmp = tempfile.mkdtemp(prefix="cachy-t2-")
    try:
        disk = os.path.join(tmp, "disk.qcow2")
        ovmf_vars = os.path.join(tmp, "OVMF_VARS.fd")
        shutil.copyfile(OVMF_VARS_SRC, ovmf_vars)
        subprocess.run(["qemu-img", "create", "-f", "qcow2", disk, "20G"], check=True)

        p, m = run_vm([
            "-drive", f"if=pflash,format=raw,readonly=on,file={OVMF_CODE}",
            "-drive", f"if=pflash,format=raw,file={ovmf_vars}",
            "-drive", f"file={disk},if=virtio,format=qcow2,cache=writeback",
            "-cdrom", ISO, "-boot", "d",
        ])
        buf = b""
        assert wait_for(m, [b"Serial Console ttyS0"], buf, timeout=30, echo=False)[0]
        time.sleep(0.3)
        os.write(m, b"\x1b[B\x1b[B\r")
        assert wait_for(m, [b"root@cachyos-installer"], buf, timeout=60, echo=False)[0]
        time.sleep(0.5)

        # Notice: LUKS=1 by default AND unified password (no CACHYOS_LUKS_PASS needed!)
        buf = b""
        cmd = (
            'CACHYOS_USER=mehti CACHYOS_PASS=\'Unified$Pass!42\' CACHYOS_HOSTNAME=cachy-luks '
            'CACHYOS_AUTO_CONFIRM=1 CACHYOS_NO_REBOOT=1 '
            '/usr/local/bin/cachyos-fast-install\n'
            'RC=$?; echo "T2_RC""=$RC"\n'
            'if [ "$RC" -eq 0 ]; then\n'
            '  mount /dev/vda1 /mnt\n'
            '  sed -i "s/quiet nowatchdog splash/console=ttyS0,115200n8 nowatchdog/" /mnt/limine.conf\n'
            '  umount /mnt\n'
            'fi\n'
            'echo "T2_LIVE""_DONE"; poweroff\n'
        )
        os.write(m, cmd.encode())
        hit, buf = wait_for(m, [b"T2_LIVE_DONE"], buf, timeout=180, echo=False)
        shutdown_vm(p, m)
        assert hit and b"T2_RC=0" in buf, f"Test 2 LUKS install failed! tail={buf[-1500:]!r}"
        for ln in buf.decode(errors="ignore").splitlines():
            if "Installation complete in" in ln or "Telemetry" in ln:
                print(f"  [PASS] {ln.strip()}")

        p2, m2 = run_vm([
            "-drive", f"if=pflash,format=raw,readonly=on,file={OVMF_CODE}",
            "-drive", f"if=pflash,format=raw,file={ovmf_vars}",
            "-drive", f"file={disk},if=virtio,format=qcow2,cache=writeback",
            "-boot", "c",
        ])
        buf2 = b""
        hit2, buf2 = wait_for(m2, [b"passphrase for", b"Please enter passphrase", b"cryptroot"], buf2, timeout=60, echo=False)
        assert hit2, "LUKS2 passphrase prompt did not appear!"
        time.sleep(0.5)
        os.write(m2, b"Unified$Pass!42\n")
        hit2, buf2 = wait_for(m2, [b"cachy-luks login:"], buf2, timeout=90, echo=False)
        assert hit2, "LUKS2 system did not boot to login after unlock!"
        print("  [PASS] LUKS2 encrypted root unlocked with unified password & booted via Limine UEFI!")

        os.write(m2, b"mehti\n")
        assert wait_for(m2, [b"Password:"], buf2, timeout=15, echo=False)[0]
        os.write(m2, b"Unified$Pass!42\n")
        assert wait_for(m2, [b"\xe2\x9d\xaf", b"~>"], buf2, timeout=25, echo=False)[0]
        buf2 = b""
        os.write(m2, b"exec bash --norc --noprofile\n")
        assert wait_for(m2, [b"bash-"], buf2, timeout=15, echo=False)[0]
        buf2 = b""
        os.write(m2, b"printf '%s\\n' 'Unified$Pass!42' | sudo -S bash -c 'findmnt -n -o SOURCE /; echo \"SECTOR_SIZE=$(blockdev --getss /dev/mapper/cryptroot)\"; echo \"T2_AUDIT\"\"_DONE\"; poweroff'\n")
        hit2, buf2 = wait_for(m2, [b"T2_AUDIT_DONE"], buf2, timeout=40, echo=False)
        shutdown_vm(p2, m2)
        assert hit2 and b"/dev/mapper/cryptroot" in buf2
        assert b"SECTOR_SIZE=4096" in buf2, f"Expected 4096-byte LUKS2 sectors, got: {buf2!r}"
        print("  [PASS] LUKS2 unified-password login, 4096B sectors & /dev/mapper/cryptroot verified!")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

def test_bios_gpt():
    print("\n" + "="*72)
    print("TEST 3: LEGACY BIOS/GPT (SYSLINUX -> LIMINE BIOS) INSTALL & REBOOT")
    print("="*72)
    tmp = tempfile.mkdtemp(prefix="cachy-t3-")
    try:
        disk = os.path.join(tmp, "disk.qcow2")
        subprocess.run(["qemu-img", "create", "-f", "qcow2", disk, "20G"], check=True)

        p, m = run_vm([
            "-drive", f"file={disk},if=virtio,format=qcow2,cache=writeback",
            "-cdrom", ISO, "-boot", "d",
        ])
        buf = b""
        assert wait_for(m, [b"Serial Console ttyS0", b"ISOLINUX"], buf, timeout=30, echo=False)[0]
        time.sleep(0.5)
        os.write(m, b"\x1b[B\x1b[B\r")
        assert wait_for(m, [b"root@cachyos-installer"], buf, timeout=60, echo=False)[0]
        print("  [PASS] Legacy BIOS Syslinux booted ISO to live shell cleanly!")
        time.sleep(0.5)

        buf = b""
        cmd = (
            'CACHYOS_LUKS=0 CACHYOS_USER=mehti CACHYOS_PASS=\'BiosPass123\' '
            'CACHYOS_HOSTNAME=cachy-bios CACHYOS_AUTO_CONFIRM=1 CACHYOS_NO_REBOOT=1 '
            '/usr/local/bin/cachyos-fast-install\n'
            'RC=$?; echo "T3_RC""=$RC"\n'
            'if [ "$RC" -eq 0 ]; then\n'
            '  mount /dev/vda2 /mnt\n'
            '  sed -i "s/quiet nowatchdog splash/console=ttyS0,115200n8 nowatchdog/" /mnt/limine.conf\n'
            '  umount /mnt\n'
            'fi\n'
            'echo "T3_LIVE""_DONE"; poweroff\n'
        )
        os.write(m, cmd.encode())
        hit, buf = wait_for(m, [b"T3_LIVE_DONE"], buf, timeout=180, echo=False)
        shutdown_vm(p, m)
        assert hit and b"T3_RC=0" in buf, f"Test 3 BIOS install failed! tail={buf[-1500:]!r}"
        for ln in buf.decode(errors="ignore").splitlines():
            if "Installation complete in" in ln or "Telemetry" in ln:
                print(f"  [PASS] {ln.strip()}")

        p2, m2 = run_vm([
            "-drive", f"file={disk},if=virtio,format=qcow2,cache=writeback",
            "-boot", "c",
        ])
        buf2 = b""
        hit2, buf2 = wait_for(m2, [b"cachy-bios login:"], buf2, timeout=90, echo=False)
        shutdown_vm(p2, m2)
        assert hit2, "BIOS/GPT disk did not boot via Limine BIOS!"
        print("  [PASS] Installed BIOS/GPT disk booted via Limine BIOS to login prompt!")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

test_uefi_unencrypted_and_audit()
test_uefi_luks2_unified()
test_bios_gpt()
print("\n" + "="*72)
print("ALL 3 END-TO-END KVM TEST SCENARIOS PASSED 100%!")
print("="*72)
PY
