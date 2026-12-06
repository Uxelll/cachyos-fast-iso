#!/usr/bin/env python3
"""Deterministic Btrfs extent skip-map generator for unmounted single-device images.

Reads superblock, CHUNK_TREE, and EXTENT_TREE via `btrfs inspect-internal` and
writes a bit-packed skip bitmap (LSB-first: bit k == 1 means frame k contains NO
allocated Btrfs data, metadata, or superblock copy and can be safely skipped when
blasting the raw Btrfs image onto a target partition or LUKS2 mapper).

Fails closed on any unsupported incompat flag, chunk profile, or bytes_used
mismatch so corrupt or incomplete images can never silently skip live data.
"""

from __future__ import annotations

from bisect import bisect_right
import os
import re
import subprocess
import sys

ALIGN = 4096
MAX_FRAME = 16 << 20
SUPERBLOCK_SIZE = 4096
SUPERBLOCK_OFFSETS = (65536, 64 * 1024 * 1024, 256 * 1024 * 1024 * 1024)
ALLOWED_CHUNK_FLAGS = frozenset({"DATA", "SYSTEM", "METADATA", "DUP", "SINGLE"})
CHUNK_TYPE_FLAGS = frozenset({"DATA", "SYSTEM", "METADATA"})

# Known single-device CHUNK_TREE+EXTENT_TREE-compatible incompat bits (<linux/btrfs.h>):
# MIXED_BACKREF(0), DEFAULT_SUBVOL(1), MIXED_GROUPS(2), COMPRESS_LZO(3),
# COMPRESS_ZSTD(4), BIG_METADATA(5), EXTENDED_IREF(6), SKINNY_METADATA(8),
# NO_HOLES(9), METADATA_UUID(10), SIMPLE_QUOTA(16).
SUPPORTED_INCOMPAT = (
    (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4)
    | (1 << 5) | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10)
    | (1 << 16)
)

CHUNK_ITEM_RE = re.compile(r"^\titem \d+ key \(FIRST_CHUNK_TREE CHUNK_ITEM (\d+)\)")
CHUNK_META_RE = re.compile(r"^\t\tlength (\d+) owner \d+ stripe_len \d+ type (\S+)")
NUM_STRIPES_RE = re.compile(r"^\t\tnum_stripes (\d+) ")
STRIPE_RE = re.compile(r"^\t\t\tstripe (\d+) devid (\d+) offset (\d+)")
EXTENT_ITEM_RE = re.compile(r"^\titem \d+ key \((\d+) (EXTENT_ITEM|METADATA_ITEM) (\d+)\)")


def _is_pow2(n: int) -> bool:
    return n > 0 and (n & (n - 1)) == 0


def _superblock_frames(img_size: int, block_size: int) -> set[int]:
    out: set[int] = set()
    for off in SUPERBLOCK_OFFSETS:
        if off >= img_size:
            continue
        end = min(off + SUPERBLOCK_SIZE, img_size)
        for k in range(off // block_size, (end - 1) // block_size + 1):
            out.add(k)
    return out


def _parse_super(text: str, img_size: int) -> tuple[int, int, int]:
    fields: dict[str, str] = {}
    for line in text.splitlines():
        if not line or line[0].isspace():
            continue
        parts = line.split(None, 1)
        if len(parts) == 2:
            fields[parts[0]] = parts[1].strip()

    if fields.get("magic") != "_BHRfS_M [match]":
        raise ValueError(f"bad Btrfs superblock magic: {fields.get('magic')!r}")
    if not fields.get("csum", "").endswith("[match]"):
        raise ValueError(f"bad Btrfs superblock csum: {fields.get('csum')!r}")

    def req_int(key: str, base: int = 10) -> int:
        if key not in fields:
            raise ValueError(f"superblock missing {key}")
        return int(fields[key].split()[0], base)

    if req_int("num_devices") != 1:
        raise ValueError("skip-map requires single-device Btrfs image")
    if req_int("dev_item.devid") != 1:
        raise ValueError("unexpected devid != 1")
    if req_int("log_root") != 0:
        raise ValueError("dirty Btrfs image (log_root != 0)")

    incompat = req_int("incompat_flags", 16)
    if incompat & ~SUPPORTED_INCOMPAT:
        raise ValueError(f"unsupported Btrfs incompat_flags={hex(incompat)}")

    sectorsize = req_int("sectorsize")
    nodesize = req_int("nodesize")
    if not _is_pow2(sectorsize) or not (4096 <= sectorsize <= 65536):
        raise ValueError(f"invalid sectorsize={sectorsize}")
    if not _is_pow2(nodesize) or not (4096 <= nodesize <= 65536):
        raise ValueError(f"invalid nodesize={nodesize}")

    total_bytes = req_int("total_bytes")
    bytes_used = req_int("bytes_used")
    if total_bytes <= 0 or total_bytes > img_size:
        raise ValueError(f"total_bytes={total_bytes} outside img_size={img_size}")
    if bytes_used <= 0 or bytes_used > total_bytes:
        raise ValueError(f"invalid bytes_used={bytes_used}")
    return nodesize, sectorsize, bytes_used


def _parse_chunks(text: str, img_size: int, sectorsize: int):
    raw_chunks: list[tuple[int, int, tuple[int, ...]]] = []
    in_leaf = False
    cur: dict | None = None

    def flush() -> None:
        nonlocal cur
        if cur is None:
            return
        logical = cur["logical"]
        length = cur["length"]
        type_str = cur["type"]
        num_stripes = cur["num_stripes"]
        stripes = cur["stripes"]
        cur = None

        if length is None or type_str is None or num_stripes is None:
            raise ValueError(f"incomplete CHUNK_ITEM at logical {logical}")
        if length <= 0 or length % sectorsize != 0:
            raise ValueError(f"invalid chunk length {length} at logical {logical}")

        flags = {p.upper() for p in type_str.split("|") if p}
        if not flags or not (flags <= ALLOWED_CHUNK_FLAGS) or not (flags & CHUNK_TYPE_FLAGS):
            raise ValueError(f"unsupported chunk type {type_str!r}")
        if "DUP" in flags and "SINGLE" in flags:
            raise ValueError(f"conflicting chunk profile {type_str!r}")

        expected_stripes = 2 if "DUP" in flags else 1
        if num_stripes != expected_stripes or len(stripes) != expected_stripes:
            raise ValueError(f"chunk {logical}: expected {expected_stripes} stripes")

        offsets: list[int] = []
        for idx, (sidx, devid, off) in enumerate(stripes):
            if sidx != idx or devid != 1:
                raise ValueError(f"chunk {logical}: unexpected stripe {sidx}/{devid}")
            if off < 0 or off + length > img_size:
                raise ValueError(f"chunk {logical}: stripe exceeds image size")
            offsets.append(off)
        raw_chunks.append((logical, logical + length, tuple(offsets)))

    for line in text.splitlines():
        if line.startswith("leaf "):
            flush()
            in_leaf = True
        elif line.startswith("node "):
            flush()
            in_leaf = False
        elif not in_leaf:
            continue
        elif line.startswith("\titem "):
            flush()
            m = CHUNK_ITEM_RE.match(line)
            if m:
                cur = {"logical": int(m.group(1)), "length": None, "type": None,
                       "num_stripes": None, "stripes": []}
        elif cur is not None:
            if m := CHUNK_META_RE.match(line):
                cur["length"] = int(m.group(1))
                cur["type"] = m.group(2)
            elif m := NUM_STRIPES_RE.match(line):
                cur["num_stripes"] = int(m.group(1))
            elif m := STRIPE_RE.match(line):
                cur["stripes"].append((int(m.group(1)), int(m.group(2)), int(m.group(3))))

    flush()
    if not raw_chunks:
        raise ValueError("no chunks parsed from CHUNK_TREE")
    raw_chunks.sort(key=lambda c: c[0])
    for prev, nxt in zip(raw_chunks, raw_chunks[1:]):
        if prev[1] > nxt[0]:
            raise ValueError("overlapping logical chunks")
    return [c[0] for c in raw_chunks], raw_chunks


def build_skip_bitmap(img_path: str, block_size: int) -> tuple[bytes, int, int]:
    if not _is_pow2(block_size) or not (ALIGN <= block_size <= MAX_FRAME):
        raise ValueError(f"invalid block_size={block_size}")
    img_size = os.path.getsize(img_path)
    if img_size <= 0 or img_size % ALIGN != 0:
        raise ValueError(f"image size {img_size} must be a positive multiple of {ALIGN}")

    super_text = subprocess.run(
        ["btrfs", "inspect-internal", "dump-super", img_path],
        check=True, capture_output=True, text=True,
    ).stdout
    chunk_text = subprocess.run(
        ["btrfs", "inspect-internal", "dump-tree", "-t", "chunk", img_path],
        check=True, capture_output=True, text=True,
    ).stdout

    nodesize, sectorsize, bytes_used = _parse_super(super_text, img_size)
    chunk_starts, chunks = _parse_chunks(chunk_text, img_size, sectorsize)

    nframes = (img_size + block_size - 1) // block_size
    used = bytearray(nframes)
    for k in _superblock_frames(img_size, block_size):
        used[k] = 1

    proc = subprocess.Popen(
        ["btrfs", "inspect-internal", "dump-tree", "-t", "extent", img_path],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    assert proc.stdout is not None and proc.stderr is not None
    in_leaf = False
    accounted = 0
    prev_end = 0
    for line in proc.stdout:
        if line.startswith("\titem "):
            if not in_leaf:
                continue
            m = EXTENT_ITEM_RE.match(line)
            if not m:
                continue
            ext_start = int(m.group(1))
            kind = m.group(2)
            val = int(m.group(3))
            if kind == "METADATA_ITEM":
                if val > 7:
                    raise ValueError(f"invalid METADATA_ITEM level {val}")
                length = nodesize
            else:
                length = val
                if length <= 0 or length % sectorsize != 0:
                    raise ValueError(f"invalid EXTENT_ITEM length {length}")
            if ext_start < prev_end:
                raise ValueError(f"overlapping extent at {ext_start}")
            prev_end = ext_start + length

            idx = bisect_right(chunk_starts, ext_start) - 1
            if idx < 0:
                raise ValueError(f"extent {ext_start} before first chunk")
            c_start, c_end, stripes = chunks[idx]
            if ext_start + length > c_end:
                raise ValueError(f"extent [{ext_start}, {ext_start + length}) outside chunk")

            accounted += length
            rel = ext_start - c_start
            for stripe_off in stripes:
                p0 = stripe_off + rel
                p1 = p0 + length
                f0 = p0 // block_size
                f1 = (p1 - 1) // block_size
                used[f0 : f1 + 1] = b"\x01" * (f1 - f0 + 1)
        elif line.startswith("leaf "):
            in_leaf = True
        elif line.startswith("node "):
            in_leaf = False

    stderr_out = proc.stderr.read()
    rc = proc.wait()
    if rc != 0:
        raise RuntimeError(f"btrfs inspect-internal dump-tree -t extent failed: {stderr_out}")

    if accounted != bytes_used:
        raise ValueError(
            f"EXTENT_TREE bytes_used mismatch: accounted={accounted}, super.bytes_used={bytes_used}"
        )

    bm = bytearray((nframes + 7) // 8)
    skipped = 0
    for k, is_used in enumerate(used):
        if not is_used:
            bm[k >> 3] |= 1 << (k & 7)
            skipped += 1
    return bytes(bm), nframes, skipped


def main() -> int:
    if len(sys.argv) != 4:
        print(f"Usage: {sys.argv[0]} <btrfs.img> <block_size_bytes> <out.skipmap>", file=sys.stderr)
        return 2
    img_path = sys.argv[1]
    block_size = int(sys.argv[2])
    out_path = sys.argv[3]

    bm, nframes, skipped = build_skip_bitmap(img_path, block_size)
    tmp_path = out_path + ".tmp"
    with open(tmp_path, "wb") as f:
        f.write(bm)
    os.replace(tmp_path, out_path)
    print(f"btrfs-skip-map: {nframes} frames ({block_size // 1024} KiB), "
          f"skipping {skipped} unallocated frames ({100.0 * skipped / max(1, nframes):.1f}%)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
