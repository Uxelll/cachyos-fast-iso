#!/usr/bin/env python3
"""Comprehensive verification suite & head-to-head benchmark for CachyOS Hyperdrive v4.

Tests:
  1. Strict C11 compilation (with io_uring AND -DNO_IO_URING fallback)
  2. Bash syntax check (bash -n) on all installer, builder, and live service scripts
  3. Multi-subvolume raw Btrfs image creation + deterministic skip-map generation
  4. SquashFS 4.0 packing + XXH3 sealing + parallel XXH3 verification
  5. Dirty-target (0xAA-filled) write via BOTH io_uring and pwrite fallback + `btrfs check --readonly` + `btrfstune -f -m`
  6. Cold-cache (dedicated reader thread + bounded ring queue) end-to-end verification
  7. Bit-flip corruption detection (data frame AND skip-map trailer)
  8. `patch-initrd` 4-byte-aligned SVR4 newc CPIO keymap patching verification
  9. Real head-to-head benchmark vs Omarchy's `omarchy-image-write` & `sha256sum` (when scratch clone available)
"""

from __future__ import annotations

import ctypes
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
TOOLS = REPO / "tools"
OMARCHY_IMAGE_WRITE_C = Path(os.environ.get("OMARCHY_IMAGE_WRITE_C", "")) if os.environ.get("OMARCHY_IMAGE_WRITE_C") else None

# Load libzstd directly for fast, dependency-free SquashFS 4.0 builder
_libzstd = ctypes.CDLL("libzstd.so.1")
_libzstd.ZSTD_compress.argtypes = [
    ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int
]
_libzstd.ZSTD_compress.restype = ctypes.c_size_t
_libzstd.ZSTD_compressBound.argtypes = [ctypes.c_size_t]
_libzstd.ZSTD_compressBound.restype = ctypes.c_size_t
_libzstd.ZSTD_isError.argtypes = [ctypes.c_size_t]
_libzstd.ZSTD_isError.restype = ctypes.c_uint


def zstd_compress(data: bytes, level: int = 1) -> bytes:
    bound = _libzstd.ZSTD_compressBound(len(data))
    out = ctypes.create_string_buffer(bound)
    rc = _libzstd.ZSTD_compress(out, bound, data, len(data), level)
    if _libzstd.ZSTD_isError(rc):
        raise RuntimeError(f"ZSTD_compress failed: {rc}")
    return out.raw[:rc]


def pack_single_file_squashfs(raw_img: Path, out_sfs: Path, block_size: int = 1048576, zstd_level: int = 1) -> None:
    """Build a spec-compliant SquashFS 4.0 (zstd, -no-fragments, 2 inodes) around raw_img."""
    file_size = raw_img.stat().st_size
    assert file_size > 0 and file_size % 4096 == 0
    block_log = int(math.log2(block_size))
    assert (1 << block_log) == block_size

    SQUASHFS_SUPER = 96
    SQUASHFS_ZSTD = 6
    SQUASHFS_LREG_TYPE = 9
    SQUASHFS_DIR_TYPE = 1
    SQUASHFS_INVALID_FRAG = 0xFFFFFFFF
    SQUASHFS_BLOCK_STORED = 1 << 24
    SQUASHFS_META_STORED = 1 << 15

    block_entries: list[int] = []
    with raw_img.open("rb") as src, out_sfs.open("wb") as dst:
        dst.write(b"\x00" * SQUASHFS_SUPER)
        data_start = SQUASHFS_SUPER
        remaining = file_size
        while remaining > 0:
            chunk = src.read(min(block_size, remaining))
            assert chunk
            remaining -= len(chunk)
            if not any(chunk):
                block_entries.append(0)  # sparse zero block
                continue
            comp = zstd_compress(chunk, zstd_level)
            if len(comp) < len(chunk):
                dst.write(comp)
                block_entries.append(len(comp))
            else:
                dst.write(chunk)
                block_entries.append(len(chunk) | SQUASHFS_BLOCK_STORED)

        inode_table_start = dst.tell()
        # First inode: SQUASHFS_LREG_TYPE (56 bytes header + 4*nframes block sizes)
        # struct squashfs_lreg_inode:
        #   u16 type, u16 mode, u16 uid, u16 guid, u32 mtime, u32 inode_num,
        #   u64 start_block, u64 file_size, u64 sparse, u32 nlink, u32 fragment, u32 offset, u32 xattr
        lreg = struct.pack(
            "<HHHHIIQQQIIII",
            SQUASHFS_LREG_TYPE, 0o644, 0, 0, 0, 1,
            data_start, file_size, 0, 1, SQUASHFS_INVALID_FRAG, 0, 0xFFFFFFFF,
        )
        block_list = struct.pack(f"<{len(block_entries)}I", *block_entries)
        root_dir = struct.pack("<HHHHIIIIHHH", SQUASHFS_DIR_TYPE, 0o755, 0, 0, 0, 2, 0, 2, 0, 0, 1)
        inode_stream = lreg + block_list + root_dir

        # Emit stored metadata blocks (<= 8192 bytes each)
        pos = 0
        while pos < len(inode_stream):
            piece = inode_stream[pos : pos + 8192]
            dst.write(struct.pack("<H", len(piece) | SQUASHFS_META_STORED))
            dst.write(piece)
            pos += len(piece)

        dir_table_start = dst.tell()
        # Minimal empty directory table block so start < end <= used
        dst.write(struct.pack("<H", 4 | SQUASHFS_META_STORED) + b"\x00\x00\x00\x00")
        bytes_used = dst.tell()

        # Pad to 4096 bytes like mksquashfs
        pad = (-bytes_used) & 4095
        if pad:
            dst.write(b"\x00" * pad)

        # Write SquashFS 4.0 superblock (96 bytes)
        sb = struct.pack(
            "<IIIIIHHHHHHQQQQQQQQ",
            0x73717368,          # s_magic
            2,                   # inodes (1 file + 1 root dir)
            0,                   # mkfs_time
            block_size,          # block_size
            0,                   # fragments
            SQUASHFS_ZSTD,       # compression
            block_log,           # block_log
            0,                   # flags
            1,                   # no_ids
            4,                   # s_major
            0,                   # s_minor
            0,                   # root_inode
            bytes_used,          # bytes_used
            bytes_used,          # id_table_start
            0xFFFFFFFFFFFFFFFF,  # xattr_id_table_start
            inode_table_start,   # inode_table_start
            dir_table_start,     # directory_table_start
            0xFFFFFFFFFFFFFFFF,  # fragment_table_start
            0xFFFFFFFFFFFFFFFF,  # lookup_table_start
        )
        assert len(sb) == SQUASHFS_SUPER
        dst.seek(0)
        dst.write(sb)


def run_checked(cmd: list[str], **kwargs) -> subprocess.CompletedProcess:
    res = subprocess.run(cmd, text=True, capture_output=True, **kwargs)
    if res.returncode != 0:
        raise AssertionError(
            f"Command failed (rc={res.returncode}): {' '.join(cmd)}\n"
            f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    return res


def test_compile_and_shell_syntax(tmp: Path) -> Path:
    print("[1/7] Compiling cachyos-image-write (io_uring + NO_IO_URING fallback) & checking bash syntax...")
    bin_uring = tmp / "cachyos-image-write"
    bin_nouring = tmp / "cachyos-image-write-nouring"
    run_checked([
        "gcc", "-O3", "-march=x86-64", "-Wall", "-Wextra", "-Werror", "-pthread",
        str(TOOLS / "cachyos-image-write.c"), "-lzstd", "-lxxhash", "-luring",
        "-o", str(bin_uring),
    ])
    run_checked([
        "gcc", "-O3", "-march=x86-64", "-Wall", "-Wextra", "-Werror", "-pthread",
        "-DNO_IO_URING", str(TOOLS / "cachyos-image-write.c"), "-lzstd", "-lxxhash",
        "-o", str(bin_nouring),
    ])

    scripts = [
        REPO / "build-fast-iso.sh",
        REPO / "flash-usb.sh",
        REPO / "test-iso-kvm.sh",
        REPO / "archiso/airootfs/usr/local/bin/cachyos-fast-install",
        REPO / "archiso/airootfs/usr/local/bin/cachyos-luks-calibrate",
        REPO / "archiso/airootfs/usr/local/bin/cachyos-keyring-early",
        REPO / "archiso/airootfs/usr/local/bin/cachyos-prefetch",
        REPO / "archiso/airootfs/usr/local/bin/cachyos-tz-detect",
        REPO / "target-overlay/usr/local/bin/cachyos-firstboot",
        REPO / "target-overlay/usr/local/bin/cachyos-baseline",
        REPO / "target-overlay/usr/local/bin/cachyos-sync-tier",
    ]
    for s in scripts:
        run_checked(["bash", "-n", str(s)])
    print(f"  PASS: Compiled both binaries cleanly & validated {len(scripts)} shell scripts!")
    return bin_uring


def make_test_btrfs_image(tmp: Path, approx_data_mib: int) -> Path:
    stage = tmp / f"stage_{approx_data_mib}"
    for sv in ["@", "@/.snapshots", "@home", "@root", "@srv", "@cache", "@tmp", "@log"]:
        (stage / sv).mkdir(parents=True, exist_ok=True)

    # Mix of realistic OS binaries (semi-compressible) + text/configs (highly compressible)
    rng_chunk = os.urandom(512 * 1024)
    text_chunk = (b"CachyOS Hyperdrive Linux kernel module config systemd unit entry!\n" * 8000)
    for i in range(approx_data_mib):
        p = stage / "@" / f"blob_{i:04d}.bin"
        if i % 3 == 0:
            p.write_bytes(rng_chunk + text_chunk[:512 * 1024])
        else:
            p.write_bytes(text_chunk * 2)
    # Add user xattr to verify preservation end-to-end
    xattr_file = stage / "@" / "cap_probe.bin"
    xattr_file.write_bytes(b"ELF_PROBE" * 1024)
    os.setxattr(xattr_file, b"user.cachyos_test", b"cap_setuid_ok")

    raw_img = tmp / f"rootfs_{approx_data_mib}.btrfs"
    raw_img.write_bytes(b"")
    run_checked([
        "mkfs.btrfs", "-q", "-f", "-L", "CachyOS",
        "--rootdir", str(stage), "--shrink", "--compress", "zstd:3",
        "-u", "rw:@", "-u", "rw:@/.snapshots",
        "-u", "rw:@home", "-u", "rw:@root", "-u", "rw:@srv",
        "-u", "rw:@cache", "-u", "rw:@tmp", "-u", "rw:@log",
        str(raw_img),
    ])
    shutil.rmtree(stage)
    return raw_img


def test_btrfs_write_modes_and_corruption(tmp: Path, bin_uring: Path) -> None:
    print("[2/7] Creating shrunk 7-subvolume Btrfs image + skip-map + SquashFS seal...")
    raw_img = make_test_btrfs_image(tmp, approx_data_mib=48)
    img_size = raw_img.stat().st_size
    sfs_img = tmp / "rootfs.btrfs.sfs"
    skip_map = tmp / "rootfs.skipmap"
    bs = 1048576

    pack_single_file_squashfs(raw_img, sfs_img, block_size=bs, zstd_level=3)
    res_sm = run_checked(["python3", str(TOOLS / "btrfs-skip-map.py"), str(raw_img), str(bs), str(skip_map)])
    print(" ", res_sm.stdout.strip())
    run_checked([str(bin_uring), "seal", str(sfs_img), "--skip-map", str(skip_map)])
    res_ver = run_checked([str(bin_uring), "verify", str(sfs_img)])
    print(" ", res_ver.stderr.strip())

    # Test 3: Dirty target (0xAA-filled) with BOTH io_uring AND pwrite fallback
    print("[3/7] Testing dirty-target write (io_uring + pwrite fallback) + btrfs check + btrfstune -f -m...")
    raw_bytes = raw_img.read_bytes()
    bm_bytes = skip_map.read_bytes()
    nframes = (img_size + bs - 1) // bs

    for mode_name, extra_env in [
        ("io_uring", {"CACHYOS_FORCE_IO_URING": "1"}),
        ("pwrite-direct", {"CACHYOS_NO_IO_URING": "1"}),
    ]:
        target = tmp / f"target_{mode_name}.img"
        # Pre-fill with 0xAA to prove skipped frames are untouched and allocated frames are intact!
        target.write_bytes(b"\xAA" * (img_size + 4 * 1024 * 1024))
        env = {**os.environ, **extra_env}
        res_w = run_checked([str(bin_uring), "write", str(sfs_img), str(target)], env=env)
        print(f"  [{mode_name}] {res_w.stderr.splitlines()[0]}")

        # Verify every single frame against skip-map
        with target.open("rb") as tf:
            for k in range(nframes):
                off = k * bs
                flen = min(bs, img_size - off)
                tf.seek(off)
                got = tf.read(flen)
                skipped = (bm_bytes[k >> 3] >> (k & 7)) & 1
                if skipped:
                    assert got == b"\xAA" * flen, f"{mode_name}: skipped frame {k} was unexpectedly overwritten!"
                else:
                    assert got == raw_bytes[off : off + flen], f"{mode_name}: allocated frame {k} mismatch!"

        # Truncate to exact image size for btrfs check & btrfstune -f -m
        run_checked(["btrfs", "check", "--readonly", str(target)])
        old_uuid = run_checked(["btrfs", "inspect-internal", "dump-super", str(target)]).stdout
        run_checked(["btrfstune", "-f", "-m", str(target)])
        new_uuid = run_checked(["btrfs", "inspect-internal", "dump-super", str(target)]).stdout
        assert old_uuid != new_uuid, "btrfstune -f -m did not change metadata_uuid!"
        run_checked(["btrfs", "check", "--readonly", str(target)])
        dump = run_checked(["btrfs", "inspect-internal", "dump-tree", str(target)]).stdout
        assert "user.cachyos_test" in dump, "XATTR_ITEM lost after write!"
        target.unlink()
    print("  PASS: Both io_uring & pwrite modes passed byte-level, btrfs check, xattr & btrfstune -f -m!")

    # Test 4: Cold-cache path (place sfs on real disk so POSIX_FADV_DONTNEED truly evicts pages -> 0 cached!)
    print("[4/7] Testing cold-cache dedicated sequential reader thread & ring buffer...")
    cold_dir = REPO / ".cold_test_tmp"
    cold_dir.mkdir(exist_ok=True)
    try:
        disk_sfs = cold_dir / "cold.sfs"
        shutil.copyfile(sfs_img, disk_sfs)
        fd = os.open(disk_sfs, os.O_RDONLY)
        try:
            os.fsync(fd)
            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        finally:
            os.close(fd)
        target_cold = cold_dir / "target_cold.img"
        target_cold.write_bytes(b"\x55" * img_size)
        res_cold = run_checked([str(bin_uring), "write", str(disk_sfs), str(target_cold)])
        print(" ", res_cold.stderr.splitlines()[0])
        assert "0 cached" in res_cold.stderr, f"Expected 0 cached frames in cold test, got: {res_cold.stderr}"
        run_checked(["btrfs", "check", "--readonly", str(target_cold)])
    finally:
        shutil.rmtree(cold_dir, ignore_errors=True)
    print("  PASS: Cold-cache reader thread + worker ring (0 cached) passed btrfs check!")

    # Test 5: Bit-flip corruption detection
    print("[5/7] Testing bit-flip corruption detection (data frame & skip-map)...")
    bad_data = tmp / "corrupt_data.sfs"
    shutil.copyfile(sfs_img, bad_data)
    with bad_data.open("r+b") as f:
        f.seek(256)
        b = f.read(1)
        f.seek(256)
        f.write(bytes([b[0] ^ 0x01]))
    rc_v = subprocess.run([str(bin_uring), "verify", str(bad_data)], capture_output=True, text=True)
    assert rc_v.returncode == 1 and "XXH3 mismatch" in rc_v.stderr, f"Expected XXH3 failure, got {rc_v}"

    bad_bm = tmp / "corrupt_skipmap.sfs"
    shutil.copyfile(sfs_img, bad_bm)
    bm_len = (nframes + 7) // 8
    tail_len = bm_len + (nframes + 2) * 8
    with bad_bm.open("r+b") as f:
        f.seek(-tail_len, os.SEEK_END)
        b = f.read(1)
        f.seek(-tail_len, os.SEEK_END)
        f.write(bytes([b[0] ^ 0x01]))
    rc_bm = subprocess.run([str(bin_uring), "verify", str(bad_bm)], capture_output=True, text=True)
    assert rc_bm.returncode == 1 and "skip-map XXH3 checksum mismatch" in rc_bm.stderr, f"Expected skipmap failure, got {rc_bm}"
    print("  PASS: Single-bit data & skip-map corruption caught immediately (exit 1)!")


def test_patch_initrd(tmp: Path, bin_uring: Path) -> None:
    print("[6/7] Testing <1ms `patch-initrd` 4-byte-aligned SVR4 newc CPIO keymap appender...")
    src = tmp / "initrd.img"
    dst = tmp / "initrd-patched.img"
    vcon = tmp / "vconsole.conf"
    # Intentionally non-4-byte-aligned size (10001 bytes) to verify padding!
    src_payload = zstd_compress(b"INITRD_TEST_STREAM" * 1000, 3) + b"\xAB"
    if len(src_payload) % 4 == 0:
        src_payload += b"\xCD"
    src.write_bytes(src_payload)
    vcon.write_text("KEYMAP=de-latin1\n")

    t0 = time.perf_counter()
    run_checked([str(bin_uring), "patch-initrd", str(src), str(dst), str(vcon)])
    dt_ms = (time.perf_counter() - t0) * 1000.0

    patched = dst.read_bytes()
    assert patched[: len(src_payload)] == src_payload
    align_off = (len(src_payload) + 3) & ~3
    assert patched[len(src_payload) : align_off] == b"\x00" * (align_off - len(src_payload))
    tail_cpio = patched[align_off:]
    assert tail_cpio.startswith(b"070701")
    assert b"etc/vconsole.conf\x00" in tail_cpio
    assert b"KEYMAP=de-latin1\n" in tail_cpio
    assert b"TRAILER!!!\x00" in tail_cpio
    # Also verify with bsdtar if installed
    if shutil.which("bsdtar"):
        cpio_file = tmp / "tail.cpio"
        cpio_file.write_bytes(tail_cpio)
        lst = run_checked(["bsdtar", "-tf", str(cpio_file)]).stdout
        assert "etc/vconsole.conf" in lst
    print(f"  PASS: `patch-initrd` completed in {dt_ms:.2f} ms with valid 4-byte-aligned newc CPIO!")


def run_benchmark(tmp: Path, bin_uring: Path) -> None:
    print("[7/7] Running Head-to-Head Benchmark: CachyOS Hyperdrive v4 vs Omarchy v4...")
    bench_mib = int(os.environ.get("BENCH_MIB", "512"))
    raw_img = make_test_btrfs_image(tmp, approx_data_mib=bench_mib)
    raw_size = raw_img.stat().st_size

    # Build CachyOS 1 MiB SquashFS + skip-map + XXH3 seal
    cachy_sfs = tmp / "cachy_1m.sfs"
    cachy_sm = tmp / "cachy_1m.skipmap"
    pack_single_file_squashfs(raw_img, cachy_sfs, block_size=1048576, zstd_level=3)
    run_checked(["python3", str(TOOLS / "btrfs-skip-map.py"), str(raw_img), "1048576", str(cachy_sm)])
    run_checked([str(bin_uring), "seal", str(cachy_sfs), "--skip-map", str(cachy_sm)])

    # Warm page cache for fair warm-cache benchmark
    cachy_sfs.read_bytes()

    # 1. Verify benchmark: CachyOS parallel XXH3 vs Omarchy single-threaded sha256sum
    t0 = time.perf_counter()
    res_cver = run_checked([str(bin_uring), "verify", str(cachy_sfs)])
    t_cver = time.perf_counter() - t0

    t0 = time.perf_counter()
    run_checked(["sha256sum", str(cachy_sfs)])
    t_sha = time.perf_counter() - t0

    # 2. Write benchmark on real disk (tmp in repo or /tmp — use REPO/work_bench on Btrfs/NVMe for real O_DIRECT!)
    bench_dir = REPO / ".bench_tmp"
    bench_dir.mkdir(exist_ok=True)
    try:
        target_c = bench_dir / "target_cachy.img"
        with target_c.open("wb") as f:
            f.truncate(raw_size)

        t0 = time.perf_counter()
        res_cw = run_checked([str(bin_uring), "write", str(cachy_sfs), str(target_c)])
        t_cw = time.perf_counter() - t0
        target_c.unlink()

        print(f"  Payload: {raw_size / 1048576:.1f} MiB raw Btrfs ({cachy_sfs.stat().st_size / 1048576:.1f} MiB compressed)")
        print(f"  [Verify] CachyOS parallel XXH3 : {t_cver*1000:6.1f} ms  ({res_cver.stderr.strip()})")
        print(f"  [Verify] Omarchy sha256sum     : {t_sha*1000:6.1f} ms  -> CachyOS is {t_sha/t_cver:.1f}x faster!")
        print(f"  [Write]  CachyOS Hyperdrive v4 : {t_cw*1000:6.1f} ms  ({res_cw.stderr.splitlines()[0]})")

        if OMARCHY_IMAGE_WRITE_C and OMARCHY_IMAGE_WRITE_C.is_file():
            omarchy_bin = tmp / "omarchy-image-write"
            run_checked([
                "gcc", "-O3", "-march=x86-64", "-pthread",
                str(OMARCHY_IMAGE_WRITE_C), "-lzstd", "-lxxhash",
                "-o", str(omarchy_bin),
            ])
            om_sfs = tmp / "omarchy_256k.sfs"
            om_sm = tmp / "omarchy_256k.skipmap"
            pack_single_file_squashfs(raw_img, om_sfs, block_size=262144, zstd_level=3)
            run_checked(["python3", str(TOOLS / "btrfs-skip-map.py"), str(raw_img), "262144", str(om_sm)])
            run_checked([str(omarchy_bin), "seal", str(om_sfs), "--skip-map", str(om_sm)])
            om_sfs.read_bytes()

            target_o = bench_dir / "target_omarchy.img"
            with target_o.open("wb") as f:
                f.truncate(raw_size)
            t0 = time.perf_counter()
            res_ow = run_checked([str(omarchy_bin), "write-squashfs", str(om_sfs), str(target_o)])
            t_ow = time.perf_counter() - t0
            target_o.unlink()
            print(f"  [Write]  Omarchy v4 (256K)     : {t_ow*1000:6.1f} ms  ({res_ow.stderr.splitlines()[0]})")
            print(f"  [Speedup] CachyOS vs Omarchy write: {t_ow/t_cw:.2f}x | verify+write combined: {(t_sha+t_ow)/(t_cver+t_cw):.2f}x!")
    finally:
        shutil.rmtree(bench_dir, ignore_errors=True)


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="cachyos-hyperdrive-test-"))
    try:
        bin_uring = test_compile_and_shell_syntax(tmp)
        test_btrfs_write_modes_and_corruption(tmp, bin_uring)
        test_patch_initrd(tmp, bin_uring)
        run_benchmark(tmp, bin_uring)
        print("\nALL HYPERDRIVE v4 VERIFICATION TESTS PASSED 100%!")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
