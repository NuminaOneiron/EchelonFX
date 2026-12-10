/* ===========================================================================
 * efx_texresize.c - EchelonFX lens-dirt texture standardizer
 *
 * Companion to efx_catalog.c (same conventions: single-file C99, CRT-only,
 * no third-party libraries, byte-deterministic, location-independent).
 *
 * Purpose
 * -------
 * EchelonFX standardizes lens-dirt textures to 1920x1080 (the canonical
 * full-HD overlay resolution, matching the defaultWidth/defaultHeight
 * accounting in Shaders/EchelonFX/resource-policy.json). Sources of any
 * dimensions are resampled to the standard with a detail-preserving
 * separable Lanczos3 filter (adaptive support for minification), operating
 * on premultiplied color so transparent overlays never grow dark or bright
 * halos. Files already at the standard resolution skip resampling but still
 * pass through the lossless PNG optimizer; an optimized replacement is
 * written only when its IDAT stream is smaller. Resized outputs are also
 * losslessly optimized after encoding. The optimizer preserves every
 * non-IDAT chunk byte-for-byte and verifies the decoded scanlines are exact.
 * After mutating the folder the dirt catalog MUST be regenerated with
 * efx_catalog (it reads the PNG IHDR and hashes the files) and the effects
 * reloaded.
 *
 * PNG support
 * -----------
 * Decode: color types 0 (gray), 2 (RGB), 3 (palette), 4 (gray+alpha),
 * 6 (RGBA); bit depths 1/2/4/8/16; tRNS transparency; Adam7 interlacing;
 * per-chunk CRC validation and zlib adler32 verification. Sub-8-bit depths
 * and palette sources are expanded to true channels first. Encode: 8-bit
 * truecolor / truecolor+alpha / gray / gray+alpha PNG with adaptive per-row
 * filtering (None/Sub/Up/Avg/Paeth, minimum-sum heuristic) and a zlib
 * stream produced by the built-in DEFLATE (LZ77 with lazy matching +
 * dynamic Huffman, fixed Huffman for tiny payloads, stored-block fallback).
 * The inflate/deflate pair is covered by --self-test vectors.
 *
 * The resampler works on the stored (non-gamma-corrected) sample values -
 * exactly what a GPU bilinear/mipmap chain sees for the same PNG - so the
 * resized texture matches the runtime appearance of the original. Output
 * bit depth is 8 (ReShade loads lens dirt as RGBA8).
 *
 * Usage
 * -----
 *   efx_texresize [--root <dir>] [--dir <root-relative dir>]
 *                 [--width <W>] [--height <H>] [--out <root-relative dir>]
 *                 [--verify] [--validate-png <PNG> | --validate-pngs]
 *                 [--optimize-file <PNG> [--output-file <PNG>]]
 *                 [--sharpen <0.0..1.5>] [--self-test] [--quiet] [-h | --help]
 *
 *   --root      Codebase root (dir containing Shaders/EchelonFX and
 *               Textures/EchelonFX). Default: derived from the executable
 *               location by walking up, exactly like efx_catalog; the tool
 *               switches into that root and operates exclusively with
 *               root-relative paths, so the pack can be moved to any
 *               drive/path without configuration.
 *   --dir       Root-relative folder of PNGs to standardize (non-recursive
 *               direct children only, like the dirt catalog). Default:
 *               Textures/EchelonFX/LensDirt.
 *   --width     Standard width  (default 1920, range 1..16384).
 *   --height    Standard height (default 1080, range 1..16384).
 *   --out       Write resized copies here (root-relative, created on
 *               demand) instead of rewriting the source files in place.
 *   --verify    Check-only mode: every PNG must parse and carry the
 *               standard resolution; no file is written. Findings exit 1.
 *   --sharpen   Optional unsharp mask strength (0 = off, the default; up
 *               to 1.5) applied to color channels after the resize to
 *               restore perceived micro-detail on aggressive downscales.
 *   --self-test Embedded deterministic assertion suite (temp-dir based).
 *
 * Exit codes (shared contract): 0 pass/fresh, 1 findings (verify
 * violations, failed self-test), 2 usage error, 3 environment error
 * (missing root/dir, unreadable or corrupt PNG, IO failure), 4 internal.
 * =========================================================================== */

#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <direct.h>
/* MSVC does not provide the POSIX S_ISDIR/S_ISREG macros. */
#ifndef S_ISDIR
#define S_ISDIR(mode) (((mode) & _S_IFMT) == _S_IFDIR)
#endif
#ifndef S_ISREG
#define S_ISREG(mode) (((mode) & _S_IFMT) == _S_IFREG)
#endif
#include <io.h>
#include <process.h>
#include <sys/stat.h>
#else
#include <dirent.h>
#include <strings.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/types.h>
#endif

#if !defined(_WIN32)
#define _stricmp strcasecmp
#endif

#define TOOL_NAME     "efx_texresize"
#define TOOL_VERSION  3
#define MAX_PATH_BUF  4096
#define PNG_SIG_SIZE  8
#define PNG_MAX_DIM   16384       /* sanity cap; real PNGs may be far larger */
#define PNG_MAX_RAW_BYTES (1024u * 1024u * 1024u)
#define DEFAULT_STD_W 1920
#define DEFAULT_STD_H 1080
#define DEFAULT_DIR   "Textures/EchelonFX/LensDirt"

#if defined(_WIN32)
#define EFX_MKDIR(p) _mkdir(p)
#define EFX_GETPID() _getpid()
#define EFX_CHDIR(p) _chdir(p)
#else
#define EFX_MKDIR(p) mkdir(p, 0777)
#define EFX_GETPID() getpid()
#define EFX_CHDIR(p) chdir(p)
#endif

/* ------------------------------------------------------------------ */
/* diagnostics / memory                                                */
/* ------------------------------------------------------------------ */

static int g_quiet = 0;

static void info(const char *fmt, ...)
{
    va_list ap;
    if (g_quiet) return;
    va_start(ap, fmt);
    fputs(TOOL_NAME ": ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}

static void report_line(const char *fmt, ...)   /* stdout report stream */
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stdout, fmt, ap);
    fputc('\n', stdout);
    va_end(ap);
}

static int die_usage(const char *msg)
{
    fprintf(stderr,
        "usage: " TOOL_NAME " [--root <dir>] [--dir <root-relative dir>]\n"
        "                      [--width <W>] [--height <H>] [--out <root-relative dir>]\n"
        "                      [--verify] [--validate-png <PNG>] [--validate-pngs] [--optimize-file <PNG> [--output-file <PNG>]] [--sharpen <0.0..1.5>] [--self-test]\n"
        "                      [--quiet] [--version] [-h | --help]\n"
        "  %s\n", msg);
    return 2;
}

static int die_env(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs(TOOL_NAME ": environment error: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    return 3;
}

static int die_internal(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs(TOOL_NAME ": internal error: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    return 4;
}

static void *xmalloc(size_t n)
{
    void *p = malloc(n ? n : 1);
    if (!p) exit(die_internal("out of memory (%lu bytes)", (unsigned long)n));
    return p;
}

static void *xcalloc(size_t n, size_t sz)
{
    void *p = calloc(n ? n : 1, sz ? sz : 1);
    if (!p) exit(die_internal("out of memory (%lu x %lu bytes)",
                              (unsigned long)n, (unsigned long)sz));
    return p;
}

static void *xrealloc(void *p, size_t n)
{
    void *q = realloc(p, n ? n : 1);
    if (!q) exit(die_internal("out of memory (%lu bytes)", (unsigned long)n));
    return q;
}

/* ------------------------------------------------------------------ */
/* growable byte buffer                                                */
/* ------------------------------------------------------------------ */

typedef struct {
    uint8_t *d;
    size_t n, cap;
} bytebuf;

static void bb_init(bytebuf *b) { b->d = NULL; b->n = b->cap = 0; }

static void bb_free(bytebuf *b) { free(b->d); b->d = NULL; b->n = b->cap = 0; }

static void bb_need(bytebuf *b, size_t extra)
{
    if (b->n + extra <= b->cap) return;
    size_t cap = b->cap ? b->cap : 4096;
    while (cap < b->n + extra) cap *= 2;
    b->d = xrealloc(b->d, cap);
    b->cap = cap;
}

static void bb_push(bytebuf *b, uint8_t v)
{
    bb_need(b, 1);
    b->d[b->n++] = v;
}

static void bb_write(bytebuf *b, const void *src, size_t n)
{
    bb_need(b, n);
    memcpy(b->d + b->n, src, n);
    b->n += n;
}

static void bb_be32(bytebuf *b, uint32_t v)
{
    bb_push(b, (uint8_t)(v >> 24));
    bb_push(b, (uint8_t)(v >> 16));
    bb_push(b, (uint8_t)(v >> 8));
    bb_push(b, (uint8_t)(v));
}

/* ------------------------------------------------------------------ */
/* checksums                                                           */
/* ------------------------------------------------------------------ */

static uint32_t crc_table[256];
static int crc_table_ready = 0;

static void crc_init(void)
{
    for (uint32_t n = 0; n < 256; n++) {
        uint32_t c = n;
        for (int k = 0; k < 8; k++)
            c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        crc_table[n] = c;
    }
    crc_table_ready = 1;
}

static uint32_t crc32_buf(const uint8_t *p, size_t n)
{
    if (!crc_table_ready) crc_init();
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < n; i++)
        c = crc_table[(c ^ p[i]) & 0xFFu] ^ (c >> 8);
    return c ^ 0xFFFFFFFFu;
}

static uint32_t adler32_buf(const uint8_t *p, size_t n)
{
    uint32_t a = 1, b = 0;
    for (size_t i = 0; i < n; i++) {
        a = (a + p[i]) % 65521u;
        b = (b + a) % 65521u;
    }
    return (b << 16) | a;
}

/* ------------------------------------------------------------------ */
/* bit reader (LSB-first, DEFLATE order)                               */
/* ------------------------------------------------------------------ */

typedef struct {
    const uint8_t *d;
    size_t n, pos;
    uint32_t acc;
    int cnt;
    int overrun;
} bitreader;

static void br_init(bitreader *br, const uint8_t *d, size_t n)
{
    br->d = d; br->n = n; br->pos = 0;
    br->acc = 0; br->cnt = 0; br->overrun = 0;
}

static int br_bit(bitreader *br)
{
    if (br->cnt == 0) {
        if (br->pos >= br->n) { br->overrun = 1; return 0; }
        br->acc = br->d[br->pos++];
        br->cnt = 8;
    }
    int bit = (int)(br->acc & 1u);
    br->acc >>= 1;
    br->cnt--;
    return bit;
}

static uint32_t br_bits(bitreader *br, int n)
{
    uint32_t v = 0;
    for (int i = 0; i < n; i++)
        v |= (uint32_t)br_bit(br) << i;
    return v;
}

/* ------------------------------------------------------------------ */
/* Huffman decoding (canonical, puff-style)                            */
/* ------------------------------------------------------------------ */

typedef struct {
    int total;              /* number of coded symbols (0 = empty tree) */
    int16_t count[16];      /* codes per length */
    int16_t symbol[288];    /* symbols sorted by (length, symbol) */
} huff;

/* Returns 0 complete, >0 incomplete (allowed for the distance tree), <0
 * over-subscribed (invalid). */
static int huff_build(huff *h, const uint8_t *lengths, int n)
{
    int symbol, len, left;
    int16_t offs[16];

    h->total = 0;
    for (len = 0; len <= 15; len++) h->count[len] = 0;
    for (symbol = 0; symbol < n; symbol++) {
        if (lengths[symbol] > 15) return -1;
        h->count[lengths[symbol]]++;
        if (lengths[symbol]) h->total++;
    }
    if (h->total == 0) return 0;

    left = 1;
    for (len = 1; len <= 15; len++) {
        left <<= 1;
        left -= h->count[len];
        if (left < 0) return -1;
    }
    offs[1] = 0;
    for (len = 1; len < 15; len++) offs[len + 1] = (int16_t)(offs[len] + h->count[len]);
    for (symbol = 0; symbol < n; symbol++)
        if (lengths[symbol]) h->symbol[offs[lengths[symbol]]++] = (int16_t)symbol;
    return left;
}

static int huff_decode(bitreader *br, const huff *h)
{
    int code = 0, first = 0, index = 0, len;

    if (h->total == 0) return -1;
    for (len = 1; len <= 15; len++) {
        code |= br_bit(br);
        int count = h->count[len];
        if (code - first < count) return h->symbol[index + (code - first)];
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    return -1;
}

/* ------------------------------------------------------------------ */
/* DEFLATE decode (RFC 1951) + zlib wrapper                            */
/* ------------------------------------------------------------------ */

static const uint16_t LBASE[29] = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19,
    23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
static const uint8_t LEXT[29] = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
static const uint16_t DBASE[30] = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65,
    97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193,
    12289, 16385, 24577 };
static const uint8_t DEXT[30] = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
    7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };
static const uint8_t CLORDER[19] = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12,
    3, 13, 2, 14, 1, 15 };

/* Cap inflated data to the scanline footprint declared by PNG IHDR. */
static size_t g_inflate_limit = (size_t)-1;

static int inflate_zlib(const uint8_t *src, size_t n, bytebuf *out)
{
    bitreader br;
    if (n < 6) return -1;
    unsigned cmf = src[0], flg = src[1];
    if ((cmf & 0x0Fu) != 8u) return -1;               /* only method 8 */
    if (((cmf << 8) | flg) % 31u != 0) return -1;     /* header check */
    if (flg & 0x20u) return -1;                       /* FDICT unsupported */
    br_init(&br, src, n);
    br.pos = 2;

    for (;;) {
        int bfinal = br_bit(&br);
        int btype = (int)br_bits(&br, 2);
        if (br.overrun) return -1;
        if (btype == 0) {
            br.cnt = 0; br.acc = 0;                   /* align to byte */
            if (br.pos + 4 > br.n) return -1;
            unsigned len = (unsigned)br.d[br.pos] | ((unsigned)br.d[br.pos + 1] << 8);
            unsigned nlen = (unsigned)br.d[br.pos + 2] | ((unsigned)br.d[br.pos + 3] << 8);
            if ((len ^ 0xFFFFu) != nlen) return -1;
            br.pos += 4;
            if (br.pos + len > br.n || len > g_inflate_limit - out->n) return -1;
            bb_write(out, br.d + br.pos, len);
            br.pos += len;
        } else if (btype == 1 || btype == 2) {
            huff lit, dst;
            if (btype == 1) {
                uint8_t ll[288], dl[30];
                for (int i = 0; i < 144; i++) ll[i] = 8;
                for (int i = 144; i < 256; i++) ll[i] = 9;
                for (int i = 256; i < 280; i++) ll[i] = 7;
                for (int i = 280; i < 288; i++) ll[i] = 8;
                memset(dl, 5, sizeof(dl));
                if (huff_build(&lit, ll, 288) != 0) return -1;
                if (huff_build(&dst, dl, 30) < 0) return -1;
            } else {
                unsigned hlit = br_bits(&br, 5) + 257;
                unsigned hdist = br_bits(&br, 5) + 1;
                unsigned hclen = br_bits(&br, 4) + 4;
                if (br.overrun || hlit > 286 || hdist > 30) return -1;
                uint8_t cl[19];
                memset(cl, 0, sizeof(cl));
                for (unsigned i = 0; i < hclen; i++)
                    cl[CLORDER[i]] = (uint8_t)br_bits(&br, 3);
                huff clh;
                if (huff_build(&clh, cl, 19) != 0) return -1;
                uint8_t lens[316];
                memset(lens, 0, sizeof(lens));
                unsigned idx = 0, total = hlit + hdist;
                while (idx < total) {
                    int sym = huff_decode(&br, &clh);
                    if (sym < 0) return -1;
                    if (sym < 16) {
                        lens[idx++] = (uint8_t)sym;
                    } else if (sym == 16) {
                        if (idx == 0) return -1;
                        uint8_t prev = lens[idx - 1];
                        unsigned rep = 3 + br_bits(&br, 2);
                        if (idx + rep > total) return -1;
                        while (rep--) lens[idx++] = prev;
                    } else if (sym == 17) {
                        unsigned rep = 3 + br_bits(&br, 3);
                        if (idx + rep > total) return -1;
                        while (rep--) lens[idx++] = 0;
                    } else {
                        unsigned rep = 11 + br_bits(&br, 7);
                        if (idx + rep > total) return -1;
                        while (rep--) lens[idx++] = 0;
                    }
                    if (br.overrun) return -1;
                }
                if (lens[256] == 0) return -1;        /* EOB must be coded */
                if (huff_build(&lit, lens, (int)hlit) != 0) return -1;
                huff_build(&dst, lens + hlit, (int)hdist);  /* >=0 ok (incomplete allowed) */
            }
            for (;;) {
                int sym = huff_decode(&br, &lit);
                if (sym < 0) return -1;
                if (sym < 256) {
                    if (out->n >= g_inflate_limit) return -1;
                    bb_push(out, (uint8_t)sym);
                } else if (sym == 256) {
                    break;
                } else {
                    sym -= 257;
                    if (sym >= 29) return -1;
                    unsigned len = LBASE[sym] + br_bits(&br, LEXT[sym]);
                    int ds = huff_decode(&br, &dst);
                    if (ds < 0 || ds >= 30) return -1;
                    unsigned dist = DBASE[ds] + br_bits(&br, DEXT[ds]);
                    if ((size_t)dist > out->n || len > g_inflate_limit - out->n) return -1;
                    for (unsigned k = 0; k < len; k++) {
                        uint8_t v = out->d[out->n - dist];
                        bb_push(out, v);
                    }
                }
                if (br.overrun) return -1;
            }
        } else {
            return -1;
        }
        if (bfinal) break;
    }
    if (br.overrun) return -1;
    /* adler32 trailer at the next byte boundary */
    br.cnt = 0; br.acc = 0;
    if (br.n - br.pos < 4) return -1;
    uint32_t want = ((uint32_t)br.d[br.pos] << 24) | ((uint32_t)br.d[br.pos + 1] << 16) |
                    ((uint32_t)br.d[br.pos + 2] << 8) | (uint32_t)br.d[br.pos + 3];
    br.pos += 4;
    if (adler32_buf(out->d, out->n) != want || br.pos != br.n) return -1;
    return 0;
}

/* ------------------------------------------------------------------ */
/* DEFLATE encode (LZ77 + dynamic/fixed Huffman, stored fallback)      */
/* ------------------------------------------------------------------ */

typedef struct {
    bytebuf *b;
    uint32_t acc;
    int nbits;
} bitwriter;

static uint32_t reverse_bits(uint32_t v, int n)
{
    uint32_t r = 0;
    for (int i = 0; i < n; i++) {
        r = (r << 1) | (v & 1u);
        v >>= 1;
    }
    return r;
}

static void bw_bits(bitwriter *bw, uint32_t v, int n)
{
    bw->acc |= (v & ((n >= 32) ? 0xFFFFFFFFu : ((1u << n) - 1u))) << bw->nbits;
    bw->nbits += n;
    while (bw->nbits >= 8) {
        bb_push(bw->b, (uint8_t)(bw->acc & 0xFFu));
        bw->acc >>= 8;
        bw->nbits -= 8;
    }
}

static void bw_code(bitwriter *bw, uint32_t code, int len)
{
    /* canonical Huffman codes are transmitted MSB-of-code first, i.e. the
     * code value is bit-reversed relative to the LSB-first bit stream */
    bw_bits(bw, reverse_bits(code, len), len);
}

static void bw_flush(bitwriter *bw)
{
    if (bw->nbits > 0) {
        bb_push(bw->b, (uint8_t)(bw->acc & 0xFFu));
        bw->acc = 0;
        bw->nbits = 0;
    }
}

/* Build canonical Huffman code lengths for the given frequencies with a
 * maximum depth. O(n^2) but n <= 286 - negligible and branch-predictable.
 * Deterministic: ties broken by symbol index. */
static void huff_lengths(const uint32_t *freq, int n, int maxlen, uint8_t *lengths)
{
    int cnt = 0;
    for (int i = 0; i < n; i++) if (freq[i]) cnt++;

    for (int i = 0; i < n; i++) lengths[i] = 0;
    if (cnt == 0) return;
    if (cnt == 1) {
        for (int i = 0; i < n; i++) if (freq[i]) { lengths[i] = 1; break; }
        return;
    }

    /* array-based Huffman over up to 2n-1 nodes */
    int nn = 2 * n;
    uint64_t *f = xcalloc((size_t)nn, sizeof(uint64_t));
    int *parent = xcalloc((size_t)nn, sizeof(int));
    uint8_t *node_alive = xcalloc((size_t)nn, 1);
    for (int i = 0; i < n; i++) { f[i] = freq[i]; parent[i] = -1; node_alive[i] = freq[i] ? 1 : 0; }
    int next = n;
    int alive = cnt;
    while (alive > 1) {
        int a = -1, b = -1;
        for (int i = 0; i < next; i++) {
            if (!node_alive[i]) continue;
            if (a < 0 || f[i] < f[a]) { b = a; a = i; }
            else if (b < 0 || f[i] < f[b]) b = i;
        }
        /* a, b are the two smallest (a smallest, b second; ties resolve to
         * lower node indices, which keeps the build deterministic) */
        f[next] = f[a] + f[b];
        parent[a] = next; parent[b] = next;
        parent[next] = -1;
        node_alive[a] = 0; node_alive[b] = 0; node_alive[next] = 1;
        next++;
        alive--;
    }

    /* depth of every leaf via parent chain */
    int bl_count[16];
    memset(bl_count, 0, sizeof(bl_count));
    int *depth = xcalloc((size_t)n, sizeof(int));
    int maxd = 0;
    for (int i = 0; i < n; i++) {
        if (!freq[i]) continue;
        int d = 0, p = i;
        while (parent[p] >= 0) { p = parent[p]; d++; }
        depth[i] = d;
        if (d > maxd) maxd = d;
        bl_count[d > maxlen ? maxlen : d]++;
    }

    /* miniz-style overfull fix: lengths were clamped to maxlen, which makes
     * the scaled Kraft sum exceed 2^maxlen; pull nodes up until exact */
    {
        long total = 0;
        int sum = 0;
        for (int l = 1; l <= maxlen; l++) {
            total += (long)bl_count[l] << (maxlen - l);
            sum += bl_count[l];
        }
        if (getenv("EFX_TEXRESIZE_DEBUG"))
            fprintf(stderr, "[huff] n=%d cnt=%d maxd=%d maxlen=%d sum=%d total=%ld full=%ld\n",
                    n, cnt, maxd, maxlen, sum, total, 1L << maxlen);
        long full = 1L << maxlen;
        long guard = 0;
        while (total != full) {
            if (total < full || bl_count[maxlen] <= 0)
                exit(die_internal("huffman length fix stalled (total=%ld)", total));
            bl_count[maxlen]--;
            int moved = 0;
            for (int l = maxlen - 1; l >= 1; l--) {
                if (bl_count[l] > 0) { bl_count[l]--; bl_count[l + 1] += 2; moved = 1; break; }
            }
            if (!moved) exit(die_internal("huffman fix: no level below maxlen populated"));
            total--;
            if (++guard > full) exit(die_internal("huffman length fix loop"));
        }
        if (getenv("EFX_TEXRESIZE_DEBUG")) {
            int s2 = 0; long t2 = 0;
            for (int l = 1; l <= maxlen; l++) { s2 += bl_count[l]; t2 += (long)bl_count[l] << (maxlen - l); }
            fprintf(stderr, "[huff] after fix: sum=%d total=%ld\n", s2, t2);
        }
    }

    /* reassign: deepest lengths to the rarest symbols (deterministic).
     * Scan down from the UNCLAMPED maximum depth - clamped symbols live
     * beyond maxlen and must still be ordered first (rarest). */
    {
        int *order = xcalloc((size_t)cnt, sizeof(int));
        int m = 0;
        for (int l = maxd; l >= 1; l--)          /* unclamped depth desc */
            for (int i = 0; i < n; i++)
                if (freq[i] && depth[i] == l) order[m++] = i;
        /* stable-equivalent: within equal depth, ascending symbol index
         * (the loop above yields that naturally) */
        int at = 0;
        for (int l = maxlen; l >= 1; l--) {
            for (int k = 0; k < bl_count[l]; k++) {
                if (at >= cnt) exit(die_internal("huffman reassign overflow"));
                lengths[order[at++]] = (uint8_t)l;
            }
        }
        if (at != cnt) exit(die_internal("huffman reassign underflow (%d of %d)", at, cnt));
        free(order);
    }
    free(depth); free(f); free(parent); free(node_alive);
}

static void huff_codes(const uint8_t *lengths, int n, uint16_t *codes)
{
    int bl_count[16];
    memset(bl_count, 0, sizeof(bl_count));
    for (int i = 0; i < n; i++) bl_count[lengths[i]]++;
    bl_count[0] = 0;
    uint32_t code = 0;
    uint16_t next[16];
    for (int bits = 1; bits <= 15; bits++) {
        code = (code + (uint32_t)bl_count[bits - 1]) << 1;
        next[bits] = (uint16_t)code;
    }
    for (int i = 0; i < n; i++)
        codes[i] = lengths[i] ? next[lengths[i]]++ : 0;
}

#define LZ_HBITS     15
#define LZ_HSIZE     (1 << LZ_HBITS)
#define LZ_WINDOW    32768
#define LZ_MIN_MATCH 3
#define LZ_MAX_MATCH 258
#define LZ_MAX_CHAIN 256

/* Token: literal = byte value (<256); match = 0x80000000 | (len << 16) | dist */
typedef struct {
    const uint8_t *d;
    size_t n;
    int32_t *head;      /* LZ_HSIZE entries */
    int32_t *prev;      /* LZ_WINDOW entries */
} lz_ctx;

static unsigned lz_hash3(const uint8_t *p)
{
    uint32_t v = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16);
    v *= 0x9E3779B1u;
    return (v >> (32 - LZ_HBITS)) & (LZ_HSIZE - 1);
}

static void lz_insert(lz_ctx *L, size_t pos)
{
    unsigned h = lz_hash3(L->d + pos);
    L->prev[pos & (LZ_WINDOW - 1)] = L->head[h];
    L->head[h] = (int32_t)pos;
}

/* longest match for position pos; returns length (>=3) or 0 */
static int lz_find(lz_ctx *L, size_t pos, size_t *dist_out)
{
    if (pos + LZ_MIN_MATCH > L->n) return 0;
    int best = 0;
    size_t best_dist = 0;
    size_t limit = (pos > LZ_WINDOW) ? pos - LZ_WINDOW : 0;
    int chain = 0;
    int32_t cand = L->head[lz_hash3(L->d + pos)];
    while (cand >= 0 && (size_t)cand >= limit && chain++ < LZ_MAX_CHAIN) {
        size_t c = (size_t)cand;
        unsigned l = 0;
        while (l < LZ_MAX_MATCH && pos + l < L->n && L->d[c + l] == L->d[pos + l]) l++;
        if ((int)l > best) {
            best = (int)l;
            best_dist = pos - c;
            if (best >= LZ_MAX_MATCH) break;
        }
        cand = L->prev[c & (LZ_WINDOW - 1)];
    }
    if (best >= LZ_MIN_MATCH) { *dist_out = best_dist; return best; }
    return 0;
}

static void lz_tokenize(const uint8_t *d, size_t n, uint32_t *tokens, size_t *ntok_out)
{
    lz_ctx L;
    L.d = d; L.n = n;
    L.head = xmalloc(sizeof(int32_t) * LZ_HSIZE);
    L.prev = xmalloc(sizeof(int32_t) * LZ_WINDOW);
    for (int i = 0; i < LZ_HSIZE; i++) L.head[i] = -1;
    for (int i = 0; i < LZ_WINDOW; i++) L.prev[i] = -1;
    size_t ntok = 0;

    size_t i = 0;
    while (i < n) {
        size_t cur_dist = 0;
        int cur_len = lz_find(&L, i, &cur_dist);

        if (cur_len >= LZ_MIN_MATCH && cur_len < LZ_MAX_MATCH && i + 1 < n) {
            /* lazy evaluation: prefer a longer match starting one byte later */
            size_t nd = 0;
            int nl = lz_find(&L, i + 1, &nd);
            if (nl > cur_len) {
                tokens[ntok++] = d[i];
                lz_insert(&L, i);
                i++;
                continue;
            }
        }

        if (cur_len >= LZ_MIN_MATCH) {
            tokens[ntok++] = 0x80000000u | ((uint32_t)cur_len << 16) | (uint32_t)cur_dist;
            size_t end = i + (size_t)cur_len;
            for (size_t k = i; k < end; k++)
                if (k + LZ_MIN_MATCH <= n) lz_insert(&L, k);
            i = end;
        } else {
            tokens[ntok++] = d[i];
            if (i + LZ_MIN_MATCH <= n) lz_insert(&L, i);
            i++;
        }
    }
    free(L.head);
    free(L.prev);
    *ntok_out = ntok;
}

static int len_code_of(int len)
{
    int idx = 28;
    while (idx > 0 && LBASE[idx] > len) idx--;
    return idx;
}

static int dist_code_of(int dist)
{
    int idx = 29;
    while (idx > 0 && DBASE[idx] > dist) idx--;
    return idx;
}

static void emit_stored(const uint8_t *data, size_t n, bytebuf *out)
{
    size_t off = 0;
    do {
        size_t blk = n - off;
        if (blk > 65535) blk = 65535;
        int bfinal = (off + blk == n) ? 1 : 0;
        bb_push(out, (uint8_t)(bfinal & 1));          /* bit-packed: BFINAL + BTYPE=00 */
        bb_push(out, (uint8_t)(blk & 0xFF));
        bb_push(out, (uint8_t)(blk >> 8));
        bb_push(out, (uint8_t)(~blk & 0xFF));
        bb_push(out, (uint8_t)((~blk >> 8) & 0xFF));
        bb_write(out, data + off, blk);
        off += blk;
    } while (off < n);
}

static void deflate_data(const uint8_t *data, size_t n, bytebuf *out)
{
    bitwriter bw;
    bw.b = out; bw.acc = 0; bw.nbits = 0;

    if (n == 0) {
        bw_bits(&bw, 1, 1);                           /* BFINAL */
        bw_bits(&bw, 1, 2);                           /* BTYPE=01 fixed */
        bw_code(&bw, 0, 7);                           /* EOB (256) */
        bw_flush(&bw);
        return;
    }

    uint32_t *tokens = xmalloc(sizeof(uint32_t) * n);
    size_t ntok = 0;
    lz_tokenize(data, n, tokens, &ntok);

    if (ntok < 16) {
        /* tiny payload: fixed Huffman avoids header overhead */
        uint8_t ll[288], dl[30];
        for (int i = 0; i < 144; i++) ll[i] = 8;
        for (int i = 144; i < 256; i++) ll[i] = 9;
        for (int i = 256; i < 280; i++) ll[i] = 7;
        for (int i = 280; i < 288; i++) ll[i] = 8;
        memset(dl, 5, sizeof(dl));
        uint16_t lc[288], dc[30];
        huff_codes(ll, 288, lc);
        huff_codes(dl, 30, dc);
        bw_bits(&bw, 1, 1);
        bw_bits(&bw, 1, 2);
        for (size_t t = 0; t < ntok; t++) {
            uint32_t tok = tokens[t];
            if (tok & 0x80000000u) {
                int len = (int)((tok >> 16) & 0x1FFu);
                int dist = (int)(tok & 0xFFFFu);
                int li = len_code_of(len);
                bw_code(&bw, lc[257 + li], ll[257 + li]);
                if (LEXT[li]) bw_bits(&bw, (uint32_t)(len - LBASE[li]), LEXT[li]);
                int di = dist_code_of(dist);
                bw_code(&bw, dc[di], dl[di]);
                if (DEXT[di]) bw_bits(&bw, (uint32_t)(dist - DBASE[di]), DEXT[di]);
            } else {
                bw_code(&bw, lc[tok], ll[tok]);
            }
        }
        bw_code(&bw, lc[256], ll[256]);
        bw_flush(&bw);
        free(tokens);
        return;
    }

    /* dynamic Huffman block */
    uint32_t flit[286], fdist[30];
    memset(flit, 0, sizeof(flit));
    memset(fdist, 0, sizeof(fdist));
    for (size_t t = 0; t < ntok; t++) {
        uint32_t tok = tokens[t];
        if (tok & 0x80000000u) {
            int len = (int)((tok >> 16) & 0x1FFu);
            int dist = (int)(tok & 0xFFFFu);
            flit[257 + len_code_of(len)]++;
            fdist[dist_code_of(dist)]++;
        } else {
            flit[tok]++;
        }
    }
    flit[256]++;                                      /* EOB */

    uint8_t ll[286], dl[30];
    huff_lengths(flit, 286, 15, ll);
    huff_lengths(fdist, 30, 15, dl);

    /* combined code-length sequence for lit+dist, RLE-compressed with 16/17/18 */
    int hlit = 286, hdist = 30;
    while (hlit > 257 && ll[hlit - 1] == 0) hlit--;
    while (hdist > 1 && dl[hdist - 1] == 0) hdist--;

    uint8_t seq[316];
    memcpy(seq, ll, (size_t)hlit);
    memcpy(seq + hlit, dl, (size_t)hdist);
    int seqlen = hlit + hdist;

    struct { uint8_t sym; uint8_t val, bits; } cl[316 + 2];
    int ncl = 0;
    uint32_t fcl[19];
    memset(fcl, 0, sizeof(fcl));
    int i = 0;
    while (i < seqlen) {
        uint8_t v = seq[i];
        int run = 1;
        while (i + run < seqlen && seq[i + run] == v) run++;
        i += run;
        if (v == 0) {
            while (run >= 11) {
                int r = run > 138 ? 138 : run;
                cl[ncl].sym = 18; cl[ncl].val = (uint8_t)(r - 11); cl[ncl].bits = 7;
                fcl[18]++; ncl++; run -= r;
            }
            while (run >= 3) {
                int r = run > 10 ? 10 : run;
                cl[ncl].sym = 17; cl[ncl].val = (uint8_t)(r - 3); cl[ncl].bits = 3;
                fcl[17]++; ncl++; run -= r;
            }
            while (run-- > 0) { cl[ncl].sym = 0; cl[ncl].val = 0; cl[ncl].bits = 0; fcl[0]++; ncl++; }
        } else {
            cl[ncl].sym = v; cl[ncl].val = 0; cl[ncl].bits = 0; fcl[v]++; ncl++; run--;
            while (run >= 3) {
                int r = run > 6 ? 6 : run;
                cl[ncl].sym = 16; cl[ncl].val = (uint8_t)(r - 3); cl[ncl].bits = 2;
                fcl[16]++; ncl++; run -= r;
            }
            while (run-- > 0) { cl[ncl].sym = v; cl[ncl].val = 0; cl[ncl].bits = 0; fcl[v]++; ncl++; }
        }
    }

    uint8_t cll[19];
    huff_lengths(fcl, 19, 7, cll);
    uint16_t clc[19];
    huff_codes(cll, 19, clc);

    int hclen = 19;
    while (hclen > 4 && cll[CLORDER[hclen - 1]] == 0) hclen--;

    uint16_t lc[286], dc[30];
    huff_codes(ll, 286, lc);
    huff_codes(dl, 30, dc);

    bw_bits(&bw, 1, 1);                               /* BFINAL */
    bw_bits(&bw, 2, 2);                               /* BTYPE=10 dynamic */
    bw_bits(&bw, (uint32_t)(hlit - 257), 5);
    bw_bits(&bw, (uint32_t)(hdist - 1), 5);
    bw_bits(&bw, (uint32_t)(hclen - 4), 4);
    for (int k = 0; k < hclen; k++)
        bw_bits(&bw, cll[CLORDER[k]], 3);
    for (int k = 0; k < ncl; k++) {
        bw_code(&bw, clc[cl[k].sym], cll[cl[k].sym]);
        if (cl[k].bits) bw_bits(&bw, cl[k].val, cl[k].bits);
    }
    for (size_t t = 0; t < ntok; t++) {
        uint32_t tok = tokens[t];
        if (tok & 0x80000000u) {
            int len = (int)((tok >> 16) & 0x1FFu);
            int dist = (int)(tok & 0xFFFFu);
            int li = len_code_of(len);
            bw_code(&bw, lc[257 + li], ll[257 + li]);
            if (LEXT[li]) bw_bits(&bw, (uint32_t)(len - LBASE[li]), LEXT[li]);
            int di = dist_code_of(dist);
            bw_code(&bw, dc[di], dl[di]);
            if (DEXT[di]) bw_bits(&bw, (uint32_t)(dist - DBASE[di]), DEXT[di]);
        } else {
            bw_code(&bw, lc[tok], ll[tok]);
        }
    }
    bw_code(&bw, lc[256], ll[256]);
    bw_flush(&bw);
    free(tokens);
}

static void zlib_compress(const uint8_t *data, size_t n, bytebuf *out)
{
    bytebuf def;
    bb_init(&def);
    deflate_data(data, n, &def);

    size_t stored_size = n + 5 * (n / 65535 + 1) + 2;
    if (def.n >= stored_size) {
        bb_free(&def);
        bb_init(&def);
        emit_stored(data, n, &def);
    }

    bb_push(out, 0x78);                               /* CMF: deflate, 32K window */
    bb_push(out, 0x9C);                               /* FLG: check bits valid */
    bb_write(out, def.d, def.n);
    bb_be32(out, adler32_buf(data, n));
    bb_free(&def);
}

/* ------------------------------------------------------------------ */
/* PNG decode                                                          */
/* ------------------------------------------------------------------ */

typedef struct {
    int w, h, ch;           /* ch in 1..4 after palette/tRNS expansion */
    uint16_t *px;           /* w*h*ch samples, normalized to 16-bit scale */
} img16;

typedef struct {
    int w, h, ch;
    uint8_t *px;            /* w*h*ch samples, 8-bit */
} img8;

static const int AX[7] = { 0, 4, 0, 2, 0, 1, 0 };
static const int AY[7] = { 0, 0, 4, 0, 2, 0, 1 };
static const int ADX[7] = { 8, 8, 4, 4, 2, 2, 1 };
static const int ADY[7] = { 8, 8, 8, 4, 4, 2, 2 };

static const uint8_t PNG_SIG[PNG_SIG_SIZE] = { 137, 80, 78, 71, 13, 10, 26, 10 };

static int paeth(int a, int b, int c)
{
    int p = a + b - c;
    int pa = p > a ? p - a : a - p;
    int pb = p > b ? p - b : b - p;
    int pc = p > c ? p - c : c - p;
    if (pa <= pb && pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

static uint16_t be16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }

static uint32_t rd_be32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

/* Parse only the header chunk (for --verify). Returns 0 on success. */
static int png_probe(const uint8_t *d, size_t n, int *w, int *h, int *ch)
{
    if (n < PNG_SIG_SIZE + 12 || memcmp(d, PNG_SIG, PNG_SIG_SIZE) != 0)
        return -1;
    size_t off = PNG_SIG_SIZE;
    uint32_t len = rd_be32(d + off);
    if (len != 13 || n - off < 12 + 13) return -1;
    if (memcmp(d + off + 4, "IHDR", 4) != 0) return -1;
    const uint8_t *p = d + off + 8;
    uint32_t width = rd_be32(p), height = rd_be32(p + 4);
    int depth = p[8], ctype = p[9];
    if (p[10] != 0 || p[11] != 0) return -1;
    int interlace = p[12];
    if (interlace != 0 && interlace != 1) return -1;
    if (width == 0 || height == 0 || width > PNG_MAX_DIM || height > PNG_MAX_DIM)
        return -1;
    int ok = 0;
    switch (ctype) {
        case 0: ok = (depth == 1 || depth == 2 || depth == 4 || depth == 8 || depth == 16); *ch = 1; break;
        case 2: ok = (depth == 8 || depth == 16); *ch = 3; break;
        case 3: ok = (depth == 1 || depth == 2 || depth == 4 || depth == 8); *ch = 3; break;
        case 4: ok = (depth == 8 || depth == 16); *ch = 2; break;
        case 6: ok = (depth == 8 || depth == 16); *ch = 4; break;
        default: ok = 0; break;
    }
    if (!ok) return -1;
    *w = (int)width;
    *h = (int)height;
    return 0;
}

static int png_decode(const uint8_t *d, size_t n, img16 *im)
{
    int w, h, probe_ch;
    if (png_probe(d, n, &w, &h, &probe_ch) != 0) return -1;
    size_t off = PNG_SIG_SIZE;

    int depth = 0, ctype = 0, interlace = 0;
    uint8_t palette[768];
    int pal_n = 0;
    uint8_t trns_alpha[256];
    int trns_n = 0;
    int have_trns_gray = 0, have_trns_rgb = 0;
    uint16_t trns_gray = 0, trns_rgb[3] = { 0, 0, 0 };
    // Both buffers are owned by the common cleanup label. Initialize them
    // before any chunk-validation branch can jump to `done`.
    bytebuf idat, raw;
    bb_init(&idat);
    bb_init(&raw);
    int seen_idat = 0, seen_iend = 0, rc = -1;

    while (off + 12 <= n) {
        uint32_t len = rd_be32(d + off);
        const uint8_t *type = d + off + 4;
        if (len > n - off - 12) goto done;            /* chunk overruns file */
        const uint8_t *data = d + off + 8;
        uint32_t crc = rd_be32(data + len);
        if (crc32_buf(type, len + 4) != crc) goto done;

        if (memcmp(type, "IHDR", 4) == 0) {
            /* already validated by png_probe; keep parsing for ancillaries */
        } else if (memcmp(type, "PLTE", 4) == 0) {
            if (len % 3 != 0 || len / 3 > 256) goto done;
            pal_n = (int)(len / 3);
            memcpy(palette, data, len);
        } else if (memcmp(type, "tRNS", 4) == 0) {
            if (ctype == 3) {
                if (len > 256) goto done;
                trns_n = (int)len;
                memcpy(trns_alpha, data, len);
            } else if (ctype == 0) {
                if (len != 2) goto done;
                have_trns_gray = 1;
                trns_gray = be16(data);
            } else if (ctype == 2) {
                if (len != 6) goto done;
                have_trns_rgb = 1;
                trns_rgb[0] = be16(data);
                trns_rgb[1] = be16(data + 2);
                trns_rgb[2] = be16(data + 4);
            } else {
                goto done;                            /* tRNS forbidden for 4/6 */
            }
        } else if (memcmp(type, "IDAT", 4) == 0) {
            bb_write(&idat, data, len);
            seen_idat = 1;
        } else if (memcmp(type, "IEND", 4) == 0) {
            seen_iend = 1;
            break;
        }
        /* unknown/ancillary chunks are skipped (CRC verified above);
         * a non-IDAT chunk between IDATs is a spec violation and rejected */
        if (seen_idat && memcmp(type, "IDAT", 4) != 0) goto done;

        off += 12 + len;
        if (memcmp(type, "IHDR", 4) == 0) {
            const uint8_t *p = d + PNG_SIG_SIZE + 8;
            depth = p[8];
            ctype = p[9];
            interlace = p[12];
        }
    }
    if (!seen_idat || !seen_iend || idat.n == 0) goto done;

    int pre_ch = (ctype == 0) ? 1 : (ctype == 2) ? 3 : (ctype == 3) ? 1 :
                 (ctype == 4) ? 2 : 4;
    int ch;
    if (ctype == 0) ch = have_trns_gray ? 2 : 1;
    else if (ctype == 2) ch = have_trns_rgb ? 4 : 3;
    else if (ctype == 3) ch = (trns_n > 0) ? 4 : 3;
    else ch = pre_ch;

    int bpp_bits = pre_ch * depth;
    int bpp = (bpp_bits + 7) / 8;                     /* bytes per pixel unit */

    if (inflate_zlib(idat.d, idat.n, &raw) != 0) { bb_free(&raw); goto done; }

    /* expected inflated size */
    size_t expect = 0;
    if (interlace == 0) {
        size_t rowbytes = ((size_t)w * bpp_bits + 7) / 8;
        expect = (size_t)h * (rowbytes + 1);
    } else {
        for (int p = 0; p < 7; p++) {
            int pw = (w - AX[p] + ADX[p] - 1) / ADX[p];
            int ph = (h - AY[p] + ADY[p] - 1) / ADY[p];
            if (pw <= 0 || ph <= 0) continue;
            size_t rowbytes = ((size_t)pw * bpp_bits + 7) / 8;
            expect += (size_t)ph * (rowbytes + 1);
        }
    }
    if (raw.n != expect) { bb_free(&raw); goto done; }

    im->w = w; im->h = h; im->ch = ch;
    im->px = xcalloc((size_t)w * h * ch, sizeof(uint16_t));

    uint16_t norm = (uint16_t)(65535u / ((1u << depth) - 1u));   /* exact for depth|16 */

    /* unfilter + convert, pass by pass */
    size_t roff = 0;
    int passes = (interlace == 0) ? 1 : 7;
    for (int p = 0; p < passes; p++) {
        int ox = (interlace == 0) ? 0 : AX[p];
        int oy = (interlace == 0) ? 0 : AY[p];
        int sx = (interlace == 0) ? 1 : ADX[p];
        int sy = (interlace == 0) ? 1 : ADY[p];
        int pw = (w - ox + sx - 1) / sx;
        int ph = (h - oy + sy - 1) / sy;
        if (interlace == 1 && (pw <= 0 || ph <= 0)) continue;
        size_t rowbytes = ((size_t)pw * bpp_bits + 7) / 8;

        uint8_t *cur = xmalloc(rowbytes);
        uint8_t *prev = xmalloc(rowbytes);
        memset(prev, 0, rowbytes);
        for (int y = 0; y < ph; y++) {
            int f = raw.d[roff++];
            memcpy(cur, raw.d + roff, rowbytes);
            roff += rowbytes;
            for (size_t x = 0; x < rowbytes; x++) {
                int a = (x >= (size_t)bpp) ? cur[x - bpp] : 0;
                int b = (y > 0) ? prev[x] : 0;
                int c = (x >= (size_t)bpp && y > 0) ? prev[x - bpp] : 0;
                switch (f) {
                    case 0: break;
                    case 1: cur[x] = (uint8_t)(cur[x] + a); break;
                    case 2: cur[x] = (uint8_t)(cur[x] + b); break;
                    case 3: cur[x] = (uint8_t)(cur[x] + ((a + b) >> 1)); break;
                    case 4: cur[x] = (uint8_t)(cur[x] + paeth(a, b, c)); break;
                    default: { free(cur); free(prev); bb_free(&raw); goto done; }
                }
            }
            /* scatter pixels of this scanline */
            int dest_y = oy + y * sy;
            for (int x = 0; x < pw; x++) {
                int dest_x = ox + x * sx;
                size_t bit0 = (size_t)x * bpp_bits;
                uint16_t s[4];
                if (depth == 16) {
                    for (int k = 0; k < pre_ch; k++) s[k] = be16(cur + x * pre_ch * 2 + k * 2);
                } else if (depth == 8) {
                    /* 16-bit normalized representation of an 8-bit sample:
                     * x * 257 = x / 255 in [0,1] (matches GPU unorm8) */
                    for (int k = 0; k < pre_ch; k++) s[k] = (uint16_t)(cur[(size_t)x * pre_ch + k] * 257u);
                } else {
                    /* sub-byte gray (ctype 0 only), MSB-first packing */
                    int v = (cur[bit0 >> 3] >> (8 - (int)(bit0 & 7) - depth)) & ((1u << depth) - 1u);
                    s[0] = (uint16_t)(v * norm);
                }
                uint16_t *dst = im->px + ((size_t)dest_y * w + dest_x) * ch;
                if (ctype == 0) {
                    dst[0] = s[0];
                    if (ch == 2)
                        dst[1] = (have_trns_gray && s[0] == (uint16_t)(trns_gray * norm)) ? 0 : 65535;
                } else if (ctype == 2) {
                    dst[0] = s[0]; dst[1] = s[1]; dst[2] = s[2];
                    if (ch == 4)
                        dst[3] = (have_trns_rgb && s[0] == trns_rgb[0] &&
                                  s[1] == trns_rgb[1] && s[2] == trns_rgb[2]) ? 0 : 65535;
                } else if (ctype == 3) {
                    int idx = (depth == 8) ? (int)cur[x] :
                              (int)((cur[(bit0 >> 3)] >> (8 - (int)(bit0 & 7) - depth)) & ((1u << depth) - 1u));
                    if (idx >= pal_n) { free(cur); free(prev); bb_free(&raw); goto done; }
                    dst[0] = (uint16_t)(palette[idx * 3 + 0] * 257u);
                    dst[1] = (uint16_t)(palette[idx * 3 + 1] * 257u);
                    dst[2] = (uint16_t)(palette[idx * 3 + 2] * 257u);
                    if (ch == 4)
                        dst[3] = (idx < trns_n) ? (uint16_t)(trns_alpha[idx] * 257u) : 65535;
                } else if (ctype == 4) {
                    dst[0] = s[0]; dst[1] = s[1];
                } else {
                    dst[0] = s[0]; dst[1] = s[1]; dst[2] = s[2]; dst[3] = s[3];
                }
            }
            memcpy(prev, cur, rowbytes);
        }
        free(cur);
        free(prev);
    }

    bb_free(&raw);
    bb_free(&idat);
    return 0;
done:
    bb_free(&raw);
    bb_free(&idat);
    return rc;
}

/* ------------------------------------------------------------------ */
/* Lanczos3 resampler (premultiplied alpha)                            */
/* ------------------------------------------------------------------ */

static double lanczos3(double x)
{
    if (x <= -3.0 || x >= 3.0) return 0.0;
    if (x == 0.0) return 1.0;
    double px = 3.14159265358979323846 * x;
    return 3.0 * sin(px) * sin(px / 3.0) / (px * px);
}

typedef struct {
    int start, n;
    double *w;
} contrib;

typedef struct {
    contrib *c;         /* one per destination index */
    double *pool;
} axis_map;

static void axis_map_build(int src_n, int dst_n, axis_map *m)
{
    double scale = (double)src_n / (double)dst_n;
    double fmax = scale > 1.0 ? scale : 1.0;
    double radius = 3.0 * fmax;
    /* per-row tap span = ceil(c+r) - floor(c-r) + 1 < 2r + 3, so this
     * allocation bound is exact for every center alignment */
    int maxtaps = (int)(radius * 2.0) + 3;
    m->c = xmalloc(sizeof(contrib) * (size_t)dst_n);
    m->pool = xmalloc(sizeof(double) * (size_t)dst_n * (size_t)maxtaps);
    double *wp = m->pool;
    for (int i = 0; i < dst_n; i++) {
        double center = ((double)i + 0.5) * scale - 0.5;
        int j0 = (int)floor(center - radius);
        int j1 = (int)ceil(center + radius);
        if (j0 < 0) j0 = 0;
        if (j1 > src_n - 1) j1 = src_n - 1;
        int n = j1 - j0 + 1;
        double sum = 0.0;
        for (int j = j0; j <= j1; j++) {
            double wt = lanczos3((j - center) / fmax);
            wp[j - j0] = wt;
            sum += wt;
        }
        if (sum <= 0.0) {
            /* degenerate window: nearest-neighbor fallback */
            int j = (int)floor(center) + (center - floor(center) >= 0.5 ? 1 : 0);
            if (j < 0) j = 0;
            if (j > src_n - 1) j = src_n - 1;
            j0 = j; j1 = j; n = 1;
            wp[0] = 1.0;
            sum = 1.0;
        }
        double inv = 1.0 / sum;
        for (int k = 0; k < n; k++) wp[k] *= inv;
        m->c[i].start = j0;
        m->c[i].n = n;
        m->c[i].w = wp;
        wp += n;
    }
}

static void axis_map_free(axis_map *m)
{
    free(m->c);
    free(m->pool);
    m->c = NULL;
    m->pool = NULL;
}

/* Clamp helper for the sharpening kernel */
static int clampi(int v, int lo, int hi)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static void resize_image(const img16 *src, int dstW, int dstH, double sharpen, img8 *dst)
{
    int ch = src->ch;
    int premult = (ch == 2 || ch == 4);
    dst->w = dstW; dst->h = dstH; dst->ch = ch;
    dst->px = xmalloc((size_t)dstW * dstH * ch);

    axis_map mx, my;
    axis_map_build(src->w, dstW, &mx);
    axis_map_build(src->h, dstH, &my);

    /* vertical pass: source (16-bit) -> intermediate rows (float,
     * premultiplied by alpha on the fly) */
    float *inter = xmalloc(sizeof(float) * (size_t)dstH * src->w * ch);
    double a_scale = 1.0 / 65535.0;
    for (int y = 0; y < dstH; y++) {
        const contrib *cy = &my.c[y];
        float *row = inter + (size_t)y * src->w * ch;
        for (int x = 0; x < src->w; x++) {
            double acc[4] = { 0.0, 0.0, 0.0, 0.0 };
            for (int k = 0; k < cy->n; k++) {
                const uint16_t *p = src->px + ((size_t)(cy->start + k) * src->w + x) * ch;
                double wt = cy->w[k];
                if (premult) {
                    double a = p[ch - 1] * a_scale;
                    for (int c = 0; c < ch - 1; c++)
                        acc[c] += wt * ((double)p[c] * a_scale) * a;
                    acc[ch - 1] += wt * a;
                } else {
                    for (int c = 0; c < ch; c++)
                        acc[c] += wt * ((double)p[c] * a_scale);
                }
            }
            float *o = row + (size_t)x * ch;
            for (int c = 0; c < ch; c++) o[c] = (float)acc[c];
        }
    }

    /* horizontal pass -> destination float image (still premultiplied) */
    float *dstf = xmalloc(sizeof(float) * (size_t)dstW * dstH * ch);
    for (int y = 0; y < dstH; y++) {
        const float *irow = inter + (size_t)y * src->w * ch;
        float *drow = dstf + (size_t)y * dstW * ch;
        for (int x = 0; x < dstW; x++) {
            const contrib *cx = &mx.c[x];
            double acc[4] = { 0.0, 0.0, 0.0, 0.0 };
            for (int k = 0; k < cx->n; k++) {
                const float *p = irow + (size_t)(cx->start + k) * ch;
                double wt = cx->w[k];
                for (int c = 0; c < ch; c++)
                    acc[c] += wt * (double)p[c];
            }
            float *o = drow + (size_t)x * ch;
            for (int c = 0; c < ch; c++) o[c] = (float)acc[c];
        }
    }

    /* unpremultiply */
    if (premult) {
        for (size_t i = 0; i < (size_t)dstW * dstH; i++) {
            float *p = dstf + i * ch;
            double a = p[ch - 1];
            if (a > 1.0 / 65535.0) {
                for (int c = 0; c < ch - 1; c++) {
                    double v = (double)p[c] / a;
                    p[c] = (float)(v > 1.0 ? 1.0 : v);
                }
            } else {
                for (int c = 0; c < ch - 1; c++) p[c] = 0.0f;
            }
            if (p[ch - 1] > 1.0f) p[ch - 1] = 1.0f;
        }
    }

    /* optional unsharp mask (color channels only) */
    if (sharpen > 0.0) {
        float *blur = xmalloc(sizeof(float) * (size_t)dstW * dstH * ch);
        /* separable [1 2 1]/4 in both axes = 3x3 binomial /16 */
        for (int c = 0; c < ch - (premult ? 1 : 0); c++) {
            for (int y = 0; y < dstH; y++) {
                for (int x = 0; x < dstW; x++) {
                    double t = 0.0;
                    for (int k = -1; k <= 1; k++) {
                        int xx = clampi(x + k, 0, dstW - 1);
                        t += dstf[((size_t)y * dstW + xx) * ch + c] * ((k == 0) ? 0.5 : 0.25);
                    }
                    blur[((size_t)y * dstW + x) * ch + c] = (float)t;
                }
            }
            for (int y = 0; y < dstH; y++) {
                for (int x = 0; x < dstW; x++) {
                    double t = 0.0;
                    for (int k = -1; k <= 1; k++) {
                        int yy = clampi(y + k, 0, dstH - 1);
                        t += blur[((size_t)yy * dstW + x) * ch + c] * ((k == 0) ? 0.5 : 0.25);
                    }
                    size_t idx = ((size_t)y * dstW + x) * ch + c;
                    double v = dstf[idx] + sharpen * ((double)dstf[idx] - t);
                    dstf[idx] = (float)(v < 0.0 ? 0.0 : (v > 1.0 ? 1.0 : v));
                }
            }
        }
        free(blur);
    }

    /* quantize */
    for (size_t i = 0; i < (size_t)dstW * dstH * ch; i++) {
        double v = (double)dstf[i] * 255.0;
        int q = (int)floor(v + 0.5);
        if (q < 0) q = 0;
        if (q > 255) q = 255;
        dst->px[i] = (uint8_t)q;
    }

    free(inter);
    free(dstf);
    axis_map_free(&mx);
    axis_map_free(&my);
}

/* ------------------------------------------------------------------ */
/* PNG encode                                                          */
/* ------------------------------------------------------------------ */

static long row_filter_sad(const uint8_t *cur, const uint8_t *prev, size_t n, int bpp,
                           int f, uint8_t *out)
{
    long sad = 0;
    for (size_t x = 0; x < n; x++) {
        int a = (x >= (size_t)bpp) ? cur[x - bpp] : 0;
        int b = prev[x];
        int c = (x >= (size_t)bpp) ? prev[x - bpp] : 0;
        int v;
        switch (f) {
            case 0: v = cur[x]; break;
            case 1: v = cur[x] - a; break;
            case 2: v = cur[x] - b; break;
            case 3: v = cur[x] - ((a + b) >> 1); break;
            case 4: v = cur[x] - paeth(a, b, c); break;
            default: return -1;
        }
        out[x] = (uint8_t)v;
        sad += (v < 128) ? v : (256 - v);
    }
    return sad;
}

static void png_encode(const img8 *im, bytebuf *out)
{
    int ctype = (im->ch == 1) ? 0 : (im->ch == 2) ? 4 : (im->ch == 3) ? 2 : 6;
    size_t rowbytes = (size_t)im->w * im->ch;

    bytebuf raw;
    bb_init(&raw);
    uint8_t *cur = xmalloc(rowbytes);
    uint8_t *prev = xcalloc(rowbytes, 1);
    uint8_t *cand = xmalloc(rowbytes);
    uint8_t *best = xmalloc(rowbytes);
    for (int y = 0; y < im->h; y++) {
        memcpy(cur, im->px + (size_t)y * rowbytes, rowbytes);
        int best_f = 0;
        long best_sad = -1;
        for (int f = 0; f < 5; f++) {
            long sad = row_filter_sad(cur, prev, rowbytes, im->ch, f, cand);
            if (sad < 0) continue;
            if (best_sad < 0 || sad < best_sad) {
                best_sad = sad;
                best_f = f;
                memcpy(best, cand, rowbytes);
                if (sad == 0) break;    /* perfect hit: stop early */
            }
        }
        bb_push(&raw, (uint8_t)best_f);
        bb_write(&raw, best, rowbytes);
        memcpy(prev, cur, rowbytes);
    }
    free(cur); free(prev); free(cand); free(best);

    bytebuf z;
    bb_init(&z);
    zlib_compress(raw.d, raw.n, &z);
    bb_free(&raw);

    bytebuf ihdr;
    bb_init(&ihdr);
    bb_be32(&ihdr, (uint32_t)im->w);
    bb_be32(&ihdr, (uint32_t)im->h);
    bb_push(&ihdr, 8);        /* bit depth */
    bb_push(&ihdr, (uint8_t)ctype);
    bb_push(&ihdr, 0);        /* compression */
    bb_push(&ihdr, 0);        /* filter */
    bb_push(&ihdr, 0);        /* interlace */

    bb_write(out, PNG_SIG, PNG_SIG_SIZE);
    bb_be32(out, 13); bb_write(out, "IHDR", 4); bb_write(out, ihdr.d, 13);
    bb_be32(out, crc32_buf(out->d + out->n - 17, 17));
    bb_be32(out, (uint32_t)z.n); bb_write(out, "IDAT", 4); bb_write(out, z.d, z.n);
    bb_be32(out, crc32_buf(out->d + out->n - (z.n + 4), z.n + 4));
    bb_be32(out, 0); bb_write(out, "IEND", 4);
    bb_be32(out, crc32_buf(out->d + out->n - 4, 4));
    bb_free(&z);
    bb_free(&ihdr);
}

/* ------------------------------------------------------------------ */
/* file / path helpers                                                 */
/* ------------------------------------------------------------------ */

static int dir_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

static int read_file(const char *path, bytebuf *out)
{
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
    long sz = ftell(f);
    if (sz < 0 || (unsigned long)sz > 1024ul * 1024 * 1024) { fclose(f); return -1; }
    if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return -1; }
    bb_need(out, (size_t)sz + 1);
    if (sz > 0 && fread(out->d, 1, (size_t)sz, f) != (size_t)sz) { fclose(f); return -1; }
    out->n = (size_t)sz;
    fclose(f);
    return 0;
}

static int write_file(const char *path, const uint8_t *d, size_t n)
{
    char tmp[MAX_PATH_BUF];
    FILE *f;
    /* Keep the temporary on the destination volume and retain the old file
     * until the replacement is complete. */
    if (snprintf(tmp, sizeof(tmp), "%s.efx-tmp-%d", path, (int)EFX_GETPID()) >= (int)sizeof(tmp)) return -1;
    f = fopen(tmp, "wb");
    if (!f) return -1;
    if (n > 0 && fwrite(d, 1, n, f) != n) { fclose(f); remove(tmp); return -1; }
    if (fclose(f) != 0) { remove(tmp); return -1; }
#if defined(_WIN32)
    if (!MoveFileExA(tmp, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        remove(tmp);
        return -1;
    }
#else
    if (rename(tmp, path) != 0) { remove(tmp); return -1; }
#endif
    return 0;
}

static void mkdir_p(const char *path)
{
    char tmp[MAX_PATH_BUF];
    snprintf(tmp, sizeof(tmp), "%s", path);
    size_t len = strlen(tmp);
    for (size_t i = 1; i < len; i++) {
        if (tmp[i] == '/' || tmp[i] == '\\') {
            char c = tmp[i];
            tmp[i] = 0;
            if (tmp[0] && !dir_exists(tmp)) EFX_MKDIR(tmp);
            tmp[i] = c;
        }
    }
    if (!dir_exists(tmp)) EFX_MKDIR(tmp);
}

typedef struct {
    char name[260];
} name_entry;

static int cmp_name_ci(const void *a, const void *b)
{
    const name_entry *x = (const name_entry *)a, *y = (const name_entry *)b;
    return _stricmp(x->name, y->name);   /* case-insensitive, locale-free */
}

static int scan_dir_png(const char *path, name_entry **out, int *cnt)
{
    name_entry *list = NULL;
    int n = 0, cap = 0;
#if defined(_WIN32)
    char pattern[MAX_PATH_BUF];
    snprintf(pattern, sizeof(pattern), "%s\\*", path);
    WIN32_FIND_DATAA fd;
    HANDLE h = FindFirstFileA(pattern, &fd);
    if (h == INVALID_HANDLE_VALUE) { free(list); return -1; }
    do {
        const char *nm = fd.cFileName;
        if (!strcmp(nm, ".") || !strcmp(nm, "..")) continue;
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        size_t l = strlen(nm);
        if (l < 4 || _stricmp(nm + l - 4, ".png") != 0) continue;
        if (n == cap) { cap = cap ? cap * 2 : 16; list = xrealloc(list, sizeof(name_entry) * (size_t)cap); }
        snprintf(list[n].name, sizeof(list[n].name), "%s", nm);
        n++;
    } while (FindNextFileA(h, &fd));
    FindClose(h);
#else
    DIR *dp = opendir(path);
    if (!dp) { free(list); return -1; }
    struct dirent *e;
    while ((e = readdir(dp)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        struct stat st;
        char full[MAX_PATH_BUF];
        if (snprintf(full, sizeof(full), "%s/%s", path, e->d_name) >= (int)sizeof(full)) continue;
        if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        size_t l = strlen(e->d_name);
        if (l < 4 || strcasecmp(e->d_name + l - 4, ".png") != 0) continue;
        if (n == cap) { cap = cap ? cap * 2 : 16; list = xrealloc(list, sizeof(name_entry) * (size_t)cap); }
        snprintf(list[n].name, sizeof(list[n].name), "%s", e->d_name);
        n++;
    }
    closedir(dp);
#endif
    if (n > 1) qsort(list, (size_t)n, sizeof(name_entry), cmp_name_ci);
    *out = list;
    *cnt = n;
    return 0;
}

/* ------------------------------------------------------------------ */
/* root derivation (mirrors efx_catalog)                               */
/* ------------------------------------------------------------------ */

static void default_root(char *out, size_t cap)
{
    char exe[MAX_PATH_BUF];
    char walk[MAX_PATH_BUF];
#if defined(_WIN32)
    DWORD n = GetModuleFileNameA(NULL, exe, (DWORD)sizeof(exe));
    if (n == 0 || n >= sizeof(exe)) { snprintf(out, cap, "."); return; }
#else
    ssize_t n = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    if (n <= 0) { snprintf(out, cap, "."); return; }
    exe[n] = 0;
#endif
    /* Walk up until a directory containing both Shaders/EchelonFX and
     * Textures/EchelonFX is found - the codebase root. The tool then
     * switches into it and operates exclusively with root-relative paths,
     * so the pack can be moved to any drive or path. Falls back to "."
     * (pass --root explicitly). */
    snprintf(walk, sizeof(walk), "%s", exe);
    for (;;) {
        char *cut = strrchr(walk, '/');
        if (!cut) cut = strrchr(walk, '\\');
        if (!cut) break;
        *cut = 0;
        if (walk[0]) {
            char probe[MAX_PATH_BUF];
            snprintf(probe, sizeof(probe), "%s/Shaders/EchelonFX", walk);
            if (dir_exists(probe)) {
                snprintf(probe, sizeof(probe), "%s/Textures/EchelonFX", walk);
                if (dir_exists(probe)) { snprintf(out, cap, "%s", walk); return; }
            }
        }
    }
    snprintf(out, cap, ".");
}

/* ------------------------------------------------------------------ */
/* core operations                                                     */
/* ------------------------------------------------------------------ */

static int optimize_png_file(const char *path, const char *output_path, int write_output);

static int process_file(const char *path, const char *out_path, int std_w, int std_h,
                        double sharpen, int *resized, int *already)
{
    bytebuf src;
    bb_init(&src);
    if (read_file(path, &src) != 0) {
        bb_free(&src);
        return die_env("cannot read %s", path);
    }
    int w, h, ch;
    if (png_probe(src.d, src.n, &w, &h, &ch) != 0) {
        bb_free(&src);
        return die_env("%s is not a parseable PNG", path);
    }
    if (w == std_w && h == std_h) {
        (*already)++;
        bb_free(&src);
        /* --out remains a copy operation even when no resampling is needed.
         * The optimizer writes to that destination and leaves the source intact. */
        if (optimize_png_file(path, out_path, 1) != 0) return 3;
        report_line("%s: already %dx%d; losslessly optimized when smaller", path, std_w, std_h);
        return 0;
    }
    img16 im;
    if (png_decode(src.d, src.n, &im) != 0) {
        bb_free(&src);
        return die_env("%s failed full PNG decode", path);
    }
    bb_free(&src);

    img8 out;
    resize_image(&im, std_w, std_h, sharpen, &out);
    free(im.px);

    bytebuf enc;
    bb_init(&enc);
    png_encode(&out, &enc);
    free(out.px);

    if (write_file(out_path, enc.d, enc.n) != 0) {
        bb_free(&enc);
        return die_env("cannot write %s", out_path);
    }
    bb_free(&enc);
    if (optimize_png_file(out_path, out_path, 1) != 0) return 3;
    (*resized)++;
    report_line("%s: resized %dx%d -> %dx%d%s", path, w, h, std_w, std_h,
                (strcmp(out_path, path) != 0) ? " (to --out)" : "");
    return 0;
}

static int verify_file(const char *path, int std_w, int std_h, int *violations)
{
    bytebuf src;
    bb_init(&src);
    if (read_file(path, &src) != 0) {
        bb_free(&src);
        return die_env("cannot read %s", path);
    }
    int w, h, ch;
    if (png_probe(src.d, src.n, &w, &h, &ch) != 0) {
        bb_free(&src);
        (*violations)++;
        report_line("[NON-PNG] %s", path);
        bb_free(&src);
        return 0;
    }
    bb_free(&src);
    if (w == std_w && h == std_h) {
        report_line("[ok] %s: %dx%d", path, w, h);
    } else {
        (*violations)++;
        report_line("[VIOLATION] %s: %dx%d (standard is %dx%d)", path, w, h, std_w, std_h);
    }
    return 0;
}

/* Compute the exact filtered scanline byte count from IHDR, including
 * Adam7 pass geometry, without allocating or decoding pixels. */
static int png_expected_raw_size(const uint8_t *ihdr, size_t *expected_out)
{
    static const int ax[7] = {0, 4, 0, 2, 0, 1, 0};
    static const int ay[7] = {0, 0, 4, 0, 2, 0, 1};
    static const int dx[7] = {8, 8, 4, 4, 2, 2, 1};
    static const int dy[7] = {8, 8, 8, 4, 4, 2, 2};
    uint32_t width = rd_be32(ihdr), height = rd_be32(ihdr + 4);
    int depth = ihdr[8], colour = ihdr[9], interlace = ihdr[12], channels;
    uint64_t bits_per_pixel, total = 0;
    int pass_count = interlace ? 7 : 1;
    if (colour == 0) channels = 1;
    else if (colour == 2) channels = 3;
    else if (colour == 3) channels = 1;
    else if (colour == 4) channels = 2;
    else if (colour == 6) channels = 4;
    else return -1;
    bits_per_pixel = (uint64_t)channels * (uint64_t)depth;
    for (int pass = 0; pass < pass_count; pass++) {
        uint64_t pass_w, pass_h, row_bits, row_bytes, pass_bytes;
        if (!interlace) {
            pass_w = width;
            pass_h = height;
        } else {
            pass_w = width <= (uint32_t)ax[pass] ? 0 :
                ((uint64_t)width - (uint64_t)ax[pass] + (uint64_t)dx[pass] - 1u) / (uint64_t)dx[pass];
            pass_h = height <= (uint32_t)ay[pass] ? 0 :
                ((uint64_t)height - (uint64_t)ay[pass] + (uint64_t)dy[pass] - 1u) / (uint64_t)dy[pass];
        }
        if (pass_w == 0 || pass_h == 0) continue;
        row_bits = pass_w * bits_per_pixel;
        row_bytes = (row_bits + 7u) / 8u;
        if (row_bytes >= (uint64_t)SIZE_MAX || pass_h > UINT64_MAX / (row_bytes + 1u)) return -1;
        pass_bytes = pass_h * (row_bytes + 1u);
        if (total > UINT64_MAX - pass_bytes) return -1;
        total += pass_bytes;
        if (total > PNG_MAX_RAW_BYTES) return -1;
    }
    if (total == 0 || total > (uint64_t)SIZE_MAX) return -1;
    *expected_out = (size_t)total;
    return 0;
}

/* Validate filter-byte tags along each non-interlaced or Adam7 scanline. */
static int png_validate_scanline_filters(const uint8_t *ihdr, const uint8_t *raw, size_t raw_size)
{
    static const int ay[7] = {0, 0, 4, 0, 2, 0, 1};
    static const int dy[7] = {8, 8, 8, 4, 4, 2, 2};
    static const int ax[7] = {0, 4, 0, 2, 0, 1, 0};
    static const int dx[7] = {8, 8, 4, 4, 2, 2, 1};
    uint32_t width = rd_be32(ihdr), height = rd_be32(ihdr + 4);
    int depth = ihdr[8], colour = ihdr[9], interlace = ihdr[12], channels;
    uint64_t bits_per_pixel;
    size_t offset = 0;
    int passes = interlace ? 7 : 1;
    if (colour == 0) channels = 1;
    else if (colour == 2) channels = 3;
    else if (colour == 3) channels = 1;
    else if (colour == 4) channels = 2;
    else if (colour == 6) channels = 4;
    else return 0;
    bits_per_pixel = (uint64_t)channels * (uint64_t)depth;
    for (int pass = 0; pass < passes; pass++) {
        uint64_t pw, ph, rowbytes;
        if (!interlace) { pw = width; ph = height; }
        else {
            pw = width <= (uint32_t)ax[pass] ? 0 :
                ((uint64_t)width - (uint64_t)ax[pass] + (uint64_t)dx[pass] - 1u) / (uint64_t)dx[pass];
            ph = height <= (uint32_t)ay[pass] ? 0 :
                ((uint64_t)height - (uint64_t)ay[pass] + (uint64_t)dy[pass] - 1u) / (uint64_t)dy[pass];
        }
        if (pw == 0 || ph == 0) continue;
        rowbytes = (pw * bits_per_pixel + 7u) / 8u;
        for (uint64_t y = 0; y < ph; y++) {
            if (offset >= raw_size || raw[offset] > 4u) return 0;
            offset += (size_t)rowbytes + 1u;
        }
    }
    return offset == raw_size;
}

/* Append a PNG chunk and calculate the CRC across its type and payload. */
static void png_append_chunk(bytebuf *out, const char type[4], const uint8_t *data, size_t len)
{
    size_t start = out->n;
    bb_be32(out, (uint32_t)len);
    bb_write(out, type, 4);
    if (len) bb_write(out, data, len);
    bb_be32(out, crc32_buf(out->d + start + 4, len + 4));
}

/* Recompress only IDAT. All non-IDAT chunks (including ICC/gamma profiles,
 * palette/transparency and text metadata) are copied byte-for-byte. Pixel
 * scanlines are inflated and recompressed verbatim; replacement is made only
 * when the complete PNG becomes smaller.
 *
 * output_path == NULL performs read-only validation. A distinct output_path
 * receives the optimized PNG, or an exact copy if recompression is not
 * smaller. Catalog --check uses this to build expected assets in scratch. */
static int optimize_png_file(const char *path, const char *output_path, int write_output)
{
    bytebuf source, idat, raw, compressed, encoded, verify;
    int w = 0, h = 0, ch = 0, rc = 0, optimized = 0;
    size_t expected = 0, off, chosen_size = 0;
    const uint8_t *ihdr = NULL, *chosen = NULL;
    int seen_ihdr = 0, seen_idat = 0, idat_ended = 0, seen_iend = 0;
    bb_init(&source); bb_init(&idat); bb_init(&raw); bb_init(&compressed);
    bb_init(&encoded); bb_init(&verify);
    if (read_file(path, &source) != 0) {
        rc = die_env("cannot read PNG %s", path); goto done;
    }
    if (png_probe(source.d, source.n, &w, &h, &ch) != 0) {
        rc = die_env("%s is not a supported PNG", path); goto done;
    }

    /* Validate the entire chunk chain and every CRC before changing bytes. */
    off = PNG_SIG_SIZE;
    while (off + 12u <= source.n) {
        uint32_t len = rd_be32(source.d + off);
        const uint8_t *type = source.d + off + 4;
        const uint8_t *data = source.d + off + 8;
        if ((size_t)len > source.n - off - 12u) {
            rc = die_env("%s contains a truncated PNG chunk", path); goto done;
        }
        if (crc32_buf(type, (size_t)len + 4u) != rd_be32(data + len)) {
            rc = die_env("%s contains a PNG chunk with an invalid CRC", path); goto done;
        }
        if (!seen_ihdr) {
            if (memcmp(type, "IHDR", 4) != 0 || len != 13u) {
                rc = die_env("%s does not begin with a valid IHDR chunk", path); goto done;
            }
            ihdr = data;
            seen_ihdr = 1;
        } else if (memcmp(type, "IHDR", 4) == 0) {
            rc = die_env("%s contains a duplicate IHDR chunk", path); goto done;
        }
        if (memcmp(type, "IDAT", 4) == 0) {
            if (!seen_ihdr || idat_ended) {
                rc = die_env("%s contains non-contiguous PNG IDAT chunks", path); goto done;
            }
            if ((size_t)len > SIZE_MAX - idat.n) {
                rc = die_env("%s IDAT stream is too large", path); goto done;
            }
            bb_write(&idat, data, len);
            seen_idat = 1;
        } else if (seen_idat) {
            idat_ended = 1;
        }
        if (memcmp(type, "IEND", 4) == 0) {
            if (!seen_idat || len != 0u) {
                rc = die_env("%s has an invalid IEND chunk", path); goto done;
            }
            seen_iend = 1;
            off += (size_t)len + 12u;
            if (off != source.n) {
                rc = die_env("%s contains trailing bytes after IEND", path); goto done;
            }
            break;
        }
        off += (size_t)len + 12u;
    }
    if (!seen_ihdr || !seen_idat || !seen_iend || idat.n < 6u || ihdr == NULL) {
        rc = die_env("%s is missing a required PNG chunk or has an empty IDAT stream", path);
        goto done;
    }
    if (png_expected_raw_size(ihdr, &expected) != 0) {
        rc = die_env("%s has unsupported or excessive PNG scanline dimensions", path);
        goto done;
    }

    /* Bound inflation to the IHDR-derived scanline footprint. */
    {
        size_t previous_limit = g_inflate_limit;
        g_inflate_limit = expected;
        if (inflate_zlib(idat.d, idat.n, &raw) != 0) {
            g_inflate_limit = previous_limit;
            rc = die_env("%s has an invalid PNG IDAT zlib stream", path); goto done;
        }
        g_inflate_limit = previous_limit;
    }
    if (raw.n != expected || !png_validate_scanline_filters(ihdr, raw.d, raw.n)) {
        rc = die_env("%s does not contain the IHDR-declared PNG scanlines", path); goto done;
    }

    zlib_compress(raw.d, raw.n, &compressed);
    {
        size_t previous_limit = g_inflate_limit;
        g_inflate_limit = expected;
        if (inflate_zlib(compressed.d, compressed.n, &verify) != 0) {
            g_inflate_limit = previous_limit;
            rc = die_internal("recompressed PNG stream failed zlib verification: %s", path);
            goto done;
        }
        g_inflate_limit = previous_limit;
    }
    if (verify.n != raw.n || memcmp(verify.d, raw.d, raw.n) != 0) {
        rc = die_internal("recompressed PNG stream changed scanline bytes: %s", path); goto done;
    }

    /* Preserve all non-IDAT chunks and replace original IDAT chunks with one. */
    bb_write(&encoded, PNG_SIG, PNG_SIG_SIZE);
    off = PNG_SIG_SIZE;
    {
        int emitted_idat = 0;
        while (off + 12u <= source.n) {
            uint32_t len = rd_be32(source.d + off);
            const uint8_t *type = source.d + off + 4;
            if (memcmp(type, "IDAT", 4) == 0) {
                if (!emitted_idat) {
                    if (compressed.n > UINT32_MAX) {
                        rc = die_env("%s optimized IDAT exceeds the PNG chunk limit", path); goto done;
                    }
                    png_append_chunk(&encoded, "IDAT", compressed.d, compressed.n);
                    emitted_idat = 1;
                }
            } else {
                bb_write(&encoded, source.d + off, (size_t)len + 12u);
            }
            off += (size_t)len + 12u;
        }
    }
    optimized = encoded.n < source.n;
    chosen = optimized ? encoded.d : source.d;
    chosen_size = optimized ? encoded.n : source.n;
    if (write_output && output_path != NULL &&
        (strcmp(path, output_path) != 0 || optimized)) {
        if (write_file(output_path, chosen, chosen_size) != 0) {
            rc = die_env("cannot atomically write optimized PNG %s", output_path); goto done;
        }
    }
    if (optimized) {
        report_line("optimized PNG: %s (%lu -> %lu bytes; scanlines and metadata exact)",
                    path, (unsigned long)source.n, (unsigned long)encoded.n);
    } else {
        report_line("kept PNG: %s (%lu bytes; recompressed candidate not smaller)",
                    path, (unsigned long)source.n);
    }
done:
    bb_free(&source); bb_free(&idat); bb_free(&raw); bb_free(&compressed);
    bb_free(&encoded); bb_free(&verify);
    return rc;
}

/* Internal legacy name retained for the catalog-panel optimizer self-test. */
static int optimize_catalog_png(const char *path)
{
    return optimize_png_file(path, path, 1);
}

/* ------------------------------------------------------------------ */
/* self-test helpers (temp-dir based, fully deterministic)             */
/* ------------------------------------------------------------------ */

static int ts_pass = 0, ts_fail = 0;

static void ts_check(int cond, const char *name)
{
    if (cond) {
        ts_pass++;
        printf("ok %s\n", name);
    } else {
        ts_fail++;
        printf("FAIL %s\n", name);
    }
}

static void make_temp_dir(char *out, size_t cap)
{
    const char *t = getenv("TMPDIR");
    if (!t || !*t) t = getenv("TEMP");
    if (!t || !*t) t = getenv("TMP");
    if (!t || !*t) t = "/tmp";
    for (int i = 0; i < 256; i++) {
        snprintf(out, cap, "%s/efx_texresize_selftest_%d_%d", t, (int)EFX_GETPID(), i);
        if (EFX_MKDIR(out) == 0) return;
    }
    exit(die_env("cannot create temp dir for self-test"));
}

static void rmtree(const char *path)
{
#if defined(_WIN32)
    char pattern[MAX_PATH_BUF];
    snprintf(pattern, sizeof(pattern), "%s\\*", path);
    WIN32_FIND_DATAA fd;
    HANDLE h = FindFirstFileA(pattern, &fd);
    if (h == INVALID_HANDLE_VALUE) return;
    do {
        const char *nm = fd.cFileName;
        if (!strcmp(nm, ".") || !strcmp(nm, "..")) continue;
        char full[MAX_PATH_BUF];
        snprintf(full, sizeof(full), "%s/%s", path, nm);
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            rmtree(full);
            _rmdir(full);
        } else {
            remove(full);
        }
    } while (FindNextFileA(h, &fd));
    FindClose(h);
    _rmdir(path);
#else
    (void)0;
    DIR *dp = opendir(path);
    if (!dp) return;
    struct dirent *e;
    while ((e = readdir(dp)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char full[MAX_PATH_BUF];
        snprintf(full, sizeof(full), "%s/%s", path, e->d_name);
        struct stat st;
        if (stat(full, &st) == 0 && S_ISDIR(st.st_mode)) {
            rmtree(full);
            rmdir(full);
        } else {
            remove(full);
        }
    }
    closedir(dp);
    rmdir(path);
#endif
}

/* minimal stored-block zlib stream (for hand-built test PNGs) */
static void stored_zlib(const uint8_t *data, size_t n, bytebuf *out)
{
    bb_push(out, 0x78);
    bb_push(out, 0x01);
    size_t off = 0;
    do {
        size_t blk = n - off;
        if (blk > 65535) blk = 65535;
        int bfinal = (off + blk == n) ? 1 : 0;
        bb_push(out, (uint8_t)(bfinal & 1));
        bb_push(out, (uint8_t)(blk & 0xFF));
        bb_push(out, (uint8_t)(blk >> 8));
        bb_push(out, (uint8_t)(~blk & 0xFF));
        bb_push(out, (uint8_t)((~blk >> 8) & 0xFF));
        bb_write(out, data + off, blk);
        off += blk;
    } while (off < n);
    bb_be32(out, adler32_buf(data, n));
}

static void chunk_out(bytebuf *b, const char *type, const uint8_t *data, uint32_t len)
{
    bb_be32(b, len);
    size_t tstart = b->n;
    bb_write(b, type, 4);
    if (len) bb_write(b, data, len);
    bb_be32(b, crc32_buf(b->d + tstart, len + 4));
}

/* Build a PNG from explicit parameters (test-side generator). */
static void test_png(bytebuf *out, int w, int h, int depth, int ctype, int interlace,
                     const uint8_t *raw_idat, size_t raw_len)
{
    bytebuf z;
    bb_init(&z);
    stored_zlib(raw_idat, raw_len, &z);

    uint8_t ihdr[13];
    ihdr[0] = (uint8_t)(w >> 24); ihdr[1] = (uint8_t)(w >> 16);
    ihdr[2] = (uint8_t)(w >> 8);  ihdr[3] = (uint8_t)w;
    ihdr[4] = (uint8_t)(h >> 24); ihdr[5] = (uint8_t)(h >> 16);
    ihdr[6] = (uint8_t)(h >> 8);  ihdr[7] = (uint8_t)h;
    ihdr[8] = (uint8_t)depth;
    ihdr[9] = (uint8_t)ctype;
    ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = (uint8_t)interlace;

    bb_write(out, PNG_SIG, PNG_SIG_SIZE);
    chunk_out(out, "IHDR", ihdr, 13);
    if (z.n) chunk_out(out, "IDAT", z.d, (uint32_t)z.n);
    chunk_out(out, "IEND", NULL, 0);
    bb_free(&z);
}

/* Build a filtered (uncompressed rows) buffer for test_png from 8-bit pixels. */
static void build_raw8(int w, int h, int ch, const uint8_t *px, bytebuf *raw)
{
    size_t rowbytes = (size_t)w * ch;
    for (int y = 0; y < h; y++) {
        bb_push(raw, 0);   /* filter None */
        bb_write(raw, px + (size_t)y * rowbytes, rowbytes);
    }
}

static void build_raw16(int w, int h, int ch, const uint16_t *px, bytebuf *raw)
{
    size_t rowbytes = (size_t)w * ch * 2;
    for (int y = 0; y < h; y++) {
        bb_push(raw, 0);
        for (size_t x = 0; x < rowbytes / 2; x++) {
            uint16_t v = px[(size_t)y * (rowbytes / 2) + x];
            bb_push(raw, (uint8_t)(v >> 8));
            bb_push(raw, (uint8_t)(v & 0xFF));
        }
    }
}

/* Adam7 scatter for the interlaced self-test (8-bit RGB). */
static void build_raw8_adam7(int w, int h, const uint8_t *px, bytebuf *raw)
{
    for (int p = 0; p < 7; p++) {
        int pw = (w - AX[p] + ADX[p] - 1) / ADX[p];
        int ph = (h - AY[p] + ADY[p] - 1) / ADY[p];
        if (pw <= 0 || ph <= 0) continue;
        for (int y = 0; y < ph; y++) {
            bb_push(raw, 0);
            for (int x = 0; x < pw; x++) {
                int dx = AX[p] + x * ADX[p];
                int dy = AY[p] + y * ADY[p];
                const uint8_t *s = px + ((size_t)dy * w + dx) * 3;
                bb_write(raw, s, 3);
            }
        }
    }
}

/* Compare ordered non-IDAT chunks, including original CRC bytes. IDAT chunk
 * boundaries may change, but ancillary and other non-IDAT chunks must not. */
static int png_non_idat_chunks_equal(const uint8_t *a, size_t an, const uint8_t *b, size_t bn)
{
    size_t ao = PNG_SIG_SIZE, bo = PNG_SIG_SIZE;
    if (an < PNG_SIG_SIZE || bn < PNG_SIG_SIZE ||
        memcmp(a, PNG_SIG, PNG_SIG_SIZE) != 0 || memcmp(b, PNG_SIG, PNG_SIG_SIZE) != 0)
        return 0;
    for (;;) {
        while (ao + 12u <= an && memcmp(a + ao + 4, "IDAT", 4) == 0) {
            size_t size = (size_t)rd_be32(a + ao) + 12u;
            if (size > an - ao) return 0;
            ao += size;
        }
        while (bo + 12u <= bn && memcmp(b + bo + 4, "IDAT", 4) == 0) {
            size_t size = (size_t)rd_be32(b + bo) + 12u;
            if (size > bn - bo) return 0;
            bo += size;
        }
        if (ao == an || bo == bn) return ao == an && bo == bn;
        if (ao + 12u > an || bo + 12u > bn) return 0;
        {
            size_t asz = (size_t)rd_be32(a + ao) + 12u;
            size_t bsz = (size_t)rd_be32(b + bo) + 12u;
            if (asz != bsz || asz > an - ao || bsz > bn - bo ||
                memcmp(a + ao, b + bo, asz) != 0)
                return 0;
            ao += asz;
            bo += bsz;
        }
    }
}

static int run_self_test(void)
{
    char tmpdir[MAX_PATH_BUF];
    make_temp_dir(tmpdir, sizeof(tmpdir));

    /* ---- encode/decode round-trips (8-bit, all channel counts) -------- */
    {
        int w = 7, h = 5;
        uint8_t px[7 * 5 * 3];
        for (int i = 0; i < w * h * 3; i++) px[i] = (uint8_t)((i * 37 + 11) & 0xFF);
        img8 im = { w, h, 3, px };
        bytebuf enc; bb_init(&enc);
        png_encode(&im, &enc);
        img16 dec;
        int ok = (png_decode(enc.d, enc.n, &dec) == 0);
        ts_check(ok && dec.w == w && dec.h == h && dec.ch == 3, "png roundtrip rgb8");
        if (ok) {
            int same = 1;
            for (int i = 0; i < w * h * 3; i++)
                if (dec.px[i] != (uint16_t)(px[i] * 257u)) { same = 0; break; }
            ts_check(same, "png roundtrip rgb8 exact");
            free(dec.px);
        }
        // Corrupt the IHDR CRC without changing its probe fields. The decoder
        // must reject this before IDAT inflation and still release every
        // buffer through its shared cleanup path.
        bytebuf damaged; bb_init(&damaged);
        bb_write(&damaged, enc.d, enc.n);
        damaged.d[PNG_SIG_SIZE + 8 + 13] ^= 1u;
        img16 rejected;
        ts_check(png_decode(damaged.d, damaged.n, &rejected) != 0,
                 "png decoder rejects corrupt IHDR CRC through cleanup");
        bb_free(&damaged);
        bb_free(&enc);
    }
    {
        int w = 4, h = 4;
        uint8_t px[4 * 4 * 4];
        for (int i = 0; i < w * h * 4; i++) px[i] = (uint8_t)((i * 53 + 7) & 0xFF);
        img8 im = { w, h, 4, px };
        bytebuf enc; bb_init(&enc);
        png_encode(&im, &enc);
        img16 dec;
        int ok = (png_decode(enc.d, enc.n, &dec) == 0);
        ts_check(ok && dec.ch == 4, "png roundtrip rgba8");
        if (ok) {
            int same = 1;
            for (int i = 0; i < w * h * 4; i++)
                if (dec.px[i] != (uint16_t)(px[i] * 257u)) { same = 0; break; }
            ts_check(same, "png roundtrip rgba8 exact");
            free(dec.px);
        }
        bb_free(&enc);
    }
    {
        int w = 5, h = 3;
        uint8_t px[5 * 3];
        for (int i = 0; i < w * h; i++) px[i] = (uint8_t)((i * 61 + 3) & 0xFF);
        img8 im = { w, h, 1, px };
        bytebuf enc; bb_init(&enc);
        png_encode(&im, &enc);
        img16 dec;
        int ok = (png_decode(enc.d, enc.n, &dec) == 0);
        ts_check(ok && dec.ch == 1, "png roundtrip gray8");
        if (ok) {
            int same = 1;
            for (int i = 0; i < w * h; i++)
                if (dec.px[i] != (uint16_t)(px[i] * 257u)) { same = 0; break; }
            ts_check(same, "png roundtrip gray8 exact");
            free(dec.px);
        }
        bb_free(&enc);
    }

    /* ---- 16-bit decode path (stored-block test PNG) ------------------- */
    {
        int w = 3, h = 2;
        uint16_t px[3 * 2 * 3];
        for (int i = 0; i < w * h * 3; i++) px[i] = (uint16_t)(i * 9973 & 0xFFFF);
        bytebuf raw; bb_init(&raw);
        build_raw16(w, h, 3, px, &raw);
        bytebuf enc; bb_init(&enc);
        test_png(&enc, w, h, 16, 2, 0, raw.d, raw.n);
        img16 dec;
        int ok = (png_decode(enc.d, enc.n, &dec) == 0);
        ts_check(ok && dec.ch == 3, "png decode rgb16");
        if (ok) {
            int same = 1;
            for (int i = 0; i < w * h * 3; i++)
                if (dec.px[i] != px[i]) { same = 0; break; }
            ts_check(same, "png decode rgb16 exact");
            free(dec.px);
        }
        bb_free(&raw); bb_free(&enc);
    }

    /* ---- Adam7 interlaced decode -------------------------------------- */
    {
        int w = 9, h = 9;
        uint8_t px[9 * 9 * 3];
        for (int i = 0; i < w * h * 3; i++) px[i] = (uint8_t)((i * 29 + 5) & 0xFF);
        bytebuf raw; bb_init(&raw);
        build_raw8_adam7(w, h, px, &raw);
        bytebuf enc; bb_init(&enc);
        test_png(&enc, w, h, 8, 2, 1, raw.d, raw.n);
        img16 dec;
        int ok = (png_decode(enc.d, enc.n, &dec) == 0);
        ts_check(ok && dec.w == w && dec.h == h, "png decode adam7");
        if (ok) {
            int same = 1;
            for (int i = 0; i < w * h * 3; i++)
                if (dec.px[i] != (uint16_t)(px[i] * 257u)) { same = 0; break; }
            ts_check(same, "png decode adam7 exact");
            free(dec.px);
        }
        bb_free(&raw); bb_free(&enc);
    }

    /* ---- palette + tRNS decode ---------------------------------------- */
    {
        int w = 4, h = 1;
        uint8_t idx[4] = { 0, 1, 2, 3 };
        bytebuf raw; bb_init(&raw);
        build_raw8(w, h, 1, idx, &raw);
        bytebuf enc; bb_init(&enc);
        test_png(&enc, w, h, 8, 3, 0, raw.d, raw.n);
        /* splice PLTE + tRNS chunks after IHDR */
        uint8_t plte[12] = { 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255 };
        uint8_t trns[4] = { 0, 128, 255, 64 };
        bytebuf with_extra; bb_init(&with_extra);
        bb_write(&with_extra, enc.d, PNG_SIG_SIZE + 12 + 13);   /* sig + IHDR chunk */
        chunk_out(&with_extra, "PLTE", plte, 12);
        chunk_out(&with_extra, "tRNS", trns, 4);
        size_t tail = enc.n - (PNG_SIG_SIZE + 12 + 13);
        bb_write(&with_extra, enc.d + PNG_SIG_SIZE + 12 + 13, tail);
        img16 dec;
        int ok = (png_decode(with_extra.d, with_extra.n, &dec) == 0);
        ts_check(ok && dec.ch == 4, "png decode palette trns");
        if (ok) {
            int a0 = dec.px[3] == 0;
            int a1 = dec.px[7] == (uint16_t)(128u * 257u);
            int a2 = dec.px[11] == 65535;
            int a3 = dec.px[15] == (uint16_t)(64u * 257u);
            ts_check(a0 && a1 && a2 && a3, "png decode palette trns alphas");
            free(dec.px);
        }
        bb_free(&raw); bb_free(&enc); bb_free(&with_extra);
    }

    /* ---- gray + tRNS decode ------------------------------------------- */
    {
        int w = 2, h = 1;
        uint8_t px[2] = { 0, 200 };
        bytebuf raw; bb_init(&raw);
        build_raw8(w, h, 1, px, &raw);
        bytebuf enc; bb_init(&enc);
        test_png(&enc, w, h, 8, 0, 0, raw.d, raw.n);
        uint8_t trns[2] = { 0, 200 };
        bytebuf with_extra; bb_init(&with_extra);
        bb_write(&with_extra, enc.d, PNG_SIG_SIZE + 12 + 13);
        chunk_out(&with_extra, "tRNS", trns, 2);
        size_t tail = enc.n - (PNG_SIG_SIZE + 12 + 13);
        bb_write(&with_extra, enc.d + PNG_SIG_SIZE + 12 + 13, tail);
        img16 dec;
        int ok = (png_decode(with_extra.d, with_extra.n, &dec) == 0);
        ts_check(ok && dec.ch == 2, "png decode gray trns");
        if (ok) {
            /* gray 0 does not match the tRNS key (200): opaque; gray 200 matches: transparent */
            ts_check(dec.px[1] == 65535 && dec.px[3] == 0, "png decode gray trns alphas");
            free(dec.px);
        }
        bb_free(&raw); bb_free(&enc); bb_free(&with_extra);
    }

    /* ---- resize invariants -------------------------------------------- */
    {
        /* constant image -> constant at any scale */
        int w = 33, h = 21;
        uint8_t px[33 * 21];
        memset(px, 200, sizeof(px));
        img16 src = { w, h, 1, NULL };
        src.px = xmalloc(sizeof(uint16_t) * w * h);
        for (int i = 0; i < w * h; i++) src.px[i] = (uint16_t)(200u * 257u);
        img8 dst;
        resize_image(&src, 11, 7, 0.0, &dst);
        int same = 1;
        for (int i = 0; i < 11 * 7; i++) if (dst.px[i] != 200) { same = 0; break; }
        ts_check(same, "resize constant down exact");
        free(dst.px);
        img8 dst2;
        resize_image(&src, 99, 63, 0.0, &dst2);
        same = 1;
        for (int i = 0; i < 99 * 63; i++) if (dst2.px[i] != 200) { same = 0; break; }
        ts_check(same, "resize constant up exact");
        free(dst2.px);
        /* sharpen leaves constants untouched */
        img8 dst3;
        resize_image(&src, 11, 7, 0.8, &dst3);
        same = 1;
        for (int i = 0; i < 11 * 7; i++) if (dst3.px[i] != 200) { same = 0; break; }
        ts_check(same, "resize constant sharpen exact");
        free(dst3.px);
        free(src.px);
    }
    {
        /* impulse centering: phase correctness down and up */
        int w = 9, h = 9;
        uint16_t *px = xcalloc((size_t)w * h, sizeof(uint16_t));
        px[(size_t)4 * w + 4] = 65535;
        img16 src = { w, h, 1, px };
        img8 dst;
        resize_image(&src, 5, 5, 0.0, &dst);
        int maxpos = 0, maxv = -1;
        for (int i = 0; i < 25; i++) if (dst.px[i] > maxv) { maxv = dst.px[i]; maxpos = i; }
        ts_check(maxpos == (2 * 5 + 2) && maxv > 0, "resize impulse center down");
        int sym = dst.px[2 * 5 + 1] == dst.px[2 * 5 + 3] &&
                  dst.px[1 * 5 + 2] == dst.px[3 * 5 + 2] &&
                  dst.px[1 * 5 + 1] == dst.px[3 * 5 + 3];
        ts_check(sym, "resize impulse symmetric down");
        free(dst.px);
        img8 dst2;
        resize_image(&src, 17, 17, 0.0, &dst2);
        maxpos = 0; maxv = -1;
        for (int i = 0; i < 17 * 17; i++) if (dst2.px[i] > maxv) { maxv = dst2.px[i]; maxpos = i; }
        ts_check(maxpos == (8 * 17 + 8) && maxv > 0, "resize impulse center up");
        int sym2 = dst2.px[8 * 17 + 7] == dst2.px[8 * 17 + 9] &&
                   dst2.px[7 * 17 + 8] == dst2.px[9 * 17 + 8];
        ts_check(sym2, "resize impulse symmetric up");
        free(dst2.px);
        free(px);
    }
    {
        /* premultiplied alpha: an RGB=(255,0,0) sprite on transparent
         * background must resize WITHOUT dark halos (zero alpha -> color
         * stays 0 after unpremultiply, never negative/black bleed) */
        int w = 8, h = 2;
        uint16_t *px = xcalloc((size_t)w * h * 4, sizeof(uint16_t));
        for (int x = 4; x < 8; x++) {           /* right half opaque red */
            px[(0 * w + x) * 4 + 0] = 65535;
            px[(0 * w + x) * 4 + 3] = 65535;
            px[(1 * w + x) * 4 + 0] = 65535;
            px[(1 * w + x) * 4 + 3] = 65535;
        }
        img16 src = { w, h, 4, px };
        img8 dst;
        resize_image(&src, 16, 4, 0.0, &dst);
        /* transparent side: green/blue channels must be 0 (no red bleed
         * into empty channels) and no channel may exceed the red channel
         * where alpha is zero (color forced to 0) */
        int clean = 1;
        for (int i = 0; i < 16 * 4; i++) {
            int a = dst.px[i * 4 + 3];
            int r = dst.px[i * 4 + 0], g = dst.px[i * 4 + 1], b = dst.px[i * 4 + 2];
            if (a == 0 && (g != 0 || b != 0 || r != 0)) clean = 0;
            if (g > r || b > r) clean = 0;
        }
        ts_check(clean, "resize premultiplied no halo");
        free(dst.px);
        free(px);
    }

    /* ---- deflate/inflate round-trip on deterministic pseudo-random data */
    {
        uint8_t *data = xmalloc(5000);
        uint32_t lcg = 0x12345678u;
        for (int i = 0; i < 5000; i++) {
            lcg = lcg * 1664525u + 1013904223u;
            data[i] = (uint8_t)(lcg >> 24);
        }
        /* add a compressible region with long repeats (match coverage) */
        for (int i = 1000; i < 3000; i++) data[i] = (uint8_t)(i % 7);
        bytebuf z; bb_init(&z);
        zlib_compress(data, 5000, &z);
        bytebuf out; bb_init(&out);
        int ok = (inflate_zlib(z.d, z.n, &out) == 0);
        ts_check(ok && out.n == 5000, "deflate roundtrip size");
        if (ok) {
            int same = memcmp(out.d, data, 5000) == 0;
            ts_check(same, "deflate roundtrip bytes");
        }
        bb_free(&z); bb_free(&out);
        free(data);
    }

    /* ---- verify logic on files ---------------------------------------- */
    {
        char p_good[MAX_PATH_BUF], p_good_out[MAX_PATH_BUF], p_bad[MAX_PATH_BUF], p_corrupt[MAX_PATH_BUF];
        snprintf(p_good, sizeof(p_good), "%s/good.png", tmpdir);
        snprintf(p_good_out, sizeof(p_good_out), "%s/good-copy.png", tmpdir);
        snprintf(p_bad, sizeof(p_bad), "%s/bad.png", tmpdir);
        snprintf(p_corrupt, sizeof(p_corrupt), "%s/corrupt.png", tmpdir);

        uint8_t px[4 * 4 * 3];
        memset(px, 90, sizeof(px));
        bytebuf raw; bb_init(&raw);
        build_raw8(4, 4, 3, px, &raw);
        bytebuf enc; bb_init(&enc);
        test_png(&enc, 4, 4, 8, 2, 0, raw.d, raw.n);
        FILE *f = fopen(p_good, "wb");
        fwrite(enc.d, 1, enc.n, f); fclose(f);
        /* wrong-dims file */
        bytebuf enc2; bb_init(&enc2);
        uint8_t px2[5 * 3 * 3];
        memset(px2, 60, sizeof(px2));
        bytebuf raw2; bb_init(&raw2);
        build_raw8(5, 3, 3, px2, &raw2);
        test_png(&enc2, 5, 3, 8, 2, 0, raw2.d, raw2.n);
        f = fopen(p_bad, "wb");
        fwrite(enc2.d, 1, enc2.n, f); fclose(f);
        /* corrupt file */
        f = fopen(p_corrupt, "wb");
        fwrite("this is not a png at all, just bytes", 1, 36, f); fclose(f);

        int viol = 0;
        verify_file(p_good, 4, 4, &viol);
        ts_check(viol == 0, "verify accepts standard file");
        viol = 0;
        verify_file(p_bad, 4, 4, &viol);
        ts_check(viol == 1, "verify flags non-standard dims");
        viol = 0;
        verify_file(p_corrupt, 4, 4, &viol);
        ts_check(viol == 1, "verify flags corrupt file");

        /* --out remains a copy operation for already-standard-size images:
         * optimize the destination without changing any source byte. */
        {
            int copy_resized = 0, copy_already = 0;
            bytebuf source_copy, output_copy;
            bb_init(&source_copy); bb_init(&output_copy);
            process_file(p_good, p_good_out, 4, 4, 0.0, &copy_resized, &copy_already);
            read_file(p_good, &source_copy);
            read_file(p_good_out, &output_copy);
            ts_check(copy_resized == 0 && copy_already == 1 &&
                     source_copy.n == enc.n && memcmp(source_copy.d, enc.d, enc.n) == 0,
                     "standard-size --out preserves the source PNG byte-for-byte");
            ts_check(output_copy.n > 0 && output_copy.n < enc.n,
                     "standard-size --out writes an optimized PNG copy");
            bb_free(&source_copy); bb_free(&output_copy);
        }

        /* In-place identity path: skip resampling but optimize when smaller. */
        {
            int resized = 0, already = 0;
            process_file(p_good, p_good, 4, 4, 0.0, &resized, &already);
            ts_check(resized == 0 && already == 1, "process_file skips resampling but optimizes standard dims");
        }

        bb_free(&raw); bb_free(&enc); bb_free(&raw2); bb_free(&enc2);
    }

    /* ---- catalog RGBA8 panel optimizer: lossless and strictly smaller ---- */
    {
        char p_opt[MAX_PATH_BUF];
        const int w = 96, h = 64;
        uint8_t *px = (uint8_t *)xmalloc((size_t)w * h * 4);
        bytebuf raw, png, reread;
        size_t before = 0, after = 0;
        FILE *f;
        snprintf(p_opt, sizeof(p_opt), "%s/catalog-panel.png", tmpdir);
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
            size_t at = ((size_t)y * w + x) * 4;
            uint8_t v = (uint8_t)((x / 8 + y / 8) & 7);
            px[at] = (uint8_t)(v * 24); px[at + 1] = (uint8_t)(v * 12);
            px[at + 2] = (uint8_t)(v * 4); px[at + 3] = 255;
        }
        bb_init(&raw); bb_init(&png); bb_init(&reread);
        build_raw8(w, h, 4, px, &raw);
        test_png(&png, w, h, 8, 6, 0, raw.d, raw.n);
        before = png.n;
        f = fopen(p_opt, "wb");
        if (f) { (void)fwrite(png.d, 1, png.n, f); fclose(f); }
        free(px); bb_free(&raw); bb_free(&png);
        if (f && optimize_catalog_png(p_opt) == 0 && read_file(p_opt, &reread) == 0)
            after = reread.n;
        ts_check(after > 0 && after < before, "catalog panel optimizer losslessly reduces stored PNG");
        bb_free(&reread);
    }

    /* ---- general PNG optimizer: ancillary metadata and exact pixels ---- */
    {
        const int w = 128, h = 64;
        uint8_t *pixels = (uint8_t *)xmalloc((size_t)w * h * 4);
        uint8_t gamma[4] = {0, 0, 0xB1, 0x8F}; /* 45455 / 100000 */
        const uint8_t text_chunk[] = {'T','i','t','l','e',0,'P','r','e','s','e','r','v','e',' ','m','e'};
        bytebuf raw, base, decorated, optimized, stable_before, stable_after, corrupt;
        img16 source_decoded, optimized_decoded;
        char p_meta[MAX_PATH_BUF], p_bad[MAX_PATH_BUF];
        size_t ihdr_end;
        int decode_a, decode_b, exact = 0;
        snprintf(p_meta, sizeof(p_meta), "%s/metadata.png", tmpdir);
        snprintf(p_bad, sizeof(p_bad), "%s/corrupt-idat.png", tmpdir);
        for (size_t i = 0; i < (size_t)w * h * 4; i++)
            pixels[i] = (uint8_t)((i / 64u) & 0x0Fu);
        bb_init(&raw); bb_init(&base); bb_init(&decorated); bb_init(&optimized);
        bb_init(&stable_before); bb_init(&stable_after); bb_init(&corrupt);
        build_raw8(w, h, 4, pixels, &raw);
        test_png(&base, w, h, 8, 6, 0, raw.d, raw.n);
        ihdr_end = PNG_SIG_SIZE + 12u + 13u;
        bb_write(&decorated, base.d, ihdr_end);
        png_append_chunk(&decorated, "gAMA", gamma, sizeof(gamma));
        png_append_chunk(&decorated, "tEXt", text_chunk, sizeof(text_chunk));
        bb_write(&decorated, base.d + ihdr_end, base.n - ihdr_end);
        ts_check(write_file(p_meta, decorated.d, decorated.n) == 0,
                 "metadata PNG fixture written");
        ts_check(optimize_png_file(p_meta, p_meta, 1) == 0,
                 "generic optimizer accepts metadata-bearing PNG");
        ts_check(read_file(p_meta, &optimized) == 0 && optimized.n < decorated.n,
                 "generic optimizer reduces a stored IDAT stream");
        ts_check(png_non_idat_chunks_equal(decorated.d, decorated.n, optimized.d, optimized.n),
                 "generic optimizer preserves all non-IDAT chunks byte-for-byte");
        memset(&source_decoded, 0, sizeof(source_decoded));
        memset(&optimized_decoded, 0, sizeof(optimized_decoded));
        decode_a = png_decode(decorated.d, decorated.n, &source_decoded);
        decode_b = png_decode(optimized.d, optimized.n, &optimized_decoded);
        if (decode_a == 0 && decode_b == 0 &&
            source_decoded.w == optimized_decoded.w &&
            source_decoded.h == optimized_decoded.h &&
            source_decoded.ch == optimized_decoded.ch) {
            size_t samples = (size_t)w * h * 4;
            exact = memcmp(source_decoded.px, optimized_decoded.px,
                           samples * sizeof(uint16_t)) == 0;
        }
        ts_check(exact, "generic optimizer preserves decoded pixel samples exactly");
        free(source_decoded.px); free(optimized_decoded.px);

        bb_write(&stable_before, optimized.d, optimized.n);
        ts_check(optimize_png_file(p_meta, p_meta, 1) == 0,
                 "second PNG optimization succeeds");
        ts_check(read_file(p_meta, &stable_after) == 0 &&
                 stable_after.n == stable_before.n &&
                 memcmp(stable_after.d, stable_before.d, stable_before.n) == 0,
                 "PNG optimizer is byte-idempotent");
        ts_check(optimize_png_file(p_meta, NULL, 0) == 0,
                 "read-only single-file validation succeeds");

        bb_write(&corrupt, optimized.d, optimized.n);
        for (size_t off = PNG_SIG_SIZE; off + 12u <= corrupt.n; ) {
            uint32_t len = rd_be32(corrupt.d + off);
            if (memcmp(corrupt.d + off + 4, "IDAT", 4) == 0) {
                corrupt.d[off + 8u + len] ^= 1u; /* flip one IDAT CRC byte */
                break;
            }
            off += (size_t)len + 12u;
        }
        ts_check(write_file(p_bad, corrupt.d, corrupt.n) == 0,
                 "corrupt IDAT CRC fixture written");
        ts_check(optimize_png_file(p_bad, NULL, 0) != 0,
                 "optimizer rejects corrupt PNG chunk CRC");
        bb_free(&raw); bb_free(&base); bb_free(&decorated); bb_free(&optimized);
        bb_free(&stable_before); bb_free(&stable_after); bb_free(&corrupt);
        free(pixels);
    }

    printf(TOOL_NAME " self-test: %d/%d passed\n", ts_pass, ts_pass + ts_fail);
    rmtree(tmpdir);
    return ts_fail ? 1 : 0;
}

/* ------------------------------------------------------------------ */
/* main                                                                */
/* ------------------------------------------------------------------ */

static int parse_dim(const char *s, const char *flag)
{
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (!end || *end || v < 1 || v > PNG_MAX_DIM) {
        char msg[128];
        snprintf(msg, sizeof(msg), "invalid value for --%s (expected 1..%d)",
                 flag, PNG_MAX_DIM);
        exit(die_usage(msg));
    }
    return (int)v;
}

int main(int argc, char **argv)
{
    char root[MAX_PATH_BUF];
    char dir[MAX_PATH_BUF] = DEFAULT_DIR;
    char outdir[MAX_PATH_BUF] = "";
    char output_file[MAX_PATH_BUF] = "";
    int std_w = DEFAULT_STD_W, std_h = DEFAULT_STD_H;
    int do_verify = 0, do_selftest = 0, do_version = 0, do_validate_pngs = 0;
    char optimize_path[MAX_PATH_BUF] = "";
    double sharpen = 0.0;

    default_root(root, sizeof(root));
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--root") == 0 && i + 1 < argc) {
            snprintf(root, sizeof(root), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--dir") == 0 && i + 1 < argc) {
            snprintf(dir, sizeof(dir), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--out") == 0 && i + 1 < argc) {
            snprintf(outdir, sizeof(outdir), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--output-file") == 0 && i + 1 < argc) {
            snprintf(output_file, sizeof(output_file), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) {
            std_w = parse_dim(argv[++i], "width");
        } else if (strcmp(argv[i], "--height") == 0 && i + 1 < argc) {
            std_h = parse_dim(argv[++i], "height");
        } else if (strcmp(argv[i], "--verify") == 0) {
            do_verify = 1;
        } else if (strcmp(argv[i], "--optimize-file") == 0 && i + 1 < argc) {
            snprintf(optimize_path, sizeof(optimize_path), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--validate-png") == 0 && i + 1 < argc) {
            snprintf(optimize_path, sizeof(optimize_path), "%s", argv[++i]);
            do_validate_pngs = 1;
        } else if (strcmp(argv[i], "--validate-pngs") == 0) {
            do_validate_pngs = 1;
        } else if (strcmp(argv[i], "--sharpen") == 0 && i + 1 < argc) {
            char *end = NULL;
            sharpen = strtod(argv[++i], &end);
            if (!end || *end || sharpen < 0.0 || sharpen > 1.5)
                return die_usage("invalid value for --sharpen (expected 0.0..1.5)");
        } else if (strcmp(argv[i], "--self-test") == 0) {
            do_selftest = 1;
        } else if (strcmp(argv[i], "--version") == 0) {
            do_version = 1;
        } else if (strcmp(argv[i], "--quiet") == 0) {
            g_quiet = 1;
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            printf(
                "usage: " TOOL_NAME " [--root <dir>] [--dir <root-relative dir>]\n"
                "                      [--width <W>] [--height <H>] [--out <root-relative dir>]\n"
                "                      [--verify] [--validate-png <PNG>] [--validate-pngs]\n"
                "                      [--optimize-file <PNG> [--output-file <PNG>]] [--sharpen <0.0..1.5>] [--self-test]\n"
                "                      [--quiet] [--version] [-h | --help]\n"
                "\n"
                "--optimize-file recompresses PNG IDAT losslessly; non-IDAT chunks stay byte-identical.\n"
                "--output-file writes a separate copy for --optimize-file; --out remains a batch output directory; --validate-png(s) validates without mutation.\n"
                "\n"
                "Standardize texture PNGs (default: Textures/EchelonFX/LensDirt) to the\n"
                "EchelonFX lens-dirt standard 1920x1080 with a detail-preserving Lanczos3\n"
                "resampler (premultiplied alpha). Files already at the standard resolution\n"
                "are losslessly optimized without resampling; output changes only when smaller.\n"
                "After resizing run efx_catalog to refresh the\n"
                "dirt catalog, then reload the effects.\n"
                "\n"
                "Exit codes: 0 pass, 1 findings, 2 usage error, 3 environment error,\n"
                "4 internal error.\n");
            return 0;
        } else {
            return die_usage("unknown or incomplete argument");
        }
    }

    if (do_version) {
        printf(TOOL_NAME " %d\n", TOOL_VERSION);
        return 0;
    }
    if (do_selftest) return run_self_test();

    if (!dir_exists(root))
        return die_env("codebase root does not exist: %s (pass --root)", root);
    /* Location independence: switch into the root and use relative paths
     * only (identical contract to efx_catalog). */
    if (EFX_CHDIR(root) == 0)
        snprintf(root, sizeof(root), "%s", ".");
    if (optimize_path[0]) {
        if (do_validate_pngs) {
            if (output_file[0] || outdir[0])
                return die_usage("PNG validation cannot be combined with --out or --output-file");
            return optimize_png_file(optimize_path, NULL, 0);
        }
        /* --output-file is the explicit single-file destination. Retain the
         * legacy --out destination form for existing automation; in batch
         * mode --out continues to mean a directory. */
        return optimize_png_file(optimize_path,
                                 output_file[0] ? output_file : (outdir[0] ? outdir : optimize_path), 1);
    }
    if (output_file[0]) return die_usage("--output-file requires --optimize-file");

    char dirpath[MAX_PATH_BUF];
    if (snprintf(dirpath, sizeof(dirpath), "%s", dir) >= (int)sizeof(dirpath))
        return die_env("dir path too long");
    if (!dir_exists(dirpath))
        return die_env("texture dir does not exist: %s", dir);

    if (outdir[0]) mkdir_p(outdir);

    name_entry *files = NULL;
    int nfiles = 0;
    if (scan_dir_png(dirpath, &files, &nfiles) != 0)
        return die_env("cannot scan dir %s", dirpath);

    int resized = 0, already = 0, violations = 0, validated = 0, rc = 0;
    if (do_validate_pngs && do_verify)
        return die_usage("--validate-pngs cannot be combined with --verify");
    for (int i = 0; i < nfiles; i++) {
        char path[MAX_PATH_BUF], opath[MAX_PATH_BUF];
        snprintf(path, sizeof(path), "%s/%s", dirpath, files[i].name);
        if (outdir[0])
            snprintf(opath, sizeof(opath), "%s/%s", outdir, files[i].name);
        else
            snprintf(opath, sizeof(opath), "%s", path);
        if (do_validate_pngs) {
            if (optimize_png_file(path, NULL, 0) != 0) { rc = 3; break; }
            validated++;
        } else if (do_verify) {
            if (verify_file(path, std_w, std_h, &violations) != 0) { rc = 3; break; }
        } else {
            if (process_file(path, opath, std_w, std_h, sharpen, &resized, &already) != 0) {
                rc = 3;
                break;
            }
        }
    }
    free(files);

    if (rc != 0) return rc;
    if (do_validate_pngs) {
        info("%s: %d PNG(s) fully validated for lossless optimization", TOOL_NAME, validated);
        return 0;
    }
    if (do_verify) {
        info("%s: %d scanned, %d violation(s) against %dx%d", TOOL_NAME,
             nfiles, violations, std_w, std_h);
        return violations ? 1 : 0;
    }
    info("%s: %d scanned, %d resized, %d already %dx%d -> run efx_catalog, then reload",
         TOOL_NAME, nfiles, resized, already, std_w, std_h);
    return 0;
}
