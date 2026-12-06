/*
 * cachyos-image-write — Hyperdrive Raw Btrfs-in-SquashFS Block Writer & Verifier
 *
 * Usage:
 *   cachyos-image-write write  IMAGE.sfs TARGET [THREADS]
 *   cachyos-image-write seal   IMAGE.sfs [--skip-map BITMAP]
 *   cachyos-image-write verify IMAGE.sfs [THREADS]
 *
 * Architecture — engineered to saturate modern NVMe, SATA SSD, and USB drives:
 *   1. Zero-mount SquashFS 4.0 parser: reads the single raw Btrfs image's
 *      block table directly from the SquashFS inode (1 MiB zstd frames,
 *      -no-fragments), avoiding kernel loop-device serialization.
 *   2. SIMD XXH3_64bits per-frame integrity verification (~30-50 GB/s):
 *      verifies every compressed frame inline before decoding; `verify` mode
 *      validates an entire multi-GiB image in parallel across all cores.
 *   3. Btrfs extent skip-map (CFIMG002) & sparse zero-block skipping:
 *      skips unallocated Btrfs frames completely (safe even on dirty LUKS2
 *      volumes because every allocated frame, even all-zeros, is written).
 *   4. Multi-frame contiguous run coalescing (up to 4 MiB per I/O) +
 *      per-worker io_uring async O_DIRECT write pipeline (queue depth 8):
 *      overlaps zstd decompression + XXH3 verification with in-flight NVMe /
 *      dm-crypt writes, keeping device queues continuously saturated.
 *      Transparently falls back to pwrite() if io_uring is unavailable or
 *      unsupported on the target kernel/container.
 *   5. Page-cache-aware two-stage scheduling (mincore):
 *      - Stage 1 (cached frames): lock-free parallel drain across all threads.
 *      - Stage 2 (uncached frames on low-RAM hosts): dedicated sequential
 *        prefetch reader thread feeding a bounded ring queue to N parallel
 *        decode+write workers (eliminating worker mutex stalls while keeping
 *        USB/SATA kernel readahead strictly sequential and dropping consumed
 *        pages with POSIX_FADV_DONTNEED).
 *
 * Exit codes:
 *   0 — Success (written & synced, sealed, or verified)
 *   1 — Fatal runtime/I/O/corruption error
 *   2 — Refused (invalid arguments or unsupported SquashFS layout)
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define XXH_INLINE_ALL
#include <xxhash.h>
#include <zstd.h>

#ifndef NO_IO_URING
#include <liburing.h>
#endif

#define MAX_FRAME       (16u << 20)     /* 16 MiB max SquashFS block size */
#define ALIGN           4096u           /* O_DIRECT offset/size alignment */
#define MAX_THREADS     64
#define URING_SLOTS     2               /* Double-buffered per-worker O_DIRECT slots (L2/L3 hot!) */
#define MAX_BATCH       4               /* Small dynamic work-stealing batch for zero tail lag */
#define DROP_WINDOW     (16u << 20)     /* Drop uncached source pages every 16 MiB */
#define RING_SLOTS      32              /* Bounded cold-reader -> worker ring capacity */

/* SquashFS 4.0 constants */
#define SQUASHFS_MAGIC          0x73717368u
#define SQUASHFS_ZSTD           6u
#define SQUASHFS_SUPER          96u
#define SQUASHFS_METADATA       8192u
#define SQUASHFS_META_STORED    (1u << 15)
#define SQUASHFS_BLOCK_STORED   (1u << 24)
#define SQUASHFS_INVALID_FRAG   0xffffffffu
#define SQUASHFS_REG_TYPE       2u
#define SQUASHFS_LREG_TYPE      9u

/* Trailer magic (little-endian): "CFIMG001" (no skip-map) / "CFIMG002" (with skip-map) */
#define TRAILER_MAGIC1  0x313030474d494643ULL
#define TRAILER_MAGIC2  0x323030474d494643ULL
#define SUM_SIZE        8u

enum { EXIT_FAIL = 1, EXIT_REFUSED = 2 };

struct frame {
    size_t   src;       /* Compressed byte offset in .sfs */
    size_t   csize;     /* Compressed size (0 => sparse zero block) */
    off_t    dst;       /* Uncompressed byte offset on target */
    size_t   dsize;     /* Uncompressed byte size */
    uint8_t  stored;    /* 1 => stored uncompressed in SquashFS */
    uint8_t  skip;      /* 1 => unallocated Btrfs frame (skip write) */
    uint64_t sum;       /* XXH3_64bits of compressed bytes */
};

/* Global read-only metadata */
static const uint8_t *g_image = NULL;
static struct frame  *g_frames = NULL;
static size_t        *g_order = NULL;
static size_t         g_nframes = 0;
static size_t         g_max_dsize = 0;
static size_t         g_max_csize = 0;
static size_t         g_active_frames = 0;
static size_t         g_cached_frames = 0;
static size_t         g_stage_end = 0;
static size_t         g_frame_batch = 1;
static int            g_src_fd = -1;
static int            g_target_fd = -1;
static int            g_has_skip_map = 0;
static int            g_use_uring = 0;
static int            g_use_odirect = 1;

/* Shared synchronization & telemetry */
static _Alignas(64) atomic_size_t   g_next_idx;
static _Alignas(64) atomic_size_t   g_done_frames;
static atomic_size_t                g_bytes_written;
static atomic_size_t                g_zero_frames;
static atomic_int                   g_failed;
static atomic_uint_fast64_t         g_decode_ns;
static atomic_uint_fast64_t         g_write_ns;
static atomic_uint_fast64_t         g_hash_ns;
static atomic_uint_fast64_t         g_write_ops;
static volatile sig_atomic_t        g_writing = 0;

static pthread_mutex_t g_done_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_done_cv;
static int             g_done_workers = 0;
static int             g_expected_workers = 0;

/* Cold-stage dedicated sequential reader ring buffer (zero-malloc pre-allocated slots!) */
struct cold_item {
    size_t   frame_idx;
    size_t   csize;
    int      err;
    int      slot_id;
};

static struct cold_item g_ring[RING_SLOTS];
static uint8_t         *g_ring_pool[RING_SLOTS];
static int              g_free_stack[RING_SLOTS];
static int              g_free_top = 0;
static size_t           g_ring_head = 0;
static size_t           g_ring_tail = 0;
static int              g_ring_eof = 0;
static pthread_mutex_t  g_ring_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t   g_ring_not_full = PTHREAD_COND_INITIALIZER;
static pthread_cond_t   g_ring_not_empty = PTHREAD_COND_INITIALIZER;

static _Noreturn void die(int status, const char *fmt, ...)
{
    va_list ap;
    fputs("cachyos-image-write: ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    exit(status);
}

static void fail_msg(const char *fmt, ...)
{
    va_list ap;
    if (atomic_exchange(&g_failed, 1))
        return;
    fputs("cachyos-image-write: ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
}

static void on_sigbus(int sig)
{
    static const char msg[] = "cachyos-image-write: read error (SIGBUS) on image\n";
    (void)sig;
    (void)!write(STDERR_FILENO, msg, sizeof(msg) - 1);
    _exit(g_writing ? EXIT_FAIL : EXIT_REFUSED);
}

static inline uint64_t now_ns(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec;
}

static inline uint16_t get_le16(const uint8_t *p)
{
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static inline uint32_t get_le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint64_t get_le64(const uint8_t *p)
{
    return (uint64_t)get_le32(p) | ((uint64_t)get_le32(p + 4) << 32);
}

static inline void put_le64(uint8_t *p, uint64_t v)
{
    for (int i = 0; i < 8; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

static int all_zero(const uint8_t *p, size_t n)
{
    if (n == 0)
        return 1;
    /* Check 64-bit words first for speed */
    const uint64_t *w = (const uint64_t *)p;
    size_t nw = n / 8;
    for (size_t i = 0; i < nw; i++) {
        if (w[i] != 0)
            return 0;
    }
    for (size_t i = nw * 8; i < n; i++) {
        if (p[i] != 0)
            return 0;
    }
    return 1;
}

static int pread_all(int fd, uint8_t *p, size_t n, off_t off)
{
    while (n) {
        ssize_t r = pread(fd, p, n, off);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            return r < 0 ? -errno : -EIO;
        p += r;
        n -= (size_t)r;
        off += r;
    }
    return 0;
}

static int pwrite_all(int fd, const uint8_t *p, size_t n, off_t off)
{
    while (n) {
        ssize_t r = pwrite(fd, p, n, off);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            return r < 0 ? -errno : -EIO;
        p += r;
        n -= (size_t)r;
        off += r;
    }
    return 0;
}

static const uint8_t *map_fd(int fd, const char *path, size_t *size)
{
    struct stat st;
    if (fstat(fd, &st) < 0)
        die(EXIT_REFUSED, "%s: %s", path, strerror(errno));
    if (st.st_size <= 0)
        die(EXIT_REFUSED, "%s: empty", path);
    void *p = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (p == MAP_FAILED)
        die(EXIT_REFUSED, "%s: %s", path, strerror(errno));
    *size = (size_t)st.st_size;
    return (const uint8_t *)p;
}

static uint8_t *decode_squashfs_inodes(uint64_t start, uint64_t end, size_t *len_out)
{
    uint8_t *out = NULL;
    uint64_t pos = start;
    size_t cap = 0, len = 0;

    while (pos < end) {
        if (pos + 2 > end)
            die(EXIT_REFUSED, "squashfs: truncated inode metadata header");
        uint16_t h = get_le16(g_image + pos);
        size_t c = h & ~SQUASHFS_META_STORED;
        pos += 2;
        if (c == 0 || c > SQUASHFS_METADATA || pos + c > end)
            die(EXIT_REFUSED, "squashfs: bad metadata block at %llu",
                (unsigned long long)(pos - 2));
        if (len + SQUASHFS_METADATA > cap) {
            cap = cap ? cap * 2 : 16 * SQUASHFS_METADATA;
            out = realloc(out, cap);
            if (!out)
                die(EXIT_REFUSED, "out of memory");
        }
        if (h & SQUASHFS_META_STORED) {
            memcpy(out + len, g_image + pos, c);
            len += c;
        } else {
            size_t n = ZSTD_decompress(out + len, SQUASHFS_METADATA, g_image + pos, c);
            if (ZSTD_isError(n))
                die(EXIT_REFUSED, "squashfs: inode table decode: %s", ZSTD_getErrorName(n));
            len += n;
        }
        pos += c;
    }
    *len_out = len;
    return out;
}

static off_t parse_squashfs_frames(size_t size)
{
    const uint8_t *sb = g_image;
    if (size < SQUASHFS_SUPER || get_le32(sb) != SQUASHFS_MAGIC ||
        get_le16(sb + 28) != 4 || get_le16(sb + 30) != 0)
        die(EXIT_REFUSED, "not a SquashFS 4.0 image");
    if (get_le16(sb + 20) != SQUASHFS_ZSTD)
        die(EXIT_REFUSED, "squashfs: expected zstd compression (got %u)", get_le16(sb + 20));
    if (get_le32(sb + 4) != 2)
        die(EXIT_REFUSED, "squashfs: expected 2 inodes (1 file + root), got %u", get_le32(sb + 4));

    size_t bs = get_le32(sb + 12);
    uint16_t blog = get_le16(sb + 22);
    uint64_t used = get_le64(sb + 40);
    uint64_t start = get_le64(sb + 64);
    uint64_t end = get_le64(sb + 72);

    if (blog < 12 || blog > 24 || bs != ((size_t)1 << blog) || used > size ||
        start < SQUASHFS_SUPER || start >= end || end > used)
        die(EXIT_REFUSED, "squashfs: invalid superblock geometry");

    size_t ilen = 0;
    uint8_t *in = decode_squashfs_inodes(start, end, &ilen);
    if (ilen < 16)
        die(EXIT_REFUSED, "squashfs: empty inode table");

    uint64_t pos, file_size;
    uint32_t frag;
    size_t head;
    switch (get_le16(in)) {
    case SQUASHFS_LREG_TYPE:
        if (ilen < 56) die(EXIT_REFUSED, "squashfs: short lreg inode");
        pos = get_le64(in + 16);
        file_size = get_le64(in + 24);
        frag = get_le32(in + 44);
        head = 56;
        break;
    case SQUASHFS_REG_TYPE:
        if (ilen < 32) die(EXIT_REFUSED, "squashfs: short reg inode");
        pos = get_le32(in + 16);
        frag = get_le32(in + 20);
        file_size = get_le32(in + 28);
        head = 32;
        break;
    default:
        die(EXIT_REFUSED, "squashfs: first inode is not a regular file");
    }

    if (frag != SQUASHFS_INVALID_FRAG)
        die(EXIT_REFUSED, "squashfs: trailing fragment present (build with -no-fragments)");
    if (pos < SQUASHFS_SUPER || pos > start)
        die(EXIT_REFUSED, "squashfs: data start %llu out of range", (unsigned long long)pos);
    if (file_size == 0 || (file_size % ALIGN) != 0 || file_size > (uint64_t)INT64_MAX)
        die(EXIT_REFUSED, "squashfs: file size %llu not aligned to %u",
            (unsigned long long)file_size, ALIGN);

    g_nframes = (size_t)(file_size / bs + (file_size % bs != 0));
    if (ilen < head + g_nframes * 4)
        die(EXIT_REFUSED, "squashfs: block list truncated");

    g_frames = calloc(g_nframes, sizeof(*g_frames));
    if (!g_frames)
        die(EXIT_REFUSED, "out of memory");

    off_t dst = 0;
    for (size_t k = 0; k < g_nframes; k++) {
        uint32_t e = get_le32(in + head + k * 4);
        size_t c = e & ~SQUASHFS_BLOCK_STORED;
        size_t d = (file_size - (uint64_t)dst < bs) ? (size_t)(file_size - (uint64_t)dst) : bs;
        if (c > MAX_FRAME || c > start - pos)
            die(EXIT_REFUSED, "squashfs: bad block %zu (%zu bytes at %llu)",
                k, c, (unsigned long long)pos);
        if ((e & SQUASHFS_BLOCK_STORED) && c != d)
            die(EXIT_REFUSED, "squashfs: stored block %zu size mismatch", k);
        g_frames[k] = (struct frame){
            .src    = (size_t)pos,
            .csize  = c,
            .dst    = dst,
            .dsize  = d,
            .stored = !!(e & SQUASHFS_BLOCK_STORED),
            .skip   = 0,
            .sum    = 0,
        };
        if (d > g_max_dsize) g_max_dsize = d;
        if (c > g_max_csize) g_max_csize = c;
        pos += c;
        dst += (off_t)d;
    }
    free(in);
    return dst;
}

static void read_trailer(size_t size)
{
    uint64_t used = get_le64(g_image + 40);
    if (size < used + SUM_SIZE)
        die(EXIT_REFUSED, "image is not sealed by cachyos-image-write");
    uint64_t magic = get_le64(g_image + size - SUM_SIZE);
    size_t avail = size - (size_t)used;

    g_has_skip_map = 0;
    if (magic == TRAILER_MAGIC1) {
        if (avail / SUM_SIZE <= g_nframes)
            die(EXIT_REFUSED, "truncated CFIMG001 trailer");
        const uint8_t *sums = g_image + size - SUM_SIZE - g_nframes * SUM_SIZE;
        for (size_t k = 0; k < g_nframes; k++)
            g_frames[k].sum = get_le64(sums + k * SUM_SIZE);
        return;
    }
    if (magic == TRAILER_MAGIC2) {
        size_t bm_len = (g_nframes + 7) / 8;
        size_t tail = bm_len + (g_nframes + 2) * SUM_SIZE;
        if (avail < tail)
            die(EXIT_REFUSED, "truncated CFIMG002 skip-map trailer");
        const uint8_t *bm = g_image + size - tail;
        if (XXH3_64bits(bm, bm_len) != get_le64(bm + bm_len))
            die(EXIT_FAIL, "skip-map XXH3 checksum mismatch: corrupted install medium");
        if ((g_nframes & 7) && (bm[bm_len - 1] & (uint8_t)~((1u << (g_nframes & 7)) - 1u)))
            die(EXIT_REFUSED, "skip-map has unused trailing bits set");
        g_has_skip_map = 1;
        const uint8_t *sums = bm + bm_len + SUM_SIZE;
        for (size_t k = 0; k < g_nframes; k++) {
            g_frames[k].skip = (bm[k >> 3] >> (k & 7)) & 1u;
            g_frames[k].sum = get_le64(sums + k * SUM_SIZE);
        }
        return;
    }
    die(EXIT_REFUSED, "image trailer magic unrecognized (not sealed by cachyos-image-write)");
}

static uint64_t get_target_size(int fd, const char *path)
{
    struct stat st;
    uint64_t size = 0;
    if (fstat(fd, &st) < 0)
        die(EXIT_FAIL, "%s: %s", path, strerror(errno));
    if (S_ISREG(st.st_mode))
        return (uint64_t)st.st_size;
    if (S_ISBLK(st.st_mode) && ioctl(fd, BLKGETSIZE64, &size) == 0)
        return size;
    die(EXIT_FAIL, "%s: not a block device or regular file", path);
}

static unsigned char *snapshot_page_cache(size_t size)
{
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    unsigned char *vec = malloc((size + page - 1) / page);
    if (vec && mincore((void *)g_image, size, vec) == 0)
        return vec;
    free(vec);
    return NULL;
}

static int is_frame_cached(const unsigned char *vec, const struct frame *f, size_t page)
{
    if (f->csize == 0 || f->skip)
        return 1;
    size_t p = f->src / page;
    size_t end = (f->src + f->csize + page - 1) / page;
    while (p < end && (vec[p] & 1u))
        p++;
    return p == end;
}

static void plan_frame_order(unsigned char *vec)
{
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    g_order = malloc(g_nframes * sizeof(*g_order));
    if (!g_order)
        die(EXIT_REFUSED, "out of memory");

    size_t n = 0, skipped = 0;
    if (vec) {
        /* Exclude skipped/sparse frames upfront so every worker grab is 100% uniform real work! */
        for (size_t k = 0; k < g_nframes; k++) {
            const struct frame *f = &g_frames[k];
            if (g_has_skip_map ? f->skip : (f->csize == 0)) {
                skipped++;
                continue;
            }
            if (is_frame_cached(vec, f, page))
                g_order[n++] = k;
        }
        g_cached_frames = n;
        for (size_t k = 0; k < g_nframes; k++) {
            const struct frame *f = &g_frames[k];
            if (g_has_skip_map ? f->skip : (f->csize == 0))
                continue;
            if (!is_frame_cached(vec, f, page))
                g_order[n++] = k;
        }
    } else {
        g_cached_frames = 0;
        for (size_t k = 0; k < g_nframes; k++) {
            const struct frame *f = &g_frames[k];
            if (g_has_skip_map ? f->skip : (f->csize == 0)) {
                skipped++;
                continue;
            }
            g_order[n++] = k;
        }
    }
    g_active_frames = n;
    atomic_store(&g_zero_frames, skipped);
    atomic_store(&g_done_frames, skipped);
    free(vec);
}

/* ============================================================================
 * Per-worker async io_uring write pool with multi-frame coalescing
 * ============================================================================ */
struct write_slot {
    uint8_t *buf;       /* 4K-aligned buffer, capacity = slot_cap */
    size_t   len;       /* Active bytes pending in buffer */
    off_t    dst;       /* Starting destination offset */
    int      in_flight; /* 1 => submitted to io_uring */
};

struct writer_ctx {
    ZSTD_DCtx        *dctx;
    uint8_t          *cbuf;
    struct write_slot slots[URING_SLOTS];
    size_t            slot_cap;
    int               cur_slot;
    int               in_flight_cnt;
    int               uring_ok;
#ifndef NO_IO_URING
    struct io_uring   ring;
#endif
    uint64_t          decode_ns;
    uint64_t          hash_ns;
    uint64_t          write_ns;
    uint64_t          write_ops;
    size_t            bytes;
    size_t            zeros;
};

static int writer_init(struct writer_ctx *w)
{
    memset(w, 0, sizeof(*w));
    w->dctx = ZSTD_createDCtx();
    if (!w->dctx)
        return -ENOMEM;
    w->cbuf = malloc(g_max_csize + 16);
    if (!w->cbuf)
        return -ENOMEM;

    /* Keep per-thread O_DIRECT buffer tightly sized to 1 frame (L2/L3 cache hot!) */
    size_t cap = (g_max_dsize + ALIGN - 1) & ~(size_t)(ALIGN - 1);
    if (cap < ALIGN)
        cap = ALIGN;
    w->slot_cap = cap;

    int nslots = g_use_uring ? URING_SLOTS : 1;
#ifndef NO_IO_URING
    if (g_use_uring) {
        if (io_uring_queue_init(URING_SLOTS * 2, &w->ring, 0) == 0) {
            w->uring_ok = 1;
        } else {
            nslots = 1;
        }
    }
#else
    nslots = 1;
#endif
    for (int i = 0; i < nslots; i++) {
        if (posix_memalign((void **)&w->slots[i].buf, ALIGN, cap) != 0)
            return -ENOMEM;
    }
    w->cur_slot = 0;
    return 0;
}

static int writer_reap_one(struct writer_ctx *w)
{
#ifndef NO_IO_URING
    if (!w->uring_ok || w->in_flight_cnt == 0)
        return 0;
    uint64_t t0 = now_ns();
    struct io_uring_cqe *cqe = NULL;
    int rc = io_uring_wait_cqe(&w->ring, &cqe);
    w->write_ns += now_ns() - t0;
    if (rc < 0) {
        fail_msg("io_uring_wait_cqe: %s", strerror(-rc));
        return -1;
    }
    int idx = (int)(uintptr_t)io_uring_cqe_get_data(cqe);
    int res = cqe->res;
    io_uring_cqe_seen(&w->ring, cqe);

    struct write_slot *s = &w->slots[idx];
    s->in_flight = 0;
    w->in_flight_cnt--;

    if (res < 0) {
        fail_msg("async write at offset %lld failed: %s", (long long)s->dst, strerror(-res));
        return -1;
    }
    if ((size_t)res < s->len) {
        /* Complete rare short write synchronously */
        uint64_t tw = now_ns();
        int err = pwrite_all(g_target_fd, s->buf + res, s->len - (size_t)res, s->dst + res);
        w->write_ns += now_ns() - tw;
        if (err) {
            fail_msg("write completion at offset %lld: %s",
                     (long long)(s->dst + res), strerror(-err));
            return -1;
        }
    }
    w->bytes += s->len;
    s->len = 0;
    return 0;
#else
    (void)w;
    return 0;
#endif
}

static int writer_flush_cur(struct writer_ctx *w)
{
    struct write_slot *s = &w->slots[w->cur_slot];
    if (s->len == 0)
        return 0;
    w->write_ops++;

#ifndef NO_IO_URING
    if (w->uring_ok) {
        uint64_t t0 = now_ns();
        struct io_uring_sqe *sqe = io_uring_get_sqe(&w->ring);
        if (!sqe) {
            io_uring_submit(&w->ring);
            sqe = io_uring_get_sqe(&w->ring);
        }
        io_uring_prep_write(sqe, g_target_fd, s->buf, (unsigned)s->len, (uint64_t)s->dst);
        io_uring_sqe_set_data(sqe, (void *)(uintptr_t)w->cur_slot);
        s->in_flight = 1;
        w->in_flight_cnt++;
        int rc = io_uring_submit(&w->ring);
        w->write_ns += now_ns() - t0;
        if (rc < 0) {
            fail_msg("io_uring_submit: %s", strerror(-rc));
            return -1;
        }

        /* Reap any already-completed CQEs opportunistically */
        struct io_uring_cqe *cqe = NULL;
        while (io_uring_peek_cqe(&w->ring, &cqe) == 0) {
            int idx = (int)(uintptr_t)io_uring_cqe_get_data(cqe);
            int res = cqe->res;
            io_uring_cqe_seen(&w->ring, cqe);
            struct write_slot *cs = &w->slots[idx];
            cs->in_flight = 0;
            w->in_flight_cnt--;
            if (res < 0) {
                fail_msg("async write at offset %lld: %s", (long long)cs->dst, strerror(-res));
                return -1;
            }
            if ((size_t)res < cs->len) {
                int err = pwrite_all(g_target_fd, cs->buf + res, cs->len - (size_t)res, cs->dst + res);
                if (err) {
                    fail_msg("short write completion at %lld: %s",
                             (long long)(cs->dst + res), strerror(-err));
                    return -1;
                }
            }
            w->bytes += cs->len;
            cs->len = 0;
        }

        /* Find a free slot (reaping if all URING_SLOTS are in flight) */
        for (;;) {
            for (int i = 0; i < URING_SLOTS; i++) {
                int cand = (w->cur_slot + 1 + i) % URING_SLOTS;
                if (!w->slots[cand].in_flight) {
                    w->cur_slot = cand;
                    return 0;
                }
            }
            if (writer_reap_one(w) < 0)
                return -1;
        }
    }
#endif

    uint64_t t0 = now_ns();
    int err = pwrite_all(g_target_fd, s->buf, s->len, s->dst);
    w->write_ns += now_ns() - t0;
    if (err) {
        fail_msg("write at offset %lld: %s", (long long)s->dst, strerror(-err));
        return -1;
    }
    w->bytes += s->len;
    s->len = 0;
    return 0;
}

static int writer_drain(struct writer_ctx *w)
{
    if (writer_flush_cur(w) < 0)
        return -1;
    while (w->in_flight_cnt > 0) {
        if (writer_reap_one(w) < 0)
            return -1;
    }
    return 0;
}

static void writer_destroy(struct writer_ctx *w)
{
#ifndef NO_IO_URING
    if (w->uring_ok)
        io_uring_queue_exit(&w->ring);
#endif
    for (int i = 0; i < URING_SLOTS; i++)
        free(w->slots[i].buf);
    free(w->cbuf);
    if (w->dctx)
        ZSTD_freeDCtx(w->dctx);
}

/* Decode one frame (already read into dest if stored_in_dest=1, else cbuf_in)
 * into the active O_DIRECT write slot and submit immediately (zero memcpy for
 * pre-compressed Btrfs stored frames!). */
static int process_frame(struct writer_ctx *w, const struct frame *f,
                         const uint8_t *cbuf_in, int stored_in_dest)
{
    size_t k = (size_t)(f - g_frames);
    struct write_slot *s = &w->slots[w->cur_slot];
    uint8_t *dest = s->buf;

    if (f->csize == 0) {
        memset(dest, 0, f->dsize);
    } else {
        const uint8_t *check_buf = stored_in_dest ? dest : cbuf_in;
        uint64_t th = now_ns();
        uint64_t got = XXH3_64bits(check_buf, f->csize);
        w->hash_ns += now_ns() - th;
        if (got != f->sum) {
            fail_msg("frame %zu: XXH3 mismatch at offset %zu (corrupted install medium!)",
                     k, f->src);
            return -1;
        }
        uint64_t td = now_ns();
        if (f->stored) {
            if (!stored_in_dest)
                memcpy(dest, cbuf_in, f->dsize);
        } else {
            size_t n = ZSTD_decompressDCtx(w->dctx, dest, f->dsize, cbuf_in, f->csize);
            if (ZSTD_isError(n) || n != f->dsize) {
                fail_msg("frame %zu: zstd decode error: %s",
                         k, ZSTD_isError(n) ? ZSTD_getErrorName(n) : "wrong decoded size");
                return -1;
            }
        }
        w->decode_ns += now_ns() - td;

        if (!g_has_skip_map && all_zero(dest, f->dsize)) {
            w->zeros++;
            atomic_fetch_add_explicit(&g_done_frames, 1, memory_order_relaxed);
            return 0;
        }
    }

    s->dst = f->dst;
    s->len = f->dsize;
    atomic_fetch_add_explicit(&g_done_frames, 1, memory_order_relaxed);
    return writer_flush_cur(w);
}

static void account_and_signal(struct writer_ctx *w)
{
    atomic_fetch_add(&g_bytes_written, w->bytes);
    atomic_fetch_add(&g_zero_frames, w->zeros);
    atomic_fetch_add(&g_decode_ns, w->decode_ns);
    atomic_fetch_add(&g_hash_ns, w->hash_ns);
    atomic_fetch_add(&g_write_ns, w->write_ns);
    atomic_fetch_add(&g_write_ops, w->write_ops);

    pthread_mutex_lock(&g_done_mu);
    g_done_workers++;
    if (g_done_workers >= g_expected_workers)
        pthread_cond_broadcast(&g_done_cv);
    pthread_mutex_unlock(&g_done_mu);
}

/* Stage 1 (cached / lock-free) worker with zero-copy stored-frame reads */
static void *cached_worker(void *arg)
{
    (void)arg;
    struct writer_ctx w;
    if (writer_init(&w) != 0) {
        fail_msg("out of memory initializing worker");
        account_and_signal(&w);
        writer_destroy(&w);
        return NULL;
    }

    while (!atomic_load_explicit(&g_failed, memory_order_relaxed)) {
        size_t start = atomic_fetch_add(&g_next_idx, g_frame_batch);
        if (start >= g_stage_end)
            break;
        size_t end = start + g_frame_batch;
        if (end > g_stage_end)
            end = g_stage_end;

        for (size_t i = start; i < end; i++) {
            if (atomic_load_explicit(&g_failed, memory_order_relaxed))
                break;
            const struct frame *f = &g_frames[g_order[i]];
            int stored_in_dest = 0;
            if (f->csize > 0) {
                uint8_t *rbuf = f->stored ? w.slots[w.cur_slot].buf : w.cbuf;
                stored_in_dest = f->stored ? 1 : 0;
                int err = pread_all(g_src_fd, rbuf, f->csize, (off_t)f->src);
                if (err) {
                    fail_msg("frame %zu: read at offset %zu: %s",
                             g_order[i], f->src, strerror(-err));
                    break;
                }
            }
            if (process_frame(&w, f, w.cbuf, stored_in_dest) < 0)
                break;
        }
    }

    if (!atomic_load(&g_failed))
        writer_drain(&w);
    account_and_signal(&w);
    writer_destroy(&w);
    return NULL;
}

/* Stage 2 (cold / uncached) dedicated sequential reader thread */
struct cold_reader_args {
    size_t start;
    size_t end;
};

static void *cold_reader_thread(void *arg)
{
    struct cold_reader_args *a = (struct cold_reader_args *)arg;
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    size_t drop_start = 0;

    for (size_t i = a->start; i < a->end; i++) {
        if (atomic_load_explicit(&g_failed, memory_order_relaxed))
            break;
        size_t k = g_order[i];
        const struct frame *f = &g_frames[k];

        /* Claim a pre-allocated reusable buffer slot (zero mmap/munmap/TLB shootdowns!) */
        int slot_id = -1;
        pthread_mutex_lock(&g_ring_mu);
        while (g_free_top == 0 && !atomic_load(&g_failed))
            pthread_cond_wait(&g_ring_not_full, &g_ring_mu);
        if (atomic_load(&g_failed)) {
            pthread_mutex_unlock(&g_ring_mu);
            break;
        }
        slot_id = g_free_stack[--g_free_top];
        pthread_mutex_unlock(&g_ring_mu);

        int err = 0;
        if (f->csize > 0) {
            err = pread_all(g_src_fd, g_ring_pool[slot_id], f->csize, (off_t)f->src);
            if (!err) {
                size_t end_aligned = (f->src + f->csize) & ~(page - 1);
                if (end_aligned > drop_start && end_aligned - drop_start >= DROP_WINDOW) {
                    posix_fadvise(g_src_fd, (off_t)drop_start,
                                  (off_t)(end_aligned - drop_start), POSIX_FADV_DONTNEED);
                    drop_start = end_aligned;
                }
            }
        }

        pthread_mutex_lock(&g_ring_mu);
        if (atomic_load(&g_failed)) {
            g_free_stack[g_free_top++] = slot_id;
            pthread_mutex_unlock(&g_ring_mu);
            break;
        }
        g_ring[g_ring_head % RING_SLOTS] = (struct cold_item){
            .frame_idx = k,
            .csize = f->csize,
            .err = err,
            .slot_id = slot_id,
        };
        g_ring_head++;
        pthread_cond_signal(&g_ring_not_empty);
        pthread_mutex_unlock(&g_ring_mu);
    }

    pthread_mutex_lock(&g_ring_mu);
    g_ring_eof = 1;
    pthread_cond_broadcast(&g_ring_not_empty);
    pthread_mutex_unlock(&g_ring_mu);
    return NULL;
}

static void *cold_worker(void *arg)
{
    (void)arg;
    struct writer_ctx w;
    if (writer_init(&w) != 0) {
        fail_msg("out of memory initializing cold worker");
        account_and_signal(&w);
        writer_destroy(&w);
        return NULL;
    }

    for (;;) {
        struct cold_item item;
        pthread_mutex_lock(&g_ring_mu);
        while (g_ring_head == g_ring_tail && !g_ring_eof && !atomic_load(&g_failed))
            pthread_cond_wait(&g_ring_not_empty, &g_ring_mu);
        if (atomic_load(&g_failed) || (g_ring_head == g_ring_tail && g_ring_eof)) {
            pthread_mutex_unlock(&g_ring_mu);
            break;
        }
        item = g_ring[g_ring_tail % RING_SLOTS];
        g_ring_tail++;
        pthread_mutex_unlock(&g_ring_mu);

        int rc = 0;
        if (item.err) {
            fail_msg("frame %zu: read error: %s", item.frame_idx, strerror(-item.err));
            rc = -1;
        } else {
            rc = process_frame(&w, &g_frames[item.frame_idx], g_ring_pool[item.slot_id], 0);
        }

        pthread_mutex_lock(&g_ring_mu);
        g_free_stack[g_free_top++] = item.slot_id;
        if (rc < 0) {
            pthread_cond_broadcast(&g_ring_not_full);
            pthread_cond_broadcast(&g_ring_not_empty);
            pthread_mutex_unlock(&g_ring_mu);
            break;
        }
        pthread_cond_signal(&g_ring_not_full);
        pthread_mutex_unlock(&g_ring_mu);
    }

    if (!atomic_load(&g_failed))
        writer_drain(&w);
    account_and_signal(&w);
    writer_destroy(&w);
    return NULL;
}

static void report_progress_loop(const char *path)
{
    char line[64];
    for (;;) {
        pthread_mutex_lock(&g_done_mu);
        int done = (g_done_workers >= g_expected_workers);
        pthread_mutex_unlock(&g_done_mu);

        size_t done_f = atomic_load_explicit(&g_done_frames, memory_order_relaxed);
        if (done_f > g_nframes) done_f = g_nframes;
        int n = snprintf(line, sizeof(line), "%zu %zu\n", done_f, g_nframes);
        int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (fd >= 0) {
            (void)!write(fd, line, (size_t)n);
            close(fd);
        }
        if (done)
            break;

        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        ts.tv_nsec += 100000000L; /* 100 ms */
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec++;
            ts.tv_nsec -= 1000000000L;
        }
        pthread_mutex_lock(&g_done_mu);
        while (g_done_workers < g_expected_workers) {
            if (pthread_cond_timedwait(&g_done_cv, &g_done_mu, &ts) == ETIMEDOUT)
                break;
        }
        pthread_mutex_unlock(&g_done_mu);
    }
}

static int run_cached_stage(int threads, size_t start, size_t end, const char *progress)
{
    pthread_t tid[MAX_THREADS];
    size_t count = end - start;
    size_t batch = count / ((size_t)threads * 4);
    g_frame_batch = batch < 1 ? 1 : (batch > MAX_BATCH ? MAX_BATCH : batch);
    atomic_store(&g_next_idx, start);
    g_stage_end = end;
    g_done_workers = 0;
    g_expected_workers = threads;

    int started = 0;
    for (int i = 0; i < threads; i++) {
        if (pthread_create(&tid[i], NULL, cached_worker, NULL) != 0)
            break;
        started++;
    }
    if (started == 0)
        die(EXIT_FAIL, "failed to create worker threads");
    if (started < threads) {
        pthread_mutex_lock(&g_done_mu);
        g_expected_workers = started;
        if (g_done_workers >= g_expected_workers)
            pthread_cond_broadcast(&g_done_cv);
        pthread_mutex_unlock(&g_done_mu);
    }
    if (progress)
        report_progress_loop(progress);
    for (int i = 0; i < started; i++)
        pthread_join(tid[i], NULL);
    return started;
}

static int run_cold_stage(int threads, size_t start, size_t end, const char *progress)
{
    pthread_t reader_tid, tid[MAX_THREADS];
    struct cold_reader_args rargs = { .start = start, .end = end };

    size_t slot_sz = g_max_csize + 16;
    if (slot_sz < 4096) slot_sz = 4096;
    for (int i = 0; i < RING_SLOTS; i++) {
        g_ring_pool[i] = malloc(slot_sz);
        if (!g_ring_pool[i])
            die(EXIT_FAIL, "out of memory allocating cold ring pool");
        g_free_stack[i] = i;
    }
    g_free_top = RING_SLOTS;
    g_ring_head = g_ring_tail = 0;
    g_ring_eof = 0;
    g_done_workers = 0;
    g_expected_workers = threads;

    if (pthread_create(&reader_tid, NULL, cold_reader_thread, &rargs) != 0)
        die(EXIT_FAIL, "failed to create cold reader thread");

    int started = 0;
    for (int i = 0; i < threads; i++) {
        if (pthread_create(&tid[i], NULL, cold_worker, NULL) != 0)
            break;
        started++;
    }
    if (started == 0)
        die(EXIT_FAIL, "failed to create cold worker threads");
    if (started < threads) {
        pthread_mutex_lock(&g_done_mu);
        g_expected_workers = started;
        if (g_done_workers >= g_expected_workers)
            pthread_cond_broadcast(&g_done_cv);
        pthread_mutex_unlock(&g_done_mu);
    }
    if (progress)
        report_progress_loop(progress);
    for (int i = 0; i < started; i++)
        pthread_join(tid[i], NULL);
    pthread_join(reader_tid, NULL);

    for (int i = 0; i < RING_SLOTS; i++) {
        free(g_ring_pool[i]);
        g_ring_pool[i] = NULL;
    }
    return started;
}

static int cmd_write(const char *path, const char *target, int threads)
{
    uint64_t t0 = now_ns();
    const char *progress = getenv("CACHYOS_IMAGE_WRITE_PROGRESS");
#ifndef NO_IO_URING
    const char *no_uring = getenv("CACHYOS_NO_IO_URING");
#endif

    g_src_fd = open(path, O_RDONLY | O_CLOEXEC);
    if (g_src_fd < 0)
        die(EXIT_REFUSED, "%s: %s", path, strerror(errno));

    size_t size = 0;
    g_image = map_fd(g_src_fd, path, &size);
    unsigned char *cached = snapshot_page_cache(size);
    off_t total = parse_squashfs_frames(size);
    read_trailer(size);
    plan_frame_order(cached);

    /* Unmap before multi-threaded pread() to avoid mmap lock contention & teardown cost */
    munmap((void *)g_image, size);
    g_image = NULL;
    posix_fadvise(g_src_fd, 0, 0, POSIX_FADV_SEQUENTIAL);

    int open_flags = O_WRONLY | O_DIRECT | O_EXCL | O_CLOEXEC;
    g_target_fd = open(target, open_flags);
    if (g_target_fd < 0 && errno == EINVAL) {
        /* Fallback for filesystems like tmpfs that do not support O_DIRECT */
        g_use_odirect = 0;
        g_target_fd = open(target, O_WRONLY | O_EXCL | O_CLOEXEC);
    }
    if (g_target_fd < 0)
        die(EXIT_FAIL, "%s: %s", target, strerror(errno));

    struct stat tst;
    if (fstat(g_target_fd, &tst) < 0)
        die(EXIT_FAIL, "%s: %s", target, strerror(errno));
    if (get_target_size(g_target_fd, target) < (uint64_t)total)
        die(EXIT_FAIL, "%s: smaller than %lld-byte image", target, (long long)total);

#ifndef NO_IO_URING
    /* Use double-buffered io_uring async O_DIRECT on raw block devices (blk-mq direct,
     * zero io-wq overhead) or when forced via CACHYOS_FORCE_IO_URING=1. Regular files
     * contend on filesystem inode locks inside io-wq, so direct pwrite is faster there. */
    const char *force_uring = getenv("CACHYOS_FORCE_IO_URING");
    int want_uring = S_ISBLK(tst.st_mode) || (force_uring && strcmp(force_uring, "1") == 0);
    if (want_uring && (!no_uring || strcmp(no_uring, "1") != 0)) {
        struct io_uring probe;
        if (io_uring_queue_init(8, &probe, 0) == 0) {
            g_use_uring = 1;
            io_uring_queue_exit(&probe);
        }
    }
#endif

    pthread_condattr_t cattr;
    pthread_condattr_init(&cattr);
    pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC);
    pthread_cond_init(&g_done_cv, &cattr);
    pthread_condattr_destroy(&cattr);

    g_writing = 1;
    uint64_t t1 = now_ns();
    int started = 0;

    if (g_cached_frames == g_active_frames) {
        if (g_active_frames > 0)
            started = run_cached_stage(threads, 0, g_active_frames, progress);
    } else {
        if (g_cached_frames > 0) {
            started = run_cached_stage(threads, 0, g_cached_frames, progress);
            if (!atomic_load(&g_failed)) {
                posix_fadvise(g_src_fd, 0, 0, POSIX_FADV_DONTNEED);
                posix_fadvise(g_src_fd, 0, 0, POSIX_FADV_SEQUENTIAL);
            }
        }
        if (!atomic_load(&g_failed) && g_cached_frames < g_active_frames) {
            int s2 = run_cold_stage(threads, g_cached_frames, g_active_frames, progress);
            if (s2 > started) started = s2;
            posix_fadvise(g_src_fd, 0, 0, POSIX_FADV_DONTNEED);
        }
    }

    pthread_cond_destroy(&g_done_cv);
    close(g_src_fd);
    uint64_t t2 = now_ns();

    if (atomic_load(&g_failed)) {
        close(g_target_fd);
        return EXIT_FAIL;
    }
    if (fsync(g_target_fd) != 0 || close(g_target_fd) != 0)
        die(EXIT_FAIL, "%s: fsync/close: %s", target, strerror(errno));
    uint64_t t3 = now_ns();

    double written_gib = (double)atomic_load(&g_bytes_written) / 1073741824.0;
    double total_gib   = (double)total / 1073741824.0;
    double frames_s    = (double)(t2 - t1) / 1e9;
    double total_s     = (double)(t3 - t0) / 1e9;

    fprintf(stderr,
        "cachyos-image-write: wrote %.2f/%.2f GiB (%zu frames, %zu skipped, %zu cached, %d threads, %s%s) in %.3fs (%.2f GiB/s)\n",
        written_gib, total_gib, g_nframes, atomic_load(&g_zero_frames), g_cached_frames,
        started, g_use_uring ? "io_uring" : "pwrite", g_use_odirect ? "+O_DIRECT" : "",
        total_s, frames_s > 0.0 ? written_gib / frames_s : 0.0);
    fprintf(stderr,
        "cachyos-image-write: setup=%.3fs io=%.3fs fsync=%.3fs ops=%llu | thread-s: hash=%.3f decode=%.3f write=%.3f\n",
        (double)(t1 - t0) / 1e9, frames_s, (double)(t3 - t2) / 1e9,
        (unsigned long long)atomic_load(&g_write_ops),
        (double)atomic_load(&g_hash_ns) / 1e9,
        (double)atomic_load(&g_decode_ns) / 1e9,
        (double)atomic_load(&g_write_ns) / 1e9);

    free(g_order);
    free(g_frames);
    return 0;
}

/* ============================================================================
 * Parallel XXH3 verifier (`cachyos-image-write verify IMAGE.sfs [THREADS]`)
 * ============================================================================ */
static void *verify_worker(void *arg)
{
    (void)arg;
    uint8_t *cbuf = malloc(g_max_csize + 16);
    if (!cbuf) {
        fail_msg("out of memory in verifier");
        return NULL;
    }
    while (!atomic_load_explicit(&g_failed, memory_order_relaxed)) {
        size_t start = atomic_fetch_add(&g_next_idx, 16);
        if (start >= g_nframes)
            break;
        size_t end = start + 16;
        if (end > g_nframes) end = g_nframes;
        for (size_t k = start; k < end; k++) {
            const struct frame *f = &g_frames[k];
            if (f->csize == 0)
                continue;
            int err = pread_all(g_src_fd, cbuf, f->csize, (off_t)f->src);
            if (err) {
                fail_msg("verify frame %zu: read error: %s", k, strerror(-err));
                break;
            }
            if (XXH3_64bits(cbuf, f->csize) != f->sum) {
                fail_msg("verify frame %zu: XXH3 mismatch at offset %zu", k, f->src);
                break;
            }
            atomic_fetch_add_explicit(&g_bytes_written, f->csize, memory_order_relaxed);
        }
    }
    free(cbuf);
    return NULL;
}

static int cmd_verify(const char *path, int threads)
{
    uint64_t t0 = now_ns();
    g_src_fd = open(path, O_RDONLY | O_CLOEXEC);
    if (g_src_fd < 0)
        die(EXIT_REFUSED, "%s: %s", path, strerror(errno));
    size_t size = 0;
    g_image = map_fd(g_src_fd, path, &size);
    parse_squashfs_frames(size);
    read_trailer(size);
    munmap((void *)g_image, size);
    g_image = NULL;
    posix_fadvise(g_src_fd, 0, 0, POSIX_FADV_SEQUENTIAL);

    atomic_store(&g_next_idx, 0);
    pthread_t tid[MAX_THREADS];
    int started = 0;
    for (int i = 0; i < threads; i++) {
        if (pthread_create(&tid[i], NULL, verify_worker, NULL) != 0)
            break;
        started++;
    }
    for (int i = 0; i < started; i++)
        pthread_join(tid[i], NULL);
    close(g_src_fd);

    if (atomic_load(&g_failed))
        return EXIT_FAIL;

    double sec = (double)(now_ns() - t0) / 1e9;
    double gib = (double)atomic_load(&g_bytes_written) / 1073741824.0;
    fprintf(stderr, "cachyos-image-write: verified %.2f GiB (%zu frames, %d threads) in %.3fs (%.2f GiB/s)\n",
            gib, g_nframes, started, sec, sec > 0.0 ? gib / sec : 0.0);
    free(g_frames);
    return 0;
}

/* ============================================================================
 * Seal (`cachyos-image-write seal IMAGE.sfs [--skip-map BITMAP]`)
 * ============================================================================ */
static int cmd_seal(const char *path, const char *skip_map_path)
{
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0)
        die(EXIT_REFUSED, "%s: %s", path, strerror(errno));

    size_t size = 0;
    g_image = map_fd(fd, path, &size);
    parse_squashfs_frames(size);

    uint64_t existing = get_le64(g_image + size - SUM_SIZE);
    if (existing == TRAILER_MAGIC1 || existing == TRAILER_MAGIC2)
        die(EXIT_REFUSED, "%s: already sealed", path);

    size_t bm_len = 0, tail = 0;
    int bm_fd = -1;
    if (skip_map_path) {
        struct stat bm_st;
        bm_len = (g_nframes + 7) / 8;
        bm_fd = open(skip_map_path, O_RDONLY | O_CLOEXEC);
        if (bm_fd < 0)
            die(EXIT_REFUSED, "%s: %s", skip_map_path, strerror(errno));
        if (fstat(bm_fd, &bm_st) < 0 || !S_ISREG(bm_st.st_mode))
            die(EXIT_REFUSED, "%s: invalid skip-map file", skip_map_path);
        if (bm_st.st_size != (off_t)bm_len)
            die(EXIT_REFUSED, "%s: size %lld != expected %zu for %zu frames",
                skip_map_path, (long long)bm_st.st_size, bm_len, g_nframes);
        tail = bm_len + (g_nframes + 2) * SUM_SIZE;
    } else {
        tail = (g_nframes + 1) * SUM_SIZE;
    }

    size_t pad = (ALIGN - ((size + tail) % ALIGN)) % ALIGN;
    size_t len = tail + pad;
    uint8_t *end = calloc(1, len);
    if (!end)
        die(EXIT_FAIL, "out of memory");

    uint8_t *sums = NULL;
    if (skip_map_path) {
        uint8_t *bm = end + len - tail;
        int err = pread_all(bm_fd, bm, bm_len, 0);
        close(bm_fd);
        if (err)
            die(EXIT_REFUSED, "%s: %s", skip_map_path, strerror(-err));
        if ((g_nframes & 7) && (bm[bm_len - 1] & (uint8_t)~((1u << (g_nframes & 7)) - 1u)))
            die(EXIT_REFUSED, "%s: unused trailing bits must be zero", skip_map_path);
        put_le64(bm + bm_len, XXH3_64bits(bm, bm_len));
        sums = bm + bm_len + SUM_SIZE;
    } else {
        sums = end + len - tail;
    }

    for (size_t k = 0; k < g_nframes; k++) {
        uint64_t h = (g_frames[k].csize > 0)
            ? XXH3_64bits(g_image + g_frames[k].src, g_frames[k].csize)
            : 0;
        put_le64(sums + k * SUM_SIZE, h);
    }
    put_le64(sums + g_nframes * SUM_SIZE, skip_map_path ? TRAILER_MAGIC2 : TRAILER_MAGIC1);

    munmap((void *)g_image, size);
    g_image = NULL;

    g_writing = 1;
    int err = pwrite_all(fd, end, len, (off_t)size);
    if (err || fsync(fd) != 0 || close(fd) != 0)
        die(EXIT_FAIL, "%s: seal write failed: %s", path, strerror(err ? -err : errno));

    free(end);
    free(g_frames);
    return 0;
}

/* ============================================================================
 * Fast initramfs vconsole.conf appender (`patch-initrd SRC DST VCONSOLE_FILE`)
 *
 * Linux init/initramfs.c unpacks concatenated CPIO archives sequentially
 * (skipping NUL padding between archives). Appending an uncompressed SVR4 newc
 * CPIO carrying etc/vconsole.conf overrides the default keymap inside a
 * pre-built initramfs in ~1 ms — avoiding a 10+ s mkinitcpio rebuild!
 * ============================================================================ */
static int write_all_fd(int fd, const void *buf, size_t n)
{
    const uint8_t *p = (const uint8_t *)buf;
    while (n) {
        ssize_t w = write(fd, p, n);
        if (w < 0 && errno == EINTR)
            continue;
        if (w <= 0)
            return w < 0 ? -errno : -EIO;
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

static int emit_newc_entry(int fd, const char *name, const uint8_t *data,
                           size_t dlen, uint32_t mode, uint32_t ino)
{
    size_t nlen = strlen(name) + 1;
    char hdr[111];
    int hlen = snprintf(hdr, sizeof(hdr),
        "070701%08x%08x%08x%08x%08x%08x%08zx%08x%08x%08x%08x%08zx%08x",
        ino, mode, 0u, 0u, 1u, 0u, dlen, 0u, 0u, 0u, 0u, nlen, 0u);
    if (hlen != 110)
        return -EINVAL;
    int err = write_all_fd(fd, hdr, 110);
    if (err) return err;
    err = write_all_fd(fd, name, nlen);
    if (err) return err;

    static const uint8_t zeros[4] = {0, 0, 0, 0};
    size_t npad = (4u - ((110u + nlen) & 3u)) & 3u;
    if (npad && (err = write_all_fd(fd, zeros, npad)) != 0)
        return err;
    if (dlen) {
        if ((err = write_all_fd(fd, data, dlen)) != 0)
            return err;
        size_t dpad = (4u - (dlen & 3u)) & 3u;
        if (dpad && (err = write_all_fd(fd, zeros, dpad)) != 0)
            return err;
    }
    return 0;
}

static int cmd_patch_initrd(const char *src_path, const char *dst_path, const char *vconsole_path)
{
    int sfd = open(src_path, O_RDONLY | O_CLOEXEC);
    if (sfd < 0)
        die(EXIT_FAIL, "%s: %s", src_path, strerror(errno));
    struct stat sst;
    if (fstat(sfd, &sst) < 0 || !S_ISREG(sst.st_mode) || sst.st_size <= 0)
        die(EXIT_FAIL, "%s: invalid source initramfs", src_path);

    int vfd = open(vconsole_path, O_RDONLY | O_CLOEXEC);
    if (vfd < 0)
        die(EXIT_FAIL, "%s: %s", vconsole_path, strerror(errno));
    struct stat vst;
    if (fstat(vfd, &vst) < 0 || vst.st_size <= 0 || vst.st_size > 65536)
        die(EXIT_FAIL, "%s: invalid vconsole.conf", vconsole_path);
    uint8_t *vdata = malloc((size_t)vst.st_size);
    if (!vdata)
        die(EXIT_FAIL, "out of memory");
    if (pread_all(vfd, vdata, (size_t)vst.st_size, 0) != 0)
        die(EXIT_FAIL, "%s: read failed", vconsole_path);
    close(vfd);

    int dfd = open(dst_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (dfd < 0)
        die(EXIT_FAIL, "%s: %s", dst_path, strerror(errno));

    /* Copy source initramfs via kernel copy_file_range with read/write fallback */
    size_t rem = (size_t)sst.st_size;
    uint8_t *copybuf = NULL;
    while (rem > 0) {
        ssize_t n = copy_file_range(sfd, NULL, dfd, NULL, rem, 0);
        if (n > 0) {
            rem -= (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        /* Fallback for cross-fs/unsupported kernels */
        if (!copybuf) {
            copybuf = malloc(1u << 20);
            if (!copybuf) die(EXIT_FAIL, "out of memory");
        }
        ssize_t r = read(sfd, copybuf, rem < (1u << 20) ? rem : (1u << 20));
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            die(EXIT_FAIL, "%s: short read", src_path);
        if (write_all_fd(dfd, copybuf, (size_t)r) != 0)
            die(EXIT_FAIL, "%s: write failed", dst_path);
        rem -= (size_t)r;
    }
    free(copybuf);
    close(sfd);

    /* Align to 4-byte boundary before appending uncompressed newc CPIO */
    static const uint8_t zeros[4] = {0, 0, 0, 0};
    size_t align_pad = (4u - ((size_t)sst.st_size & 3u)) & 3u;
    if (align_pad && write_all_fd(dfd, zeros, align_pad) != 0)
        die(EXIT_FAIL, "%s: align write failed", dst_path);

    if (emit_newc_entry(dfd, "etc", NULL, 0, 0040755u, 1u) != 0 ||
        emit_newc_entry(dfd, "etc/vconsole.conf", vdata, (size_t)vst.st_size, 0100644u, 2u) != 0 ||
        emit_newc_entry(dfd, "TRAILER!!!", NULL, 0, 0u, 0u) != 0)
        die(EXIT_FAIL, "%s: failed to append vconsole CPIO", dst_path);

    free(vdata);
    if (close(dfd) != 0)
        die(EXIT_FAIL, "%s: close: %s", dst_path, strerror(errno));
    return 0;
}

static int parse_threads(const char *arg)
{
    if (!arg) {
        long cpus = sysconf(_SC_NPROCESSORS_ONLN);
        return (int)(cpus < 1 ? 1 : (cpus > 16 ? 16 : cpus));
    }
    char *end = NULL;
    long n = strtol(arg, &end, 10);
    if (!end || *end != '\0' || n < 1 || n > MAX_THREADS)
        die(EXIT_REFUSED, "threads must be between 1 and %d", MAX_THREADS);
    return (int)n;
}

int main(int argc, char **argv)
{
    signal(SIGBUS, on_sigbus);

    if (argc == 3 && strcmp(argv[1], "seal") == 0)
        return cmd_seal(argv[2], NULL);
    if (argc == 5 && strcmp(argv[1], "seal") == 0 && strcmp(argv[3], "--skip-map") == 0)
        return cmd_seal(argv[2], argv[4]);
    if ((argc == 4 || argc == 5) && strcmp(argv[1], "write") == 0)
        return cmd_write(argv[2], argv[3], parse_threads(argc == 5 ? argv[4] : NULL));
    if ((argc == 3 || argc == 4) && strcmp(argv[1], "verify") == 0)
        return cmd_verify(argv[2], parse_threads(argc == 4 ? argv[3] : NULL));
    if (argc == 5 && strcmp(argv[1], "patch-initrd") == 0)
        return cmd_patch_initrd(argv[2], argv[3], argv[4]);

    die(EXIT_REFUSED,
        "usage:\n"
        "  cachyos-image-write write        IMAGE.sfs TARGET [THREADS]\n"
        "  cachyos-image-write seal         IMAGE.sfs [--skip-map BITMAP]\n"
        "  cachyos-image-write verify       IMAGE.sfs [THREADS]\n"
        "  cachyos-image-write patch-initrd SRC_INITRD DST_INITRD VCONSOLE_FILE");
}
