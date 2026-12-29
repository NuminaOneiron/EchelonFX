/*
 * ============================================================================
 * efx_catalog.c — EchelonFX standalone lens-dirt / LUT catalog generator
 * ============================================================================
 *
 * ReShade FX cannot enumerate files at runtime, so the "Dirt Texture"
 * selectors (EchelonFX_AdaptiveLens.fx; migrated from the former
 * EchelonFX_BloomDiffusion.fx Lens Dirt & Flare stage) and the "LUT
 * selection" combo (EchelonFX_ColorTone.fx) are materialized at build time. This tool performs
 * that materialization WITHOUT any dependency on Python, the harness runtime,
 * or any third-party library: a single C99 source file that compiles with any
 * C compiler (gcc / clang / tcc / MinGW / MSVC) against the C runtime only.
 *
 * Location: the tool source lives ONLY in the maintenance harness
 * (Harness/tools/native/efx_catalog/). A prebuilt portable Windows build of
 * it ships with the shader pack (Shaders/EchelonFX/Tools/efx_catalog.exe) so
 * end users can regenerate the catalogs without the harness. Its outputs are
 * the portable artifacts that ship with the shader pack:
 * EchelonFX_DirtCatalog.fxh and EchelonFX_LUTCatalog.fxh in
 * Shaders/EchelonFX/Catalogs/ plus the RGBA8 slice-grid panels emitted
 * alongside their .cube sources in Textures/EchelonFX/LUTs/ - runtime
 * content the shaders sample (ReShade FX samplers reference image files;
 * since ReShade 5.9 the runtime can additionally parse .cube sources
 * directly into RGBA32F texture3D data, which the LUT catalog exposes as an
 * opt-in secondary path - the panels stay the default storage for their
 * universal bilinear filtering and 8-bit footprint).
 *
 * What it does
 *   Runtime assets are the canonical loose files under Textures/EchelonFX and
 *   are included directly in Harness backups. Mutating runs invoke the
 *   companion efx_texresize executable to standardize every lens-dirt texture
 *   to the 1920x1080 catalog standard BEFORE generation: the catalog hashes
 *      the files and bakes their IHDR dimensions into the emitted
 *      textures, so resizing must precede generation. --check verifies the
 *      resolution standard internally (non-mutating) and reports the
 *      catalog stale when any dirt PNG deviates, so the freshness gate's
 *      re-run performs the resize. The formats inside Textures/EchelonFX/
 *      LUTs are differentiated: .cube files are source LUTs and generate
 *      matching panels; unpaired PNGs are accepted as LUTs only when their
 *      dimensions match a supported slice-grid atlas (sizes 2..65). Other
 *      PNGs are retained and reported without entering the selector.
 *   1. Preflights the original required dirt PNGs and all .cube sources before
 *      any resizing; then enumerates direct-child dirt PNGs, LUT .cube sources
 *      and LUT PNG atlases in case-insensitive deterministic filename order.
 *   2. Reads each dirt PNG's IHDR (first 33 bytes — no image decode) for the
 *      true dimensions; hashes every source for provenance.
 *   3. Parses each .cube (strict validation identical to the former Python
 *      generator: TITLE / LUT_3D_SIZE 2..65 / DOMAIN_MIN/MAX / N^3 RGB rows
 *      in [0,1], quantized as int(v * 255 + 0.5)) and emits one RGBA8 PNG per
 *      LUT into Textures/EchelonFX/LUTs/ (beside its .cube source) with a
 *      stored-deflate encoder (PNG filter 0 — byte-exact and deterministic).
 *   4. Detects LUT quality tiers: a custom cube named <Family>_<size>.cube
 *      (size 2..65 matching the cube's LUT_3D_SIZE) joins every other file
 *      with the same <Family> stem into ONE profile whose tiers are the
 *      detected cube sizes (e.g. Sunset_17/33/65.cube -> one 'Sunset'
 *      profile with a 17/33/65 ladder, exactly like the built-ins; a
 *      suffixless cube stays a single-tier profile). A tier suffix that
 *      contradicts the cube content is a hard error, and so is a family that
 *      maps two files onto the same tier.
 *   5. Emits Shaders/EchelonFX/Catalogs/EchelonFX_DirtCatalog.fxh and
 *      Shaders/EchelonFX/Catalogs/EchelonFX_LUTCatalog.fxh: per-file texture and
 *      sampler declarations, the NUL-separated ui_items strings for both
 *      combos, per-profile tier metadata (EFX_CATALOG_LUT_PROFILE_<n>_TIERS /
 *      _TIER_COUNT plus the EFX_CATALOG_LUT_TIER_INFO summary), the tier-aware
 *      sampling dispatch helpers and the SHA-256 provenance comments that the
 *      contract validator verifies.
 *   6. Emits the opt-in direct .cube sampling block into the LUT catalog:
 *      gated by EFX_LUT_DIRECT_CUBE (defined by EchelonFX_ColorTone.fx before
 *      the include) and !EFX_API_D3D9, it declares one RGBA32F texture3D per
 *      cube tier (source = the .cube itself), point/linear sampler3D pairs and
 *      an EFX_Catalog_LUTSampleDirect dispatch mirroring the atlas ladder, plus
 *      the EFX_CATALOG_LUT_DIRECT_AVAILABLE availability macro the consumer's
 *      conditional 'LUT Source' selector keys on.
 *   7. Housekeeping: migrates the former LUTs/generated/ layout and preserves
 *      unrecognized user PNGs. Source files remain the canonical runtime data.
 *
 * Tier-aware dispatch
 *   EFX_Catalog_LUTSample maps the shader's quality ladder 0-3 onto each
 *   profile's DETECTED tiers: quality 0 samples the smallest tier with point
 *   filtering, quality 1 trilinearly samples it, qualities 2/3 step up to the
 *   next detected tiers, and any out-of-range quality falls back to the
 *   largest tier. A profile with fewer tiers than the ladder clamps to its
 *   best available cube at every step, so a single-size custom LUT renders
 *   correctly at every quality level, and the built-ins (which always ship
 *   17/33/65) keep their historical 17-point / 17-linear / 33 / 65 mapping.
 *
 * Stable-prefix contract (preset-index stability)
 *   Shipped standard entries hold FIXED combo indices: dirt 0-3 are the four
 *   professional overlays, LUT profiles 1-3 are the three built-in looks
 *   (0 = Off). User-added profiles append AFTER the stable prefix in
 *   case-insensitive family order (tiered families group before the sort, so
 *   <Family>_<size>.cube sets occupy one position; tiers inside a family sort
 *   ascending by size) — adding or removing supplementary files therefore
 *   never shifts a preset's stored index for a shipped entry.
 *
 * Tool version history
 *   20 - Merge CUBE and PNG atlas tiers by case-insensitive family and
 *        detected size; reject duplicate family/size pairs across formats
 *        before the dirt-resize pass, while retaining generated-panel pairing.
 *   17 - Match the standard EchelonFX shader-header template, atomically
 *        replace generated catalogs, enlarge supported asset catalogs, and
 *        reject directory scans that would otherwise silently truncate.
 *   13 - Preflights all required dirt/cube inputs before resizing; hashes the
 *        contents of dirt PNG, LUT cube and LUT PNG inputs in watch mode;
 *        exposes --help/--version. File hashing is streamed.
 *   15 - Keep the pre-generation watch fingerprint as the processed watermark.
 *        Inputs changed during a regeneration are now observed on the next
 *        poll instead of being absorbed into the post-run baseline.
 *   14 - Makes --check fully read-only: cube-derived PNG panels are generated
 *        and optimized inside the check scratch directory, and the check
 *        verifies the live panel bytes against their deterministic output
 *        hashes. A missing or modified generated atlas is now stale rather
 *        than silently passing because only the header matched.
 *   13 - Validates required source assets before resize and hashes full file
 *        contents in watch mode (including PNG-only LUT atlases).
 *   12 - Removes the external PAK/restorer workflow. Catalog operations use
 *        the loose Textures/EchelonFX tree directly and report missing asset
 *        directories instead of attempting an implicit recovery. PNG-only
 *        LUT and direct-cube fallback behavior is unchanged.
 *   11 - Previously added the now-retired EFXPAK asset snapshot and restore
 *        companion, alongside PNG-only LUT atlas discovery.
 *   10 - Earlier native PNG panel optimization integration.
 *    9 - Mutating runs now call the companion efx_texresize executable to
 *       standardize every lens-dirt texture to 1920x1080 BEFORE generation
 *       (sibling lookup beside this tool, EFX_TEXRESIZE_TOOL override, or
 *       the shipped Shaders/EchelonFX/Tools copy on Windows; a missing or
 *       failing companion is a hard environment error, never a silent
 *       skip). --check additionally verifies the resolution standard
 *       internally (non-mutating IHDR probe) and reports stale when any
 *       dirt PNG deviates, so the harness freshness gate's re-run performs
 *       the resize. --watch standardizes on every detected change. The
 *       .cube/.png differentiation inside Textures/EchelonFX/LUTs is the
 *       authoritative layout: .cube = cataloged sources (the EFX_LUT_
 *       DIRECT_CUBE=1 storage), <stem>.png = generated atlas panels (the
 *       default EFX_LUT_DIRECT_CUBE=0 storage), anything else = user
 *       content (reported, never cataloged). The former LUTs/generated/
 *       subfolder stays fully retired: v9 never creates it and continues
 *       to remove it when its contents are regenerable. The shipped
 *       Windows executable is refreshed in the same round.
 *   8 - LUT panels emitted beside their .cube sources (Textures/EchelonFX/
 *       LUTs/<name>.png); the former LUTs/generated/ subfolder is deprecated
 *       and auto-migrated (removed when its contents are fully regenerable).
 *       Orphan panels in the shared folder are reported, never deleted. New
 *       opt-in direct .cube sampling block in the LUT catalog (EFX_LUT_
 *       DIRECT_CUBE + !EFX_API_D3D9 gate, RGBA32F texture3D per tier,
 *       EFX_Catalog_LUTSampleDirect dispatch, EFX_CATALOG_LUT_DIRECT_
 *       AVAILABLE macro). The shipped Windows executable is refreshed with
 *       the next Windows toolchain build; a v7 binary keeps working (it
 *       regenerates the legacy layout, which the next v8 run migrates).
 *   7 - generated-catalog header comments re-attributed to their real
 *       consumers: the dirt catalog names EchelonFX_AdaptiveLens.fx (the
 *       Lens Dirt & Flare stage migrated there in an earlier round) and the
 *       LUT catalog names EchelonFX_ColorTone.fx (the HDRColor split). The
 *       former BloomDiffusion/HDRColor attributions were stale since that
 *       split and every regeneration re-overwrote the manual corrections -
 *       including the v733 backup snapshot. The shipped Windows executable
 *       is refreshed with the next Windows toolchain build.
 *   6 - EFX_Catalog_LUTFetch's nearest-lookup parameter renamed 'point' ->
 *       'nearestSample': 'point' is a reserved word in the HLSL grammar the
 *       in-game D3DCompiler enforces (ReShade's own parser accepts it, then
 *       its codegen emits it verbatim and fxc fails with X3000, cascading
 *       into bogus X3004/X3013 errors further down the generated function).
 *   5 - tier-aware LUT dispatch (per-profile detected tiers, custom families).
 *
 * Usage
 *   efx_catalog [--root <dir>] [--check] [--self-test] [--watch <seconds>]
 *               [--quiet]
 *
 *   --root        Defaults to the codebase root found by walking up from the
 *                 executable's own location; pass it explicitly when in doubt.
 *   (no flags)    Validate required source assets, standardize dirt textures,
 *                 regenerate both catalogs and optimize cube-derived panels.
 *   --check       Verify the outputs are current; exit 1 with a JSON summary
 *                 on stdout when stale (the harness freshness gate re-runs
 *                 without --check to regenerate). Never mutates state.
 *   --self-test   Run the internal oracles against synthetic fixtures.
 *   --watch <s>   Hash source contents (dirt PNG, LUT .cube and LUT PNG) and
 *                 regenerate on any content or filename change.
 *   --quiet       Suppress progress lines (errors still print).
 *
 * Location independence: the tool discovers the codebase root from its own
 * location (or --root). Shaders/EchelonFX and the required loose texture
 * source folders must exist; it then switches its working directory to
 * that root and from then on operates exclusively with root-relative paths - no drive
 * letter or absolute prefix ever enters its path strings. The entire
 * Reshade folder can be moved to any drive or directory (or renamed) and
 * the tool keeps working from its new location with no configuration.
 *
 * Exit codes (Harness/docs/TOOLING-CONVENTIONS.md)
 *   0  success (generated, fresh, self-test passed)
 *   1  stale — only from --check; parseable JSON summary on stdout
 *   2  usage or environment error (missing folders, invalid input, ...)
 * ============================================================================
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdarg.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/types.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <direct.h> /* _chdir */
#define efx_chdir _chdir
/* MSVC does not provide the POSIX S_ISDIR/S_ISREG macros. */
#ifndef S_ISDIR
#define S_ISDIR(mode) (((mode) & _S_IFMT) == _S_IFDIR)
#endif
#ifndef S_ISREG
#define S_ISREG(mode) (((mode) & _S_IFMT) == _S_IFREG)
#endif
#else
#include <dirent.h>
#include <unistd.h>
#include <sys/wait.h>
#define efx_chdir chdir
#endif

#define TOOL_VERSION 20
#define DIRT_STANDARD_W 1920
#define DIRT_STANDARD_H 1080
#define MAX_FILES 512
#define MAX_NAME  512
#define MAX_PATH_BUF 1024
#define DIRT_STANDARD_COUNT 4
#define LUT_STANDARD_COUNT 3
#define MAX_CUBE_SIZE 65
#define MAX_TEXTURE_DIMENSION 4096
#define MAX_DIRT_TEXTURES 64
#define MAX_LUT_TEXTURES 64

#if defined(_MSC_VER) || defined(_WIN32)
#define strtok_r strtok_s
static char *efx_strdup(const char *s)
{
    size_t n = strlen(s) + 1;
    char *p = (char *)malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}
#else
static char *efx_strdup(const char *s)
{
    size_t n = strlen(s) + 1;
    char *p = (char *)malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}
#endif

/* ------------------------------------------------------------------ */
/* Small utilities                                                     */
/* ------------------------------------------------------------------ */

static int g_quiet = 0;

static void info(const char *fmt, ...)
{
    va_list ap;
    if (g_quiet) return;
    va_start(ap, fmt);
    vfprintf(stdout, fmt, ap);
    fputc('\n', stdout);
    va_end(ap);
}
static void warn_line(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}
static int die_usage(const char *msg)
{
    warn_line("efx_catalog: %s", msg);
    warn_line("usage: efx_catalog [--root <dir>] [--check] [--self-test] [--watch <seconds>] [--quiet]");
    return 2;
}
static int die_env(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, "efx_catalog: error: ", ap);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    return 2;
}

static int ascii_casecmp(const char *a, const char *b)
{
    while (*a && *b) {
        unsigned char ca = (unsigned char)*a, cb = (unsigned char)*b;
        if (ca >= 'A' && ca <= 'Z') ca += 32;
        if (cb >= 'A' && cb <= 'Z') cb += 32;
        if (ca != cb) return (int)ca - (int)cb;
        a++; b++;
    }
    return (int)(unsigned char)*a - (int)(unsigned char)*b;
}

/* case-insensitive N-char compare */
static int ascii_casecmp_n(const char *a, const char *b, size_t n)
{
    size_t i;
    for (i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)a[i], cb = (unsigned char)b[i];
        if (ca >= 'A' && ca <= 'Z') ca += 32;
        if (cb >= 'A' && cb <= 'Z') cb += 32;
        if (ca != cb) return (int)ca - (int)cb;
    }
    return 0;
}

/* case-insensitive whole-word prefix match: line starts with word and the
 * next character is a separator or end of line */
static int word_match(const char *line, const char *word)
{
    size_t n = strlen(word);
    char c;
    if (ascii_casecmp_n(line, word, n) != 0) return 0;
    c = line[n];
    return (c == 0 || c == ' ' || c == '\t');
}

/* Portable: the self-test asserts with it on every platform (the Windows
 * scan_dir branch checks FILE_ATTRIBUTE_DIRECTORY instead and does not
 * call it, but the definition must exist everywhere). */
static int file_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}
static int dir_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}
/* 0 = does not exist, 1 = directory, 2 = exists but is not a directory */
static int path_kind(const char *path)
{
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    return S_ISDIR(st.st_mode) ? 1 : 2;
}
/* Human-readable text for the last OS error. Windows: consume immediately
 * after the failing Win32 call (intervening calls clear GetLastError);
 * POSIX: strerror(errno). */
static void os_error_text(char *buf, size_t cap)
{
#if defined(_WIN32)
    DWORD err = GetLastError();
    DWORD n = FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                             NULL, err, MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT),
                             buf, (DWORD)cap, NULL);
    if (n == 0) snprintf(buf, cap, "Win32 error %lu", (unsigned long)err);
    else while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ')) buf[--n] = 0;
#else
    snprintf(buf, cap, "%s", strerror(errno));
#endif
}
/* Create one directory component. 0 = created, 1 = already existed,
 * -1 = failed (reason captured into errbuf before any other OS call). */
static int make_one_dir(const char *path, char *errbuf, size_t cap)
{
#if defined(_WIN32)
    if (CreateDirectoryA(path, NULL)) return 0;
    {
        DWORD err = GetLastError();
        if (err == ERROR_ALREADY_EXISTS) return 1;
        os_error_text(errbuf, cap); /* format the failing call's own error */
    }
    return -1;
#else
    if (mkdir(path, 0755) == 0) return 0;
    if (errno == EEXIST) return 1;
    os_error_text(errbuf, cap); /* format the failing call's own errno */
    return -1;
#endif
}
static void warn_dir_failure(const char *what, const char *reason)
{
    warn_line("efx_catalog: cannot create directory %s: %s", what, reason);
}
/* ensure_dir: create `path` with parents. NEVER attempts to stat or create
 * the non-creatable device prefixes of a path - a bare drive letter ("A:"),
 * a lone root separator ("/" or "\\"), and the two leading components of a
 * UNC path ("\\\\server\\share") - because those can never be created, and
 * stat() on a drive-relative prefix ("A:") fails on some Windows
 * configurations even while the drive is perfectly usable (field report:
 * the tool died with "cannot create generated LUT directory" on a healthy
 * A: drive because the drive-letter prefix check failed). If the device is
 * genuinely absent, the first creatable component fails with the OS's own
 * diagnostic instead. Every failure prints the exact failing component plus
 * the OS reason on stderr before the caller's error message. */
static int ensure_dir(const char *path)
{
    char tmp[MAX_PATH_BUF];
    char oserr[192];
    size_t n, i;
    int unc, unc_skip;
    snprintf(tmp, sizeof(tmp), "%s", path);
    n = strlen(tmp);
    while (n > 1 && (tmp[n - 1] == '/' || tmp[n - 1] == '\\')) tmp[--n] = 0;
    unc = (tmp[0] == '/' && tmp[1] == '/') || (tmp[0] == '\\' && tmp[1] == '\\');
    unc_skip = unc ? 2 : 0; /* \\server and \\server\share are never created */
    for (i = 1; i < n; i++) {
        if (tmp[i] == '/' || tmp[i] == '\\') {
            char c = tmp[i];
            int creatable;
            tmp[i] = 0;
            creatable = (i > 0)
                && !(i == 2 && tmp[1] == ':')   /* bare drive letter "X:" */
                && !(i == 1 && tmp[0] == '/')   /* root separator */
                && !(i == 1 && tmp[0] == '\\');
            if (creatable && unc && unc_skip > 0) { unc_skip--; creatable = 0; }
            if (creatable) {
                int kind = path_kind(tmp);
                if (kind == 2) {
                    warn_dir_failure(tmp, "path exists but is not a directory");
                    return -1;
                }
                if (kind == 0 && make_one_dir(tmp, oserr, sizeof(oserr)) < 0
                    && path_kind(tmp) != 1) {
                    warn_dir_failure(tmp, oserr);
                    return -1;
                }
            }
            tmp[i] = c;
        }
    }
    /* the remaining full path - or a device-only path, which needs nothing */
    if ((n == 2 && tmp[1] == ':') || (n == 1 && (tmp[0] == '/' || tmp[0] == '\\'))
        || (unc && unc_skip > 0))
        return 0;
    {
        int kind = path_kind(tmp);
        if (kind == 2) {
            warn_dir_failure(tmp, "path exists but is not a directory");
            return -1;
        }
        if (kind == 0 && make_one_dir(tmp, oserr, sizeof(oserr)) < 0
            && path_kind(tmp) != 1) {
            warn_dir_failure(tmp, oserr);
            return -1;
        }
    }
    return 0;
}

static int read_whole_file(const char *path, unsigned char **out, long long *out_len)
{
    FILE *f = fopen(path, "rb");
    long len;
    unsigned char *b;
    if (!f) return -1;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
    len = ftell(f);
    if (len < 0) { fclose(f); return -1; }
    rewind(f);
    b = (unsigned char *)malloc((size_t)len + 1);
    if (!b) { fclose(f); return -1; }
    if (len > 0 && fread(b, 1, (size_t)len, f) != (size_t)len) { free(b); fclose(f); return -1; }
    fclose(f);
    b[len] = 0;
    *out = b;
    *out_len = len;
    return 0;
}

static int write_whole_file(const char *path, const unsigned char *data, size_t len);

static int write_whole_file(const char *path, const unsigned char *data, size_t len)
{
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    if (len > 0 && fwrite(data, 1, len, f) != len) { fclose(f); return -1; }
    if (fclose(f) != 0) return -1;
    return 0;
}

/* ------------------------------------------------------------------ */
/* SHA-256 (FIPS 180-4)                                                */
/* ------------------------------------------------------------------ */

typedef struct { uint32_t h[8]; uint64_t bits; unsigned char buf[64]; size_t fill; } sha256_ctx;

static const uint32_t sha256_k[64] = {
0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2 };

static uint32_t ror32(uint32_t x, int r) { return (x >> r) | (x << (32 - r)); }

static void sha256_init(sha256_ctx *c)
{
    c->h[0]=0x6a09e667; c->h[1]=0xbb67ae85; c->h[2]=0x3c6ef372; c->h[3]=0xa54ff53a;
    c->h[4]=0x510e527f; c->h[5]=0x9b05688c; c->h[6]=0x1f83d9ab; c->h[7]=0x5be0cd19;
    c->bits = 0; c->fill = 0;
}
static void sha256_block(sha256_ctx *c, const unsigned char *p)
{
    uint32_t w[64], a, b, cc, d, e, f, g, h;
    int i;
    for (i = 0; i < 16; i++)
        w[i] = ((uint32_t)p[i*4] << 24) | ((uint32_t)p[i*4+1] << 16) | ((uint32_t)p[i*4+2] << 8) | p[i*4+3];
    for (i = 16; i < 64; i++) {
        uint32_t s0 = ror32(w[i-15],7) ^ ror32(w[i-15],18) ^ (w[i-15] >> 3);
        uint32_t s1 = ror32(w[i-2],17) ^ ror32(w[i-2],19) ^ (w[i-2] >> 10);
        w[i] = w[i-16] + s0 + w[i-7] + s1;
    }
    a=c->h[0]; b=c->h[1]; cc=c->h[2]; d=c->h[3]; e=c->h[4]; f=c->h[5]; g=c->h[6]; h=c->h[7];
    for (i = 0; i < 64; i++) {
        uint32_t S1 = ror32(e,6) ^ ror32(e,11) ^ ror32(e,25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + sha256_k[i] + w[i];
        uint32_t S0 = ror32(a,2) ^ ror32(a,13) ^ ror32(a,22);
        uint32_t maj = (a & b) ^ (a & cc) ^ (b & cc);
        uint32_t t2 = S0 + maj;
        h=g; g=f; f=e; e=d+t1; d=cc; cc=b; b=a; a=t1+t2;
    }
    c->h[0]+=a; c->h[1]+=b; c->h[2]+=cc; c->h[3]+=d; c->h[4]+=e; c->h[5]+=f; c->h[6]+=g; c->h[7]+=h;
}
static void sha256_update(sha256_ctx *c, const void *data, size_t len)
{
    const unsigned char *p = (const unsigned char *)data;
    c->bits += (uint64_t)len * 8;
    while (len > 0) {
        size_t take = 64 - c->fill;
        if (take > len) take = len;
        memcpy(c->buf + c->fill, p, take);
        c->fill += take; p += take; len -= take;
        if (c->fill == 64) { sha256_block(c, c->buf); c->fill = 0; }
    }
}
static void sha256_final(sha256_ctx *c, unsigned char out[32])
{
    uint64_t bits = c->bits;
    unsigned char pad = 0x80, zero = 0;
    unsigned char lenb[8];
    int i;
    sha256_update(c, &pad, 1);
    while (c->fill != 56) sha256_update(c, &zero, 1);
    for (i = 0; i < 8; i++) lenb[i] = (unsigned char)(bits >> (56 - i * 8));
    sha256_update(c, lenb, 8);
    for (i = 0; i < 8; i++) {
        out[i*4]   = (unsigned char)(c->h[i] >> 24);
        out[i*4+1] = (unsigned char)(c->h[i] >> 16);
        out[i*4+2] = (unsigned char)(c->h[i] >> 8);
        out[i*4+3] = (unsigned char)(c->h[i]);
    }
}
static void sha256_hex_digest(const unsigned char dig[32], char out[65])
{
    int i;
    static const char hex[] = "0123456789abcdef";
    for (i = 0; i < 32; i++) { out[i*2] = hex[dig[i] >> 4]; out[i*2+1] = hex[dig[i] & 15]; }
    out[64] = 0;
}
/* Stream file hashing to keep catalog/watch peak memory independent of the
 * size of a .cube or PNG. The same SHA-256 implementation is used everywhere. */
static int sha256_file(const char *path, char out[65])
{
    FILE *f = fopen(path, "rb");
    unsigned char buffer[65536], dig[32];
    size_t n;
    sha256_ctx c;
    if (!f) return -1;
    sha256_init(&c);
    while ((n = fread(buffer, 1, sizeof(buffer), f)) != 0)
        sha256_update(&c, buffer, n);
    if (ferror(f)) { fclose(f); return -1; }
    if (fclose(f) != 0) return -1;
    sha256_final(&c, dig);
    sha256_hex_digest(dig, out);
    return 0;
}

/* ------------------------------------------------------------------ */
/* Directory enumeration                                               */
/* ------------------------------------------------------------------ */

typedef struct {
    char *names[MAX_FILES];
    int   count;
} file_list;

static void file_list_free(file_list *l)
{
    int i;
    for (i = 0; i < l->count; i++) free(l->names[i]);
    l->count = 0;
}

static int scan_dir(const char *dir, const char *extension, file_list *out)
{
    memset(out, 0, sizeof(*out));
    if (!dir_exists(dir)) return -1;

#if defined(_WIN32)
    {
        char pattern[MAX_PATH_BUF];
        WIN32_FIND_DATAA fd;
        HANDLE h;
        snprintf(pattern, sizeof(pattern), "%s\\*", dir);
        h = FindFirstFileA(pattern, &fd);
        if (h == INVALID_HANDLE_VALUE) return -1;
        do {
            size_t nlen, elen;
            if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
            nlen = strlen(fd.cFileName);
            elen = strlen(extension);
            if (nlen <= elen || ascii_casecmp(fd.cFileName + nlen - elen, extension) != 0) continue;
            if (out->count >= MAX_FILES) {
                file_list_free(out);
                FindClose(h);
                warn_line("efx_catalog: directory %s exceeds the %d-file scan limit", dir, MAX_FILES);
                return -1;
            }
            out->names[out->count] = efx_strdup(fd.cFileName);
            if (!out->names[out->count]) { file_list_free(out); FindClose(h); return -1; }
            out->count++;
        } while (FindNextFileA(h, &fd));
        FindClose(h);
    }
#else
    {
        DIR *d = opendir(dir);
        struct dirent *ent;
        if (!d) return -1;
        while ((ent = readdir(d)) != NULL) {
            size_t nlen = strlen(ent->d_name);
            size_t elen = strlen(extension);
            char full[MAX_PATH_BUF];
            if (nlen <= elen || ascii_casecmp(ent->d_name + nlen - elen, extension) != 0) continue;
            snprintf(full, sizeof(full), "%s/%s", dir, ent->d_name);
            if (!file_exists(full)) continue;
            if (out->count >= MAX_FILES) {
                file_list_free(out);
                warn_line("efx_catalog: directory %s exceeds the %d-file scan limit", dir, MAX_FILES);
                closedir(d);
                return -1;
            }
            out->names[out->count] = efx_strdup(ent->d_name);
            if (!out->names[out->count]) { file_list_free(out); closedir(d); return -1; }
            out->count++;
        }
        closedir(d);
    }
#endif

    /* deterministic case-insensitive filename order (ties broken bytewise) */
    {
        int i, j;
        for (i = 1; i < out->count; i++) {
            char *key = out->names[i];
            j = i - 1;
            while (j >= 0) {
                int c = ascii_casecmp(out->names[j], key);
                if (c < 0 || (c == 0 && strcmp(out->names[j], key) <= 0)) break;
                out->names[j + 1] = out->names[j];
                j--;
            }
            out->names[j + 1] = key;
        }
    }
    return out->count;
}

static int find_in_list(const file_list *l, const char *name)
{
    int i;
    for (i = 0; i < l->count; i++)
        if (strcmp(l->names[i], name) == 0) return i;
    return -1;
}

/* ------------------------------------------------------------------ */
/* PNG reading (IHDR only) and writing (stored deflate)                */
/* ------------------------------------------------------------------ */

static const unsigned char PNG_SIG[8] = {0x89,'P','N','G','\r','\n',0x1a,'\n'};

static uint32_t rd_be32(const unsigned char *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static int png_read_ihdr(const char *path, uint32_t *w, uint32_t *h)
{
    unsigned char head[33];
    FILE *f = fopen(path, "rb");
    size_t got;
    uint32_t width, height;
    if (!f) return -1;
    got = fread(head, 1, sizeof(head), f);
    fclose(f);
    if (got != sizeof(head)) return -1;
    if (memcmp(head, PNG_SIG, 8) != 0) return -1;
    if (memcmp(head + 12, "IHDR", 4) != 0) return -1;
    width = rd_be32(head + 16);
    height = rd_be32(head + 20);
    if (width == 0 || height == 0) return -1;
    /* Any valid PNG color type works: only the dimensions are consumed here
     * (ReShade itself decodes and converts the image into the RGBA8 texture). */
    if (head[24] == 0 || head[24] > 16) return -1;
    *w = width;
    *h = height;
    return 0;
}

static uint32_t crc_table[256];
static int crc_ready = 0;
static void crc_init(void)
{
    uint32_t c;
    int n, k;
    for (n = 0; n < 256; n++) {
        c = (uint32_t)n;
        for (k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : (c >> 1);
        crc_table[n] = c;
    }
    crc_ready = 1;
}
static uint32_t crc32_buf(const unsigned char *data, size_t len)
{
    uint32_t c = 0xFFFFFFFFu;
    size_t i;
    if (!crc_ready) crc_init();
    for (i = 0; i < len; i++) c = crc_table[(c ^ data[i]) & 0xFF] ^ (c >> 8);
    return c ^ 0xFFFFFFFFu;
}
static void be32(unsigned char *p, uint32_t v)
{
    p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16);
    p[2] = (unsigned char)(v >> 8);  p[3] = (unsigned char)v;
}

typedef struct { unsigned char *d; size_t len, cap; } buf_t;
static void buf_put(buf_t *b, const void *data, size_t len)
{
    if (b->len + len > b->cap) {
        size_t nc = b->cap ? b->cap * 2 : 65536;
        while (nc < b->len + len) nc *= 2;
        b->d = (unsigned char *)realloc(b->d, nc);
        b->cap = nc;
    }
    memcpy(b->d + b->len, data, len);
    b->len += len;
}

static uint32_t adler32_buf(const unsigned char *data, size_t len)
{
    uint32_t a = 1, b = 0;
    size_t i;
    for (i = 0; i < len; i++) {
        a = (a + data[i]) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

static void png_append_chunk(buf_t *out, const char *type, const unsigned char *data, size_t len)
{
    unsigned char lenb[4], crcb[4];
    unsigned char *crc_input = (unsigned char *)malloc(4 + len);
    be32(lenb, (uint32_t)len);
    buf_put(out, lenb, 4);
    memcpy(crc_input, type, 4);
    if (len) memcpy(crc_input + 4, data, len);
    buf_put(out, type, 4);
    if (len) buf_put(out, data, len);
    be32(crcb, crc32_buf(crc_input, 4 + len));
    buf_put(out, crcb, 4);
    free(crc_input);
}

/* Encode an RGBA8 image as a PNG using zlib stored (uncompressed) deflate
 * blocks: deterministic, decoder-universal, and the only encoder a
 * dependency-free tool needs. */
static int png_write_rgba(const char *path, uint32_t w, uint32_t h, const unsigned char *rgba)
{
    buf_t idat;
    buf_t out;
    unsigned char zhdr[2] = {0x78, 0x01};
    unsigned char *raw;
    size_t raw_len, off;
    uint32_t ad, y;
    unsigned char adler[4], ihdr[21];
    int rc;

    memset(&idat, 0, sizeof(idat));
    memset(&out, 0, sizeof(out));
    buf_put(&idat, zhdr, 2);

    raw_len = (size_t)h * ((size_t)w * 4 + 1);
    raw = (unsigned char *)malloc(raw_len);
    if (!raw) { free(idat.d); return -1; }
    for (y = 0; y < h; y++) {
        raw[(size_t)y * (w * 4 + 1)] = 0; /* filter type 0 */
        memcpy(raw + (size_t)y * (w * 4 + 1) + 1, rgba + (size_t)y * w * 4, (size_t)w * 4);
    }
    off = 0;
    while (off < raw_len) {
        size_t block = raw_len - off;
        unsigned char hdr[5];
        if (block > 65535) block = 65535;
        hdr[0] = (off + block >= raw_len) ? 1 : 0; /* BFINAL, BTYPE=00 */
        hdr[1] = (unsigned char)(block & 0xFF);
        hdr[2] = (unsigned char)((block >> 8) & 0xFF);
        hdr[3] = (unsigned char)(~block & 0xFF);
        hdr[4] = (unsigned char)(((~block) >> 8) & 0xFF);
        buf_put(&idat, hdr, 5);
        buf_put(&idat, raw + off, block);
        off += block;
    }
    ad = adler32_buf(raw, raw_len);
    be32(adler, ad);
    buf_put(&idat, adler, 4);
    free(raw);

    memset(ihdr, 0, sizeof(ihdr));
    be32(ihdr, 13);
    memcpy(ihdr + 4, "IHDR", 4);
    be32(ihdr + 8, w);
    be32(ihdr + 12, h);
    ihdr[16] = 8;  /* bit depth */
    ihdr[17] = 6;  /* color type RGBA */
    ihdr[18] = 0;  /* compression */
    ihdr[19] = 0;  /* filter */
    ihdr[20] = 0;  /* interlace */

    buf_put(&out, PNG_SIG, 8);
    png_append_chunk(&out, "IHDR", ihdr + 8, 13);
    png_append_chunk(&out, "IDAT", idat.d, idat.len);
    png_append_chunk(&out, "IEND", NULL, 0);

    free(idat.d);
    rc = write_whole_file(path, out.d, out.len);
    free(out.d);
    return rc;
}

/* ------------------------------------------------------------------ */
/* .cube parsing (strict; mirrors the former Python generator)         */
/* ------------------------------------------------------------------ */

typedef struct {
    int     size;
    double  domain_min[3], domain_max[3];
    char    title[128];
    unsigned char *rgb8; /* N^3 * 3 quantized bytes, r fastest */
} cube_data;

static void strip_cube_comment(char *s)
{
    char *hash = strchr(s, '#');
    char *p;
    size_t n;
    if (hash) *hash = 0;
    p = s;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    if (ascii_casecmp(p, "COMMENT") == 0 && (p[7] == ' ' || p[7] == '\t' || p[7] == 0)) {
        s[0] = 0;
        return;
    }
    if (p != s) memmove(s, p, strlen(p) + 1);
    n = strlen(s);
    while (n > 0 && (s[n-1] == ' ' || s[n-1] == '\t' || s[n-1] == '\r' || s[n-1] == '\n')) s[--n] = 0;
}

static int parse_float3(char *s, double out[3])
{
    char *save = NULL;
    int i;
    for (i = 0; i < 3; i++) {
        char *tok = (i == 0) ? strtok_r(s, " \t", &save) : strtok_r(NULL, " \t", &save);
        char *end;
        double v;
        if (!tok) return -1;
        v = strtod(tok, &end);
        if (end == tok || (end && *end != 0)) return -1;
        out[i] = v;
    }
    return (strtok_r(NULL, " \t", &save) == NULL) ? 0 : -1;
}

static int parse_cube(const char *path, cube_data *out)
{
    unsigned char *raw;
    long long raw_len, off = 0;
    char *text, *save = NULL, *line;
    size_t cap = 65536, count = 0;
    int seen_title = 0, seen_min = 0, seen_max = 0;
    long long line_no = 0;

    memset(out, 0, sizeof(*out));
    out->size = -1;
    out->domain_min[0] = out->domain_min[1] = out->domain_min[2] = 0.0;
    out->domain_max[0] = out->domain_max[1] = out->domain_max[2] = 1.0;

    if (read_whole_file(path, &raw, &raw_len) != 0)
        return die_env("cannot read %s", path);
    if (raw_len >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF) off = 3; /* BOM */

    out->rgb8 = (unsigned char *)malloc(cap);
    if (!out->rgb8) { free(raw); return die_env("out of memory"); }
    text = (char *)malloc((size_t)(raw_len - off) + 1);
    if (!text) { free(raw); free(out->rgb8); return die_env("out of memory"); }
    memcpy(text, raw + off, (size_t)(raw_len - off));
    text[raw_len - off] = 0;
    free(raw);

    for (line = strtok_r(text, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        line_no++;
        strip_cube_comment(line);
        if (!line[0]) continue;

        if (word_match(line, "TITLE")) {
            char *t = line + 5;
            size_t tl;
            while (*t == ' ' || *t == '\t') t++;
            if (seen_title) { free(text); free(out->rgb8); return die_env("%s:%lld: duplicate TITLE directive", path, line_no); }
            if (t[0] == '"') {
                char *close = strchr(t + 1, '"');
                if (!close) { free(text); free(out->rgb8); return die_env("%s:%lld: malformed TITLE directive", path, line_no); }
                tl = (size_t)(close - t - 1);
                if (tl >= sizeof(out->title)) tl = sizeof(out->title) - 1;
                memcpy(out->title, t + 1, tl);
            } else {
                tl = strlen(t);
                if (tl >= sizeof(out->title)) tl = sizeof(out->title) - 1;
                memcpy(out->title, t, tl);
            }
            out->title[tl] = 0;
            seen_title = 1;
            continue;
        }
        if (word_match(line, "LUT_1D_SIZE")) {
            free(text); free(out->rgb8);
            return die_env("%s:%lld: 1D LUTs are not supported; supply LUT_3D_SIZE", path, line_no);
        }
        if (word_match(line, "LUT_3D_SIZE")) {
            int n = atoi(line + 11);
            if (out->size != -1) { free(text); free(out->rgb8); return die_env("%s:%lld: duplicate LUT_3D_SIZE", path, line_no); }
            if (n < 2 || n > MAX_CUBE_SIZE) {
                free(text); free(out->rgb8);
                return die_env("%s:%lld: LUT_3D_SIZE must be between 2 and %d", path, line_no, MAX_CUBE_SIZE);
            }
            out->size = n;
            continue;
        }
        if (word_match(line, "DOMAIN_MIN") || word_match(line, "DOMAIN_MAX")) {
            int is_min = word_match(line, "DOMAIN_MIN");
            double v[3];
            char *rest = line + 10;
            while (*rest == ' ' || *rest == '\t') rest++;
            if (parse_float3(rest, v) != 0) {
                free(text); free(out->rgb8);
                return die_env("%s:%lld: malformed DOMAIN_%s", path, line_no, is_min ? "MIN" : "MAX");
            }
            if (is_min) {
                if (seen_min) { free(text); free(out->rgb8); return die_env("%s:%lld: duplicate DOMAIN_MIN", path, line_no); }
                memcpy(out->domain_min, v, sizeof(v));
                seen_min = 1;
            } else {
                if (seen_max) { free(text); free(out->rgb8); return die_env("%s:%lld: duplicate DOMAIN_MAX", path, line_no); }
                memcpy(out->domain_max, v, sizeof(v));
                seen_max = 1;
            }
            continue;
        }
        /* any other identifier-led line is an unsupported directive */
        {
            char c0 = line[0];
            if ((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z') || c0 == '_') {
                size_t i2, n2 = strlen(line);
                int ident = 1;
                for (i2 = 0; i2 < n2; i2++) {
                    char ch = line[i2];
                    if (ch == ' ' || ch == '\t') break;
                    if (!((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
                          (ch >= '0' && ch <= '9') || ch == '_')) { ident = 0; break; }
                }
                if (ident && i2 < n2) {
                    free(text); free(out->rgb8);
                    return die_env("%s:%lld: unsupported directive or malformed row: %.50s", path, line_no, line);
                }
            }
        }
        {
            double v[3];
            int k;
            if (parse_float3(line, v) != 0) {
                free(text); free(out->rgb8);
                return die_env("%s:%lld: expected exactly three RGB values", path, line_no);
            }
            for (k = 0; k < 3; k++) {
                if (!(v[k] >= 0.0 && v[k] <= 1.0)) {
                    free(text); free(out->rgb8);
                    return die_env("%s:%lld: RGBA8 catalog requires finite RGB outputs in [0,1]", path, line_no);
                }
            }
            if (count + 3 > cap) {
                while (count + 3 > cap) cap *= 2;
                out->rgb8 = (unsigned char *)realloc(out->rgb8, cap);
                if (!out->rgb8) { free(text); return die_env("out of memory"); }
            }
            for (k = 0; k < 3; k++)
                out->rgb8[count++] = (unsigned char)(v[k] * 255.0 + 0.5);
        }
    }
    free(text);

    if (out->size == -1) { free(out->rgb8); return die_env("%s: missing LUT_3D_SIZE", path); }
    if ((long long)count != (long long)out->size * out->size * out->size * 3) {
        free(out->rgb8);
        return die_env("%s: expected %d RGB rows for a %d^3 LUT, found %lld", path,
                       out->size * out->size * out->size, out->size, (long long)count / 3);
    }
    for (line_no = 0; line_no < 3; line_no++)
        if (out->domain_max[line_no] <= out->domain_min[line_no]) {
            free(out->rgb8);
            return die_env("%s: DOMAIN_MAX must exceed DOMAIN_MIN on every axis", path);
        }
    return 0;
}

/* ------------------------------------------------------------------ */
/* Catalog model                                                       */
/* ------------------------------------------------------------------ */

static const char *DIRT_STANDARD[DIRT_STANDARD_COUNT] = {
    "Cosmic Dirty Lens Flare Overlay.png",
    "Dirty Lens Grunge Overlay.png",
    "Prismatic Cracked Lens Flare.png",
    "Prismatic Grime Lens Overlay.png",
};
static int find_dirt_standard(const char *name)
{
    int i;
    for (i = 0; i < DIRT_STANDARD_COUNT; i++)
        if (strcmp(name, DIRT_STANDARD[i]) == 0) return 1;
    return 0;
}

typedef struct {
    char     source[512];
    char     label[160];
    uint32_t w, h;
    char     sha[65];
} dirt_entry;

typedef struct {
    char     key[192];
    char     source[512];
    char     gen_source[512];
    char     gen_path[MAX_PATH_BUF];
    char     label[160];
    char     sha[65], gen_sha[65];
    int      size, cols, rows;
    uint32_t pw, ph;
    double   domain_min[3], domain_max[3];
    int      builtin;
    int      has_cube; /* 1 = .cube source (direct path available), 0 = PNG atlas source */
} lut_entry;

typedef struct {
    dirt_entry dirt[MAX_DIRT_TEXTURES];
    int        dirt_count;
    lut_entry  lut[MAX_LUT_TEXTURES];
    int        lut_count;
    int        lut_profile_count;
} catalog;

static const char *FXH_DIRT_REL = "Shaders/EchelonFX/Catalogs/EchelonFX_DirtCatalog.fxh";
static const char *FXH_LUT_REL  = "Shaders/EchelonFX/Catalogs/EchelonFX_LUTCatalog.fxh";
static const char *DIRT_DIR_REL = "Textures/EchelonFX/LensDirt";
static const char *LUT_DIR_REL  = "Textures/EchelonFX/LUTs";
static const char *LUT_LEGACY_GEN_SUB = "generated"; /* former panel subfolder, migrated away by v8+ */

static const char *LUT_PROFILE_STEM[LUT_STANDARD_COUNT][3] = {
    { "EFX_FilmWarm_17.cube",   "EFX_FilmWarm_33.cube",   "EFX_FilmWarm_65.cube"   },
    { "EFX_CoolCinema_17.cube", "EFX_CoolCinema_33.cube", "EFX_CoolCinema_65.cube" },
    { "EFX_SoftNeutral_17.cube","EFX_SoftNeutral_33.cube","EFX_SoftNeutral_65.cube"},
};
static const char *LUT_PROFILE_LABEL[LUT_STANDARD_COUNT] = {
    "Warm Film-Inspired", "Cool Cinema", "Soft Neutral",
};

static int is_lut_standard(const char *name)
{
    int p, s;
    for (p = 0; p < LUT_STANDARD_COUNT; p++)
        for (s = 0; s < 3; s++)
            if (strcmp(name, LUT_PROFILE_STEM[p][s]) == 0) return 1;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Companion resize pass (efx_texresize)                               */
/* ------------------------------------------------------------------ */

/* Standard lens-dirt resolution the catalog is built from. The self-test
 * overrides these to its small fixture dimensions; every mutating run
 * passes them to efx_texresize (--width/--height) and --check compares
 * the dirt PNG IHDRs against them. */
static int g_dirt_std_w = DIRT_STANDARD_W;
static int g_dirt_std_h = DIRT_STANDARD_H;

/* Redirect generated catalog outputs during a read-only --check pass. */
static const char *g_emit_dir_override = NULL;

/* exists and is a regular file (path_kind: 2 = exists, not a directory) */
static int is_regular_file_path(const char *path)
{
    return path_kind(path) == 2;
}

/* Search the PATH environment variable for a bare executable name and
 * store the first existing regular file into `out` (portable: the search
 * separator is ';' on Windows and ':' elsewhere). Returns 1 when found. */
static int find_on_path(const char *name, char *out, size_t cap)
{
    const char *path = getenv("PATH");
    const char *p;
#if defined(_WIN32)
    const char sep = ';';
    const char join = '\\';
#else
    const char sep = ':';
    const char join = '/';
#endif
    if (!path) return 0;
    p = path;
    while (*p) {
        const char *s = strchr(p, sep);
        size_t dlen = s ? (size_t)(s - p) : strlen(p);
        char cand[MAX_PATH_BUF];
        if (dlen > 0 && dlen < sizeof(cand) - strlen(name) - 2) {
            memcpy(cand, p, dlen); cand[dlen] = 0;
            {
                size_t cl = strlen(cand);
                if (cl > 0 && cand[cl - 1] != '/' && cand[cl - 1] != '\\') {
                    cand[cl] = join; cand[cl + 1] = 0;
                }
            }
            strcat(cand, name);
            if (is_regular_file_path(cand)) { snprintf(out, cap, "%s", cand); return 1; }
        }
        if (!s) break;
        p = s + 1;
    }
    return 0;
}

/* Locate the companion efx_texresize executable. Resolution order:
 *   1. the EFX_TEXRESIZE_TOOL environment variable (absolute or relative
 *      path, or a bare name which is then searched on PATH);
 *   2. the sibling of THIS executable (same directory: efx_texresize.exe
 *      on Windows, the extensionless ELF elsewhere - the two tools always
 *      ship and build together, in Shaders/EchelonFX/Tools, Harness/
 *      tools/bin and the per-tool native build directories);
 *   3. Windows: the shipped portable location <root>/Shaders/EchelonFX/
 *      Tools/efx_texresize.exe (a Windows user may have copied only the
 *      catalog executable elsewhere inside the tree);
 *   4. POSIX: the bare name "efx_texresize" resolved on PATH.
 * Returns 1 and stores the resolved path when found, 0 when not. */
static int locate_texresize(const char *root, char *out, size_t cap)
{
    const char *env = getenv("EFX_TEXRESIZE_TOOL");
    const char *name = "efx_texresize";
    char own_exe[MAX_PATH_BUF];
    char dir[MAX_PATH_BUF];
    char cand[MAX_PATH_BUF];
    char *slash;
    if (env && *env) {
        if (is_regular_file_path(env)) { snprintf(out, cap, "%s", env); return 1; }
        if (!(env[0] == '/' || env[0] == '\\' || (env[0] && env[1] == ':'))) {
            /* bare name: search PATH (exec-style) */
            if (find_on_path(env, out, cap)) return 1;
        }
    }
    /* 2. sibling of this executable */
    {
#if defined(_WIN32)
        DWORD n = GetModuleFileNameA(NULL, own_exe, (DWORD)sizeof(own_exe));
        if (n == 0 || n >= sizeof(own_exe)) own_exe[0] = 0;
#else
        ssize_t n = readlink("/proc/self/exe", own_exe, sizeof(own_exe) - 1);
        if (n <= 0) own_exe[0] = 0; else own_exe[n] = 0;
#endif
        snprintf(dir, sizeof(dir), "%s", own_exe);
        slash = strrchr(dir, '/');
        if (!slash) slash = strrchr(dir, '\\');
        if (slash) {
            *slash = 0;
#if defined(_WIN32)
            snprintf(cand, sizeof(cand), "%s\\%s.exe", dir, name);
#else
            snprintf(cand, sizeof(cand), "%s/%s", dir, name);
#endif
            if (is_regular_file_path(cand)) { snprintf(out, cap, "%s", cand); return 1; }
        }
    }
#if defined(_WIN32)
    /* 3. shipped portable location inside the discovered tree */
    snprintf(cand, sizeof(cand), "%s/Shaders/EchelonFX/Tools/%s.exe", root, name);
    if (is_regular_file_path(cand)) { snprintf(out, cap, "%s", cand); return 1; }
#else
    /* 3b. a locally built extensionless copy inside the discovered tree
     * (the shipped Tools directory holds only Windows executables) */
    snprintf(cand, sizeof(cand), "%s/Shaders/EchelonFX/Tools/%s", root, name);
    if (is_regular_file_path(cand)) { snprintf(out, cap, "%s", cand); return 1; }
    /* 4. bare-name lookup on PATH (full scan so "not found" is exact) */
    if (find_on_path(name, out, cap)) return 1;
#endif
    return 0;
}

/* Run one child process to completion, inheriting the parent's console
 * (its progress lines stay visible). Returns the child's exit code, or
 * -1 when the child could not be launched. */
static int efx_spawn_wait(const char *exe, char **argv)
{
#if defined(_WIN32)
    char cmdline[MAX_PATH_BUF * 2];
    size_t o = 0;
    int i;
    STARTUPINFOA si;
    PROCESS_INFORMATION pi;
    DWORD code = (DWORD)-1;
    o += (size_t)snprintf(cmdline + o, sizeof(cmdline) - o, "\"%s\"", exe);
    for (i = 1; argv[i]; i++)
        o += (size_t)snprintf(cmdline + o, sizeof(cmdline) - o, " \"%s\"", argv[i]);
    if (o >= sizeof(cmdline)) return -1;
    ZeroMemory(&si, sizeof(si)); si.cb = sizeof(si);
    ZeroMemory(&pi, sizeof(pi));
    if (!CreateProcessA(NULL, cmdline, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) {
        char err[192];
        os_error_text(err, sizeof(err));
        warn_line("efx_catalog: cannot launch %s: %s", exe, err);
        return -1;
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return (int)code;
#else
    pid_t pid = fork();
    int status = 0;
    if (pid < 0) {
        warn_line("efx_catalog: cannot fork for %s: %s", exe, strerror(errno));
        return -1;
    }
    if (pid == 0) {
        execv(exe, argv);
        _exit(127); /* exec failed */
    }
    if (waitpid(pid, &status, 0) < 0) return -1;
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return -1;
#endif
}

/* Mutating runs only: bring every lens-dirt texture to the standard
 * resolution through the companion efx_texresize executable, BEFORE the
 * catalog is built (the generator hashes the files and bakes their IHDR
 * dimensions into the emitted textures and dispatch geometry, so resizing
 * after generation would leave the catalog describing stale assets).
 * A missing or failing companion is a hard environment error (exit code
 * 2) - never a silent skip - matching the harness tooling conventions.
 * Returns 0 on success, nonzero on failure. */
static int standardize_dirt_textures(const char *root)
{
    char exe[MAX_PATH_BUF];
    char width[16], height[16];
    char *argv[12];
    int argc = 0, code;
    if (!locate_texresize(root, exe, sizeof(exe)))
        return die_env("the companion tool efx_texresize was not found beside %s, on PATH or via "
                       "EFX_TEXRESIZE_TOOL - efx_catalog standardizes the lens-dirt textures to "
                       "%dx%d through it before generating (install it beside efx_catalog)",
                       "efx_catalog", g_dirt_std_w, g_dirt_std_h);
    snprintf(width, sizeof(width), "%d", g_dirt_std_w);
    snprintf(height, sizeof(height), "%d", g_dirt_std_h);
    argv[argc++] = (char *)exe;
    argv[argc++] = (char *)"--root";
    argv[argc++] = (char *)root;
    argv[argc++] = (char *)"--dir";
    argv[argc++] = (char *)DIRT_DIR_REL;
    argv[argc++] = (char *)"--width";
    argv[argc++] = width;
    argv[argc++] = (char *)"--height";
    argv[argc++] = height;
    argv[argc] = NULL;
    code = efx_spawn_wait(exe, argv);
    if (code != 0) {
        if (code < 0)
            return die_env("cannot execute the companion resize tool %s", exe);
        return die_env("the companion resize tool %s failed with exit code %d "
                       "(fix the reported dirt textures and re-run)", exe, code);
    }
    info("efx_catalog: dirt textures standardized to %dx%d via efx_texresize", g_dirt_std_w, g_dirt_std_h);
    return 0;
}

/* Convert an absolute or root-prefixed path into the root-relative form
 * consumed by efx_texresize after it changes its working directory. */
static int texresize_relative_path(const char *root, const char *path, char *out, size_t cap)
{
    size_t root_len = strlen(root);
    const char *relative = path;
    if (root_len > 0 && strncmp(path, root, root_len) == 0 &&
        (path[root_len] == '/' || path[root_len] == '\\'))
        relative = path + root_len + 1;
    else if (strcmp(root, ".") == 0 && strncmp(path, "./", 2) == 0)
        relative = path + 2;
    if (snprintf(out, cap, "%s", relative) >= (int)cap) return -1;
    return 0;
}

/* Run the companion's single-file PNG operation. When output_path is NULL the
 * action is validation-only; when it is present, --output-file writes a separate
 * scratch copy (used exclusively by the catalog's read-only --check pass). */
static int run_texresize_png(const char *root, const char *operation,
                             const char *input_path, const char *output_path)
{
    char exe[MAX_PATH_BUF], input_rel[MAX_PATH_BUF], output_rel[MAX_PATH_BUF];
    char *argv[9];
    int argc = 0, code;
    if (!locate_texresize(root, exe, sizeof(exe)))
        return die_env("the companion efx_texresize was not found beside efx_catalog, on PATH or via EFX_TEXRESIZE_TOOL");
    if (texresize_relative_path(root, input_path, input_rel, sizeof(input_rel)) != 0)
        return die_env("PNG path is too long for efx_texresize: %s", input_path);
    argv[argc++] = exe;
    argv[argc++] = (char *)"--root";
    argv[argc++] = (char *)root;
    argv[argc++] = (char *)operation;
    argv[argc++] = input_rel;
    if (output_path != NULL) {
        if (texresize_relative_path(root, output_path, output_rel, sizeof(output_rel)) != 0)
            return die_env("PNG output path is too long for efx_texresize: %s", output_path);
        argv[argc++] = (char *)"--output-file";
        argv[argc++] = output_rel;
    }
    argv[argc] = NULL;
    code = efx_spawn_wait(exe, argv);
    if (code != 0) {
        if (code < 0) return die_env("cannot launch efx_texresize %s for %s", operation, input_path);
        return die_env("efx_texresize %s failed for %s with exit code %d",
                       operation, input_path, code);
    }
    return 0;
}

/* Generated CUBE panels and user-supplied PNG atlases use the same lossless
 * IDAT-only optimizer. No color samples or ancillary metadata are rewritten. */
static int optimize_generated_lut_panel(const char *root, const char *png_path)
{
    return run_texresize_png(root, "--optimize-file", png_path, png_path);
}

static int validate_lut_source_png(const char *root, const char *png_path)
{
    return run_texresize_png(root, "--validate-png", png_path, NULL);
}

static int optimize_lut_source_png(const char *root, const char *input_path,
                                   const char *output_path)
{
    return run_texresize_png(root, "--optimize-file", input_path, output_path);
}

/* Batch-read every direct-child PNG in one texture folder. This is used by
 * source preflight so all dirt PNGs are validated before the first resize. */
static int validate_texture_png_directory(const char *root, const char *relative_dir)
{
    char exe[MAX_PATH_BUF];
    char *argv[8];
    int code;
    if (!locate_texresize(root, exe, sizeof(exe)))
        return die_env("the companion efx_texresize was not found; required for PNG source validation");
    argv[0] = exe;
    argv[1] = (char *)"--root";
    argv[2] = (char *)root;
    argv[3] = (char *)"--dir";
    argv[4] = (char *)relative_dir;
    argv[5] = (char *)"--validate-pngs";
    argv[6] = NULL;
    code = efx_spawn_wait(exe, argv);
    if (code != 0) {
        if (code < 0) return die_env("cannot launch efx_texresize PNG validation for %s", relative_dir);
        return die_env("efx_texresize PNG validation failed for %s with exit code %d", relative_dir, code);
    }
    return 0;
}

/* Non-mutating --check companion: every direct-child dirt PNG must already
 * carry the standard resolution (the mutating path standardizes through
 * efx_texresize before generating). Returns 0 when the folder conforms,
 * 1 when at least one file deviates (its name is copied into `offender`),
 * and 2 when the folder cannot be scanned. */
static int dirt_dims_standard(const char *root, char *offender, size_t cap)
{
    char dirt_dir[MAX_PATH_BUF];
    file_list files;
    int i, rc = 0;
    snprintf(dirt_dir, sizeof(dirt_dir), "%s/%s", root, DIRT_DIR_REL);
    if (scan_dir(dirt_dir, ".png", &files) < 0) return 2;
    for (i = 0; i < files.count; i++) {
        char full[MAX_PATH_BUF];
        uint32_t w = 0, h = 0;
        snprintf(full, sizeof(full), "%s/%s", dirt_dir, files.names[i]);
        if (png_read_ihdr(full, &w, &h) != 0 ||
            w != (uint32_t)g_dirt_std_w || h != (uint32_t)g_dirt_std_h) {
            snprintf(offender, cap, "%s", files.names[i]);
            rc = 1;
            break;
        }
    }
    file_list_free(&files);
    return rc;
}


static void sanitize_label(const char *stem, char *out, size_t cap)
{
    size_t o = 0;
    const char *p = stem;
    int last_space = 1;
    while (*p && o + 1 < cap) {
        unsigned char c = (unsigned char)*p;
        if (c == '"') c = '\'';
        if (c == '\\') c = '/';
        if (c == '\r' || c == '\n') c = ' ';
        if (c < 32 || c == 127) { p++; continue; }
        if (c == ' ' || c == '\t') {
            if (last_space) { p++; continue; }
            c = ' '; last_space = 1;
        } else last_space = 0;
        out[o++] = (char)c;
        p++;
    }
    while (o > 0 && out[o-1] == ' ') o--;
    if (o == 0) { snprintf(out, cap, "Unnamed entry"); return; }
    out[o] = 0;
    if (strlen(out) > 64) out[64] = 0;
}

/* Parse a trailing "_<size>" tier suffix from a stem (extension already
 * removed). Returns 1 and stores the tier size when the suffix is a valid
 * quality-tier marker (integer 2..MAX_CUBE_SIZE), 0 when the stem carries
 * no tier suffix (the whole stem is then the family name). Longer digit
 * runs (e.g. a year like 2049) and out-of-range values are deliberately
 * NOT tiers so ordinary names never lose their tail. */
static int parse_tier_suffix(const char *stem, int *size_out)
{
    size_t n = strlen(stem), d = n, i;
    long v = 0;
    int digits = 0;
    while (d > 0 && stem[d - 1] >= '0' && stem[d - 1] <= '9') { d--; digits++; }
    if (digits == 0 || digits > 3 || d == 0 || stem[d - 1] != '_') return 0;
    for (i = d; i < d + (size_t)digits; i++) v = v * 10 + (stem[i] - '0');
    if (v < 2 || v > MAX_CUBE_SIZE) return 0;
    *size_out = (int)v;
    return 1;
}

/* One pending custom cube during the tier-grouping pass. Custom profiles
 * are tier families: every file whose stem shares the family key (the stem
 * minus a valid _<size> suffix, case-folded) merges into one profile, its
 * tiers being the detected cube sizes ascending. */
typedef struct {
    char family[MAX_NAME];  /* display spelling (first record in sort order) */
    char folded[MAX_NAME];  /* case-folded family key: grouping + ordering */
    char filename[MAX_NAME];
    int  size;              /* actual LUT_3D_SIZE (a suffix must match it) */
} custom_record;

static int custom_record_cmp(const void *pa, const void *pb)
{
    const custom_record *a = (const custom_record *)pa;
    const custom_record *b = (const custom_record *)pb;
    int c = strcmp(a->folded, b->folded);
    if (c != 0) return c;
    if (a->size != b->size) return (a->size < b->size) ? -1 : 1;
    return ascii_casecmp(a->filename, b->filename);
}
/* Build a common family/tier record from either a CUBE source or an
 * unpaired PNG atlas. A trailing _<size> is metadata, not part of the family
 * label; callers validate that it agrees with the parsed source size. */
static int custom_record_from_file(custom_record *record, const char *filename, int size)
{
    char stem[MAX_NAME];
    char *dot;
    size_t i;
    int suffix_size = 0;

    if (snprintf(stem, sizeof(stem), "%s", filename) >= (int)sizeof(stem))
        return -1;
    dot = strrchr(stem, '.');
    if (dot) *dot = 0;
    if (parse_tier_suffix(stem, &suffix_size)) {
        size_t cut = strlen(stem);
        if (suffix_size != size) return -1;
        while (cut > 0 && stem[cut - 1] >= '0' && stem[cut - 1] <= '9') cut--;
        if (cut > 0 && stem[cut - 1] == '_') cut--;
        stem[cut] = 0;
    }
    if (!stem[0]) return -1;

    snprintf(record->family, sizeof(record->family), "%s", stem);
    snprintf(record->folded, sizeof(record->folded), "%s", stem);
    for (i = 0; record->folded[i]; i++)
        if (record->folded[i] >= 'A' && record->folded[i] <= 'Z')
            record->folded[i] = (char)(record->folded[i] + 32);
    snprintf(record->filename, sizeof(record->filename), "%s", filename);
    record->size = size;
    return 0;
}

/* CUBE records use "custom:<family>:<size>" keys and PNG records use
 * "png:<family>:<size>". Extract the original family from either key so
 * sorting/grouping does not depend on its display label or source format. */
static int custom_lut_family_from_key(const lut_entry *entry, char *out, size_t cap)
{
    const char *first = strchr(entry->key, ':');
    const char *last = strrchr(entry->key, ':');
    size_t length;
    if (!first || !last || last <= first + 1) return -1;
    if (strncmp(entry->key, "custom:", 7) != 0 && strncmp(entry->key, "png:", 4) != 0)
        return -1;
    length = (size_t)(last - first - 1);
    if (length == 0 || length >= cap) return -1;
    memcpy(out, first + 1, length);
    out[length] = 0;
    return 0;
}

static int custom_lut_entry_cmp(const void *pa, const void *pb)
{
    const lut_entry *a = (const lut_entry *)pa;
    const lut_entry *b = (const lut_entry *)pb;
    char family_a[MAX_NAME], family_b[MAX_NAME];
    int c;
    if (custom_lut_family_from_key(a, family_a, sizeof(family_a)) != 0 ||
        custom_lut_family_from_key(b, family_b, sizeof(family_b)) != 0)
        return ascii_casecmp(a->key, b->key);
    c = ascii_casecmp(family_a, family_b);
    if (c != 0) return c;
    if (a->size != b->size) return a->size < b->size ? -1 : 1;
    c = ascii_casecmp(a->source, b->source);
    return c != 0 ? c : strcmp(a->source, b->source);
}

/* The CUBE and PNG collection passes remain source-specific, but their
 * selector entries share one namespace. Merge those entries by family and
 * detected size, rejecting duplicate tiers across formats. A profile with
 * any PNG-only tier automatically falls back to atlas sampling for the
 * complete profile in emit_lut_direct_block(). */
static int normalize_custom_lut_profiles(catalog *cat)
{
    const int builtin_entries = LUT_STANDARD_COUNT * 3;
    char previous_family[MAX_NAME] = "";
    char previous_label[160] = "";
    int previous_size = -1;
    int have_family = 0;
    int i;

    if (cat->lut_count < builtin_entries)
        return die_env("LUT catalog is missing part of its stable built-in prefix");
    if (cat->lut_count > builtin_entries + 1)
        qsort(cat->lut + builtin_entries, (size_t)(cat->lut_count - builtin_entries),
              sizeof(lut_entry), custom_lut_entry_cmp);

    for (i = builtin_entries; i < cat->lut_count; i++) {
        lut_entry *entry = &cat->lut[i];
        char family[MAX_NAME], sanitized[160], label[160];
        int same_family;

        if (custom_lut_family_from_key(entry, family, sizeof(family)) != 0)
            return die_env("cannot recover custom LUT family from catalog key: %s", entry->key);
        same_family = have_family && ascii_casecmp(family, previous_family) == 0;

        if (same_family) {
            if (entry->size == previous_size)
                return die_env("duplicate custom LUT tier %d for family '%s' across CUBE/PNG sources: %s",
                               entry->size, previous_family, entry->source);
            snprintf(label, sizeof(label), "%s", previous_label);
        } else {
            int k;
            sanitize_label(family, sanitized, sizeof(sanitized));
            snprintf(label, sizeof(label), "Custom: %s", sanitized);
            /* Reject families whose display names collapse after sanitizing
             * or truncation instead of silently merging distinct LUTs. */
            for (k = builtin_entries; k < i; k++)
                if (strcmp(cat->lut[k].label, label) == 0)
                    return die_env("custom LUT families produce the same selector label '%s'", label);
            snprintf(previous_family, sizeof(previous_family), "%s", family);
            snprintf(previous_label, sizeof(previous_label), "%s", label);
            have_family = 1;
        }

        snprintf(entry->label, sizeof(entry->label), "%s", label);
        previous_size = entry->size;
    }

    /* Recount profiles after families discovered in separate format passes
     * have been merged. Profile zero is always the Off selector. */
    cat->lut_profile_count = 1;
    for (i = 0; i < cat->lut_count; ) {
        int j = i + 1;
        while (j < cat->lut_count && strcmp(cat->lut[j].label, cat->lut[i].label) == 0)
            j++;
        cat->lut_profile_count++;
        i = j;
    }
    return 0;
}


static int build_dirt_catalog(const char *dirt_dir, catalog *cat)
{
    file_list files;
    int i, j, rc = 0;

    memset(&files, 0, sizeof(files));
    if (scan_dir(dirt_dir, ".png", &files) < 0)
        return die_env("lens-dirt source directory does not exist: %s", dirt_dir);
    if (files.count > MAX_DIRT_TEXTURES) {
        file_list_free(&files);
        return die_env("found %d lens-dirt textures; the combo supports at most %d", files.count, MAX_DIRT_TEXTURES);
    }
    for (i = 0; i < files.count; i++)
        for (j = i + 1; j < files.count; j++)
            if (ascii_casecmp(files.names[i], files.names[j]) == 0) {
                int r = die_env("case-insensitive filename collision: %s and %s", files.names[i], files.names[j]);
                file_list_free(&files);
                return r;
            }
    for (i = 0; i < DIRT_STANDARD_COUNT; i++) {
        if (find_in_list(&files, DIRT_STANDARD[i]) < 0) {
            int r = die_env("shipped standard lens-dirt texture is missing from %s: %s "
                            "(the stable-prefix contract requires the shipped set)", dirt_dir, DIRT_STANDARD[i]);
            file_list_free(&files);
            return r;
        }
    }

    cat->dirt_count = 0;
    for (i = 0; i < DIRT_STANDARD_COUNT && rc == 0; i++) {
        dirt_entry *e = &cat->dirt[cat->dirt_count];
        char full[MAX_PATH_BUF], stem[MAX_NAME], *dot;
        snprintf(full, sizeof(full), "%s/%s", dirt_dir, DIRT_STANDARD[i]);
        snprintf(e->source, sizeof(e->source), "EchelonFX/LensDirt/%s", DIRT_STANDARD[i]);
        snprintf(stem, sizeof(stem), "%s", DIRT_STANDARD[i]);
        dot = strrchr(stem, '.'); if (dot) *dot = 0;
        sanitize_label(stem, e->label, sizeof(e->label));
        if (png_read_ihdr(full, &e->w, &e->h) != 0) {
            warn_line("efx_catalog: error: not a readable PNG file: %s "
                      "(dirt sources must be valid PNG images)", full);
            rc = 2;
            break;
        }
        if (sha256_file(full, e->sha) != 0) {
            warn_line("efx_catalog: error: cannot hash %s", full);
            rc = 2;
            break;
        }
        cat->dirt_count++;
    }
    for (i = 0; i < files.count && rc == 0; i++) {
        dirt_entry *e;
        char full[MAX_PATH_BUF], stem[MAX_NAME], *dot;
        if (find_dirt_standard(files.names[i])) continue;
        if (cat->dirt_count >= MAX_DIRT_TEXTURES) break;
        e = &cat->dirt[cat->dirt_count];
        snprintf(full, sizeof(full), "%s/%s", dirt_dir, files.names[i]);
        snprintf(e->source, sizeof(e->source), "EchelonFX/LensDirt/%s", files.names[i]);
        snprintf(stem, sizeof(stem), "%s", files.names[i]);
        dot = strrchr(stem, '.'); if (dot) *dot = 0;
        sanitize_label(stem, e->label, sizeof(e->label));
        if (png_read_ihdr(full, &e->w, &e->h) != 0) {
            warn_line("efx_catalog: error: not a readable PNG file: %s "
                      "(dirt sources must be valid PNG images)", full);
            rc = 2;
            break;
        }
        if (sha256_file(full, e->sha) != 0) {
            warn_line("efx_catalog: error: cannot hash %s", full);
            rc = 2;
            break;
        }
        cat->dirt_count++;
    }
    file_list_free(&files);
    return rc;
}

static int infer_png_lut_size(const char *path, int *size_out, uint32_t *w_out,
                              uint32_t *h_out, int *cols_out, int *rows_out);

/* Validate every source before the mutating resize pass. In particular,
 * never resize the dirt tree if a shipped baseline asset or a malformed
 * .cube / PNG-only atlas would make catalog generation fail afterwards.
 * These checks are read-only; generated .cube sibling panels are outputs and
 * are intentionally not prerequisites. */
static int preflight_required_sources(const char *root)
{
    char dirt_dir[MAX_PATH_BUF], lut_dir[MAX_PATH_BUF];
    catalog dirt_probe;
    file_list cubes, pngs;
    custom_record records[MAX_LUT_TEXTURES];
    int record_count = 0;
    int i, j, p, tier, rc = 0;

    snprintf(dirt_dir, sizeof(dirt_dir), "%s/%s", root, DIRT_DIR_REL);
    snprintf(lut_dir, sizeof(lut_dir), "%s/%s", root, LUT_DIR_REL);
    memset(&dirt_probe, 0, sizeof(dirt_probe));
    memset(&cubes, 0, sizeof(cubes));
    memset(&pngs, 0, sizeof(pngs));
    if (build_dirt_catalog(dirt_dir, &dirt_probe) != 0)
        return 2;
    if (validate_texture_png_directory(root, DIRT_DIR_REL) != 0)
        return 2;

    if (scan_dir(lut_dir, ".cube", &cubes) < 0)
        return die_env("LUT source directory does not exist: %s", lut_dir);
    for (i = 0; i < cubes.count; i++)
        for (j = i + 1; j < cubes.count; j++)
            if (ascii_casecmp(cubes.names[i], cubes.names[j]) == 0) {
                rc = die_env("case-insensitive LUT filename collision: %s and %s", cubes.names[i], cubes.names[j]);
                file_list_free(&cubes);
                return rc;
            }

    /* All nine built-in .cube files are canonical source inputs. Their PNG
     * siblings are generated outputs and are intentionally not required. */
    for (p = 0; p < LUT_STANDARD_COUNT; p++) {
        for (tier = 0; tier < 3; tier++) {
            if (find_in_list(&cubes, LUT_PROFILE_STEM[p][tier]) < 0) {
                rc = die_env("shipped standard LUT source is missing from %s: %s", lut_dir, LUT_PROFILE_STEM[p][tier]);
                file_list_free(&cubes);
                return rc;
            }
        }
    }

    for (i = 0; i < cubes.count; i++) {
        char full[MAX_PATH_BUF], stem[MAX_NAME], *dot;
        cube_data cube;
        snprintf(full, sizeof(full), "%s/%s", lut_dir, cubes.names[i]);
        if (parse_cube(full, &cube) != 0) { rc = 2; break; }
        for (p = 0; p < LUT_STANDARD_COUNT && rc == 0; p++) {
            for (tier = 0; tier < 3; tier++) {
                if (strcmp(cubes.names[i], LUT_PROFILE_STEM[p][tier]) == 0 &&
                    cube.size != (tier == 0 ? 17 : tier == 1 ? 33 : 65)) {
                    rc = die_env("built-in LUT size mismatch for %s: expected %d, found %d",
                                 cubes.names[i], tier == 0 ? 17 : tier == 1 ? 33 : 65, cube.size);
                    break;
                }
            }
        }
        snprintf(stem, sizeof(stem), "%s", cubes.names[i]);
        dot = strrchr(stem, '.'); if (dot) *dot = 0;
        if (rc == 0 && parse_tier_suffix(stem, &tier) && tier != cube.size)
            rc = die_env("LUT tier suffix _%d does not match LUT_3D_SIZE %d: %s", tier, cube.size, cubes.names[i]);

        /* Add every custom CUBE tier to the same family/size table used by
         * PNG atlases. Built-in profiles retain their fixed selector indices. */
        if (rc == 0 && !is_lut_standard(cubes.names[i])) {
            if (record_count >= MAX_LUT_TEXTURES)
                rc = die_env("too many custom LUT sources (max %d)", MAX_LUT_TEXTURES);
            else if (custom_record_from_file(&records[record_count], cubes.names[i], cube.size) != 0)
                rc = die_env("invalid custom CUBE family/tier name: %s", cubes.names[i]);
            else
                record_count++;
        }
        free(cube.rgb8);
        if (rc != 0) break;
    }
    if (rc != 0) {
        file_list_free(&cubes);
        return rc;
    }

    /* Validate direct-child PNGs before the mutating dirt-resize pass. A
     * same-stem PNG is a generated panel owned by its CUBE and will be
     * overwritten from that source; it is not an independent atlas. Keep the
     * CUBE listing alive until this pairing decision is complete. */
    if (scan_dir(lut_dir, ".png", &pngs) < 0) {
        file_list_free(&cubes);
        return die_env("cannot scan LUT atlas directory: %s", lut_dir);
    }
    for (i = 0; i < pngs.count && rc == 0; i++) {
        char full[MAX_PATH_BUF], stem[MAX_NAME], *dot;
        uint32_t w, h;
        int inferred = 0, cols = 0, rows = 0, suffix_size = 0, k, paired = 0;

        for (j = i + 1; j < pngs.count; j++) {
            if (ascii_casecmp(pngs.names[i], pngs.names[j]) == 0) {
                rc = die_env("case-insensitive LUT PNG filename collision: %s and %s", pngs.names[i], pngs.names[j]);
                break;
            }
        }
        if (rc != 0) break;

        snprintf(stem, sizeof(stem), "%s", pngs.names[i]);
        dot = strrchr(stem, '.'); if (dot) *dot = 0;
        {
            char expected[MAX_NAME];
            snprintf(expected, sizeof(expected), "%s.cube", stem);
            for (k = 0; k < cubes.count; k++)
                if (ascii_casecmp(cubes.names[k], expected) == 0) { paired = 1; break; }
        }
        if (paired) continue;

        snprintf(full, sizeof(full), "%s/%s", lut_dir, pngs.names[i]);
        if (validate_lut_source_png(root, full) != 0) { rc = 2; break; }
        if (!infer_png_lut_size(full, &inferred, &w, &h, &cols, &rows))
            continue;

        if (parse_tier_suffix(stem, &suffix_size) && suffix_size != inferred) {
            rc = die_env("PNG LUT tier suffix _%d does not match inferred atlas size %d: %s",
                         suffix_size, inferred, pngs.names[i]);
            break;
        }
        if (record_count >= MAX_LUT_TEXTURES) {
            rc = die_env("too many custom LUT sources (max %d)", MAX_LUT_TEXTURES);
            break;
        }
        if (custom_record_from_file(&records[record_count], pngs.names[i], inferred) != 0) {
            rc = die_env("invalid custom PNG LUT family/tier name: %s", pngs.names[i]);
            break;
        }
        record_count++;
        (void)w; (void)h; (void)cols; (void)rows;
    }

    /* One canonical sort catches duplicate tiers across source formats too:
     * Foo_17.cube + Foo_017.png is ambiguous despite the different extensions. */
    if (rc == 0 && record_count > 1)
        qsort(records, (size_t)record_count, sizeof(custom_record), custom_record_cmp);
    for (i = 1; i < record_count && rc == 0; i++) {
        if (strcmp(records[i].folded, records[i - 1].folded) == 0 &&
            records[i].size == records[i - 1].size)
            rc = die_env("duplicate LUT tier %d for family '%s' across CUBE/PNG sources: %s and %s",
                         records[i].size, records[i].family, records[i - 1].filename, records[i].filename);
    }

    file_list_free(&pngs);
    file_list_free(&cubes);
    return rc;
}

static int panel_dims(int n, uint32_t *pw, uint32_t *ph, int *cols, int *rows)
{
    int c = 1, r;
    while ((long long)c * c < n) c++;
    r = (n + c - 1) / c;
    *cols = c;
    *rows = r;
    *pw = (uint32_t)n * c;
    *ph = (uint32_t)n * r;
    if (*pw > MAX_TEXTURE_DIMENSION || *ph > MAX_TEXTURE_DIMENSION) return -1;
    return 0;
}

/* A PNG-only LUT is accepted only when its IHDR exactly matches the atlas
 * slice-grid geometry for one supported cube size. This prevents arbitrary
 * decorative PNGs from being silently treated as color transforms. */
static int infer_png_lut_size(const char *path, int *size_out, uint32_t *w_out, uint32_t *h_out, int *cols_out, int *rows_out)
{
    uint32_t w = 0, h = 0, pw, ph;
    int n, cols, rows;
    if (png_read_ihdr(path, &w, &h) != 0) return 0;
    for (n = 2; n <= MAX_CUBE_SIZE; n++) {
        if (panel_dims(n, &pw, &ph, &cols, &rows) == 0 && w == pw && h == ph) {
            *size_out = n; *w_out = w; *h_out = h;
            *cols_out = cols; *rows_out = rows;
            return 1;
        }
    }
    return 0;
}

static int emit_lut_png(const char *root, const char *cube_name, const cube_data *cube,
                        const char *gen_fs_path, char gen_sha[65])
{
    uint32_t pw, ph;
    int cols, rows, n, x, y;
    unsigned char *rgba;
    int rc;

    if (panel_dims(cube->size, &pw, &ph, &cols, &rows) != 0)
        return die_env("%s: panel %ux%u exceeds the %d texture dimension cap", cube_name, pw, ph, MAX_TEXTURE_DIMENSION);
    rgba = (unsigned char *)malloc((size_t)pw * ph * 4);
    if (!rgba) return die_env("out of memory allocating %ux%u panel", pw, ph);
    memset(rgba, 0, (size_t)pw * ph * 4);
    n = cube->size;
    for (y = 0; y < (int)ph; y++) {
        for (x = 0; x < (int)pw; x++) {
            int r = x % n, g = y % n;
            int slice_col = x / n, slice_row = y / n;
            int b = slice_row * cols + slice_col;
            unsigned char *px = rgba + ((size_t)y * pw + x) * 4;
            if (b >= n) {
                /* padding tile beyond the cube's B range: opaque black */
                px[0] = 0; px[1] = 0; px[2] = 0; px[3] = 255;
                continue;
            }
            {
                long long idx = ((long long)b * n + g) * n + r;
                px[0] = cube->rgb8[idx * 3 + 0];
                px[1] = cube->rgb8[idx * 3 + 1];
                px[2] = cube->rgb8[idx * 3 + 2];
                px[3] = 255;
            }
        }
    }
    rc = png_write_rgba(gen_fs_path, pw, ph, rgba);
    free(rgba);
    if (rc != 0) return die_env("cannot write %s", gen_fs_path);
    rc = optimize_generated_lut_panel(root, gen_fs_path);
    if (rc != 0) return rc;
    /* Hash the final optimized bytes, not the pre-optimization output. */
    if (sha256_file(gen_fs_path, gen_sha) != 0)
        return die_env("cannot hash optimized LUT panel %s", gen_fs_path);
    return 0;
}

static int build_lut_catalog(const char *root, catalog *cat)
{
    char lut_dir[MAX_PATH_BUF], full_buf[MAX_PATH_BUF];
    file_list files;
    int i, j, p, s, rc = 0;

    snprintf(lut_dir, sizeof(lut_dir), "%s/%s", root, LUT_DIR_REL);

    memset(&files, 0, sizeof(files));
    if (scan_dir(lut_dir, ".cube", &files) < 0)
        return die_env("LUT source directory does not exist: %s", lut_dir);
    for (i = 0; i < files.count; i++)
        for (j = i + 1; j < files.count; j++)
            if (ascii_casecmp(files.names[i], files.names[j]) == 0) {
                int r = die_env("case-insensitive filename collision: %s and %s", files.names[i], files.names[j]);
                file_list_free(&files);
                return r;
            }
    for (p = 0; p < LUT_STANDARD_COUNT; p++)
        for (s = 0; s < 3; s++)
            if (find_in_list(&files, LUT_PROFILE_STEM[p][s]) < 0) {
                int r = die_env("shipped standard LUT is missing from %s: %s "
                                "(the stable-prefix contract requires the shipped set)", lut_dir, LUT_PROFILE_STEM[p][s]);
                file_list_free(&files);
                return r;
            }
    if (ensure_dir(lut_dir) != 0) {
        file_list_free(&files);
        return die_env("cannot create LUT directory %s", lut_dir);
    }

    cat->lut_count = 0;
    cat->lut_profile_count = 1; /* Off */

    for (p = 0; p < LUT_STANDARD_COUNT && rc == 0; p++) {
        static const int tier_size[3] = {17, 33, 65};
        for (s = 0; s < 3 && rc == 0; s++) {
            lut_entry *e = &cat->lut[cat->lut_count];
            char full[MAX_PATH_BUF], gen_name[MAX_NAME], stem[MAX_NAME], *dot;
            cube_data cube;
            uint32_t pw, ph;
            int cols, rows;
            snprintf(full, sizeof(full), "%s/%s", lut_dir, LUT_PROFILE_STEM[p][s]);
            if (parse_cube(full, &cube) != 0) { rc = 2; break; }
            if (cube.size != tier_size[s]) {
                free(cube.rgb8);
                warn_line("efx_catalog: error: %s: shipped profile cube must be size %d", LUT_PROFILE_STEM[p][s], tier_size[s]);
                rc = 2;
                break;
            }
            snprintf(stem, sizeof(stem), "%s", LUT_PROFILE_STEM[p][s]);
            dot = strrchr(stem, '.'); if (dot) *dot = 0;
            snprintf(gen_name, sizeof(gen_name), "%s.png", stem);
            snprintf(e->source, sizeof(e->source), "EchelonFX/LUTs/%s", LUT_PROFILE_STEM[p][s]);
            snprintf(e->gen_source, sizeof(e->gen_source), "EchelonFX/LUTs/%s", gen_name);
            if (g_emit_dir_override != NULL)
                snprintf(e->gen_path, sizeof(e->gen_path), "%s/%s", g_emit_dir_override, gen_name);
            else
                snprintf(e->gen_path, sizeof(e->gen_path), "%s/%s", lut_dir, gen_name);
            snprintf(e->key, sizeof(e->key), "builtin:%s:%d", LUT_PROFILE_LABEL[p], cube.size);
            snprintf(e->label, sizeof(e->label), "%s", LUT_PROFILE_LABEL[p]);
            e->builtin = 1;
            e->has_cube = 1;
            e->size = cube.size;
            memcpy(e->domain_min, cube.domain_min, sizeof(e->domain_min));
            memcpy(e->domain_max, cube.domain_max, sizeof(e->domain_max));
            panel_dims(cube.size, &pw, &ph, &cols, &rows);
            e->pw = pw; e->ph = ph; e->cols = cols; e->rows = rows;
            sha256_file(full, e->sha);
            if (emit_lut_png(root, LUT_PROFILE_STEM[p][s], &cube, e->gen_path, e->gen_sha) != 0) {
                free(cube.rgb8);
                rc = 2;
                break;
            }
            free(cube.rgb8);
            cat->lut_count++;
        }
        if (rc == 0) cat->lut_profile_count++;
    }
    if (rc != 0) { file_list_free(&files); return rc; }

    /* ---- custom cubes: tier-family detection ----------------------------
     * Phase 1 parses every non-standard cube once, derives its family key
     * (stem minus a valid _<size> suffix) and sorts the records by
     * (case-folded family, cube size, filename) — the deterministic order
     * the profile menu and the tier ladder follow. Phase 2 walks the sorted
     * records and emits one texture entry per tier, grouping each family
     * into a single "Custom: <Family>" profile. */
    {
        static custom_record records[MAX_LUT_TEXTURES];
        int record_count = 0;
        for (i = 0; i < files.count && rc == 0; i++) {
            char stem[MAX_NAME], family[MAX_NAME], folded[MAX_NAME], *dot;
            cube_data cube;
            int suffix, tier = 0;
            custom_record *rec;
            size_t k, flen;
            if (is_lut_standard(files.names[i])) continue;
            if (record_count >= MAX_LUT_TEXTURES - cat->lut_count) {
                warn_line("efx_catalog: error: LUT catalog capacity exceeded (max %d textures/profiles)", MAX_LUT_TEXTURES);
                rc = 2;
                break;
            }
            snprintf(stem, sizeof(stem), "%s", files.names[i]);
            dot = strrchr(stem, '.'); if (dot) *dot = 0;
            snprintf(full_buf, sizeof(full_buf), "%s/%s", lut_dir, files.names[i]);
            if (parse_cube(full_buf, &cube) != 0) { rc = 2; break; }
            suffix = parse_tier_suffix(stem, &tier);
            if (suffix && tier != cube.size) {
                free(cube.rgb8);
                warn_line("efx_catalog: error: %s: tier suffix _%d does not match the cube's LUT_3D_SIZE %d "
                          "(rename the file or fix the cube)", files.names[i], tier, cube.size);
                rc = 2;
                break;
            }
            rec = &records[record_count];
            if (suffix) {
                /* strip the actual digit run + underscore (the parsed value
                 * may carry fewer characters than the suffix, e.g. _033) */
                size_t cut = strlen(stem);
                while (cut > 0 && stem[cut - 1] >= '0' && stem[cut - 1] <= '9') cut--;
                if (cut > 0 && stem[cut - 1] == '_') cut--;
                if (cut >= sizeof(family)) cut = sizeof(family) - 1;
                memcpy(family, stem, cut);
                family[cut] = 0;
            } else {
                snprintf(family, sizeof(family), "%s", stem);
            }
            flen = strlen(family);
            if (flen >= sizeof(folded)) flen = sizeof(folded) - 1;
            for (k = 0; k < flen; k++)
                folded[k] = (family[k] >= 'A' && family[k] <= 'Z') ? (char)(family[k] + 32) : family[k];
            folded[flen] = 0;
            snprintf(rec->family, sizeof(rec->family), "%s", family);
            snprintf(rec->folded, sizeof(rec->folded), "%s", folded);
            snprintf(rec->filename, sizeof(rec->filename), "%s", files.names[i]);
            rec->size = cube.size;
            free(cube.rgb8);
            record_count++;
        }
        if (rc == 0 && record_count > 1)
            qsort(records, (size_t)record_count, sizeof(custom_record), custom_record_cmp);
        /* a family mapping two files onto the same tier is ambiguous */
        for (i = 1; i < record_count && rc == 0; i++) {
            if (strcmp(records[i].folded, records[i - 1].folded) == 0 &&
                records[i].size == records[i - 1].size) {
                warn_line("efx_catalog: error: %s and %s both supply tier %d of LUT family '%s'; "
                          "one tier per size per family", records[i - 1].filename, records[i].filename,
                          records[i].size, records[i - 1].family);
                rc = 2;
            }
        }
        /* normalize the family spelling to the first record of each family */
        for (i = 1; i < record_count && rc == 0; i++)
            if (strcmp(records[i].folded, records[i - 1].folded) == 0)
                snprintf(records[i].family, sizeof(records[i].family), "%s", records[i - 1].family);
        for (i = 0; i < record_count && rc == 0; i++) {
            lut_entry *e;
            char gen_base[MAX_NAME], gen_name[MAX_NAME], label[160], *dot2;
            cube_data cube;
            uint32_t pw, ph;
            int cols, rows;
            int new_family = (i == 0 || strcmp(records[i].folded, records[i - 1].folded) != 0);
            if (new_family) {
                if (cat->lut_profile_count >= MAX_LUT_TEXTURES) {
                    warn_line("efx_catalog: error: LUT catalog capacity exceeded (max %d textures/profiles)", MAX_LUT_TEXTURES);
                    rc = 2;
                    break;
                }
                cat->lut_profile_count++;
            }
            if (cat->lut_count >= MAX_LUT_TEXTURES) {
                warn_line("efx_catalog: error: LUT catalog capacity exceeded (max %d textures/profiles)", MAX_LUT_TEXTURES);
                rc = 2;
                break;
            }
            e = &cat->lut[cat->lut_count];
            snprintf(full_buf, sizeof(full_buf), "%s/%s", lut_dir, records[i].filename);
            if (parse_cube(full_buf, &cube) != 0) { rc = 2; break; }
            snprintf(gen_base, sizeof(gen_base), "%s", records[i].filename);
            dot2 = strrchr(gen_base, '.'); if (dot2) *dot2 = 0;
            snprintf(gen_name, sizeof(gen_name), "%s.png", gen_base);
            sanitize_label(records[i].family, label, sizeof(label));
            snprintf(e->source, sizeof(e->source), "EchelonFX/LUTs/%s", records[i].filename);
            snprintf(e->gen_source, sizeof(e->gen_source), "EchelonFX/LUTs/%s", gen_name);
            if (g_emit_dir_override != NULL)
                snprintf(e->gen_path, sizeof(e->gen_path), "%s/%s", g_emit_dir_override, gen_name);
            else
                snprintf(e->gen_path, sizeof(e->gen_path), "%s/%s", lut_dir, gen_name);
            snprintf(e->key, sizeof(e->key), "custom:%s:%d", records[i].family, cube.size);
            snprintf(e->label, sizeof(e->label), "Custom: %s", label);
            e->builtin = 0;
            e->has_cube = 1;
            e->size = cube.size;
            memcpy(e->domain_min, cube.domain_min, sizeof(e->domain_min));
            memcpy(e->domain_max, cube.domain_max, sizeof(e->domain_max));
            panel_dims(cube.size, &pw, &ph, &cols, &rows);
            e->pw = pw; e->ph = ph; e->cols = cols; e->rows = rows;
            sha256_file(full_buf, e->sha);
            if (emit_lut_png(root, records[i].filename, &cube, e->gen_path, e->gen_sha) != 0) {
                free(cube.rgb8);
                rc = 2;
                break;
            }
            free(cube.rgb8);
            cat->lut_count++;
        }
    }

    /* Unpaired LUT PNGs are losslessly optimized before atlas discovery.
     * Only files whose dimensions match the supported slice-grid format are
     * exposed as custom PNG profiles; other valid PNGs remain ordinary assets.
     * The IDAT compressor preserves every non-IDAT chunk and the exact inflated
     * scanline bytes, so pixel samples and ancillary metadata do not change. */
    if (rc == 0) {
        file_list pngs;
        custom_record png_records[MAX_LUT_TEXTURES];
        int png_count = 0;
        memset(&pngs, 0, sizeof(pngs));
        if (scan_dir(lut_dir, ".png", &pngs) < 0) {
            file_list_free(&files);
            return die_env("cannot scan LUT atlas directory: %s", lut_dir);
        }
        for (i = 0; i < pngs.count && rc == 0; i++) {
            char png_stem[MAX_NAME], family[MAX_NAME], full[MAX_PATH_BUF], optimized_full[MAX_PATH_BUF], *dot;
            uint32_t w, h;
            int inferred = 0, cols = 0, rows = 0, suffix = 0, tier = 0;
            custom_record *rec;
            snprintf(png_stem, sizeof(png_stem), "%s", pngs.names[i]);
            dot = strrchr(png_stem, '.'); if (dot) *dot = 0;
            /* A .cube file generates/owns <stem>.png. Compare case-insensitively. */
            {
                char expected[MAX_NAME];
                int k, paired = 0;
                snprintf(expected, sizeof(expected), "%s.cube", png_stem);
                for (k = 0; k < files.count; k++)
                    if (ascii_casecmp(files.names[k], expected) == 0) { paired = 1; break; }
                if (paired) continue;
            }
            snprintf(full, sizeof(full), "%s/%s", lut_dir, pngs.names[i]);
            if (g_emit_dir_override != NULL)
                snprintf(optimized_full, sizeof(optimized_full), "%s/%s", g_emit_dir_override, pngs.names[i]);
            else
                snprintf(optimized_full, sizeof(optimized_full), "%s", full);
            /* Optimize every unpaired PNG before testing whether it is a
             * recognized atlas. Unsupported artwork is preserved on disk
             * and excluded from the selector, but is still recompressed. */
            if (optimize_lut_source_png(root, full, optimized_full) != 0) { rc = 2; break; }
            if (!infer_png_lut_size(full, &inferred, &w, &h, &cols, &rows)) {
                warn_line("efx_catalog: LUT PNG is not a recognized slice-grid atlas (kept, not cataloged): %s", pngs.names[i]);
                continue;
            }
            suffix = parse_tier_suffix(png_stem, &tier);
            if (suffix && tier != inferred) {
                warn_line("efx_catalog: PNG LUT tier suffix _%d does not match inferred atlas size %d: %s", tier, inferred, pngs.names[i]);
                rc = 2; break;
            }
            snprintf(family, sizeof(family), "%s", png_stem);
            if (suffix) {
                size_t cut = strlen(family);
                while (cut > 0 && family[cut - 1] >= '0' && family[cut - 1] <= '9') cut--;
                if (cut > 0 && family[cut - 1] == '_') cut--;
                family[cut] = 0;
            }
            if (png_count >= MAX_LUT_TEXTURES - cat->lut_count) {
                warn_line("efx_catalog: LUT catalog capacity exceeded while adding PNG-only atlases");
                rc = 2; break;
            }
            rec = &png_records[png_count++];
            snprintf(rec->family, sizeof(rec->family), "%s", family);
            snprintf(rec->folded, sizeof(rec->folded), "%s", family);
            { size_t k; for (k=0; rec->folded[k]; k++) if (rec->folded[k]>='A' && rec->folded[k]<='Z') rec->folded[k]=(char)(rec->folded[k]+32); }
            snprintf(rec->filename, sizeof(rec->filename), "%s", pngs.names[i]);
            rec->size = inferred;
            (void)w; (void)h; (void)cols; (void)rows;
        }
        if (rc == 0 && png_count > 1)
            qsort(png_records, (size_t)png_count, sizeof(custom_record), custom_record_cmp);
        for (i = 1; i < png_count && rc == 0; i++) {
            if (strcmp(png_records[i].folded, png_records[i-1].folded) == 0 && png_records[i].size == png_records[i-1].size) {
                warn_line("efx_catalog: duplicate PNG LUT tier %d in family '%s': %s and %s", png_records[i].size,
                          png_records[i].family, png_records[i-1].filename, png_records[i].filename);
                rc = 2;
            }
        }
        for (i = 1; i < png_count && rc == 0; i++)
            if (strcmp(png_records[i].folded, png_records[i-1].folded) == 0)
                snprintf(png_records[i].family, sizeof(png_records[i].family), "%s", png_records[i-1].family);
        for (i = 0; i < png_count && rc == 0; i++) {
            lut_entry *e;
            char full[MAX_PATH_BUF], optimized_full[MAX_PATH_BUF], label[160], *dot;
            uint32_t w = 0, h = 0;
            int inferred = 0, cols = 0, rows = 0;
            int new_family = (i == 0 || strcmp(png_records[i].folded, png_records[i-1].folded) != 0);
            if (cat->lut_count >= MAX_LUT_TEXTURES) { rc = 2; break; }
            if (new_family) {
                if (cat->lut_profile_count >= MAX_LUT_TEXTURES) { rc = 2; break; }
                cat->lut_profile_count++;
            }
            e = &cat->lut[cat->lut_count];
            snprintf(full, sizeof(full), "%s/%s", lut_dir, png_records[i].filename);
            if (g_emit_dir_override != NULL)
                snprintf(optimized_full, sizeof(optimized_full), "%s/%s", g_emit_dir_override, png_records[i].filename);
            else
                snprintf(optimized_full, sizeof(optimized_full), "%s", full);
            /* The collection pass above has already created the optimized
             * destination for this atlas (live path or --check scratch). */
            if (!infer_png_lut_size(full, &inferred, &w, &h, &cols, &rows) ||
                inferred != png_records[i].size || sha256_file(optimized_full, e->sha) != 0 ||
                sha256_file(optimized_full, e->gen_sha) != 0) { rc = 2; break; }
            snprintf(e->source, sizeof(e->source), "EchelonFX/LUTs/%s", png_records[i].filename);
            snprintf(e->gen_source, sizeof(e->gen_source), "EchelonFX/LUTs/%s", png_records[i].filename);
            snprintf(e->gen_path, sizeof(e->gen_path), "%s", optimized_full);
            snprintf(e->key, sizeof(e->key), "png:%s:%d", png_records[i].family, inferred);
            snprintf(label, sizeof(label), "%s", png_records[i].family);
            sanitize_label(label, e->label, sizeof(e->label));
            { char tmp_label[160]; snprintf(tmp_label, sizeof(tmp_label), "Custom PNG: %s", e->label); snprintf(e->label, sizeof(e->label), "%s", tmp_label); }
            e->builtin = 0;
            e->has_cube = 0;
            e->size = inferred;
            e->pw = w; e->ph = h; e->cols = cols; e->rows = rows;
            e->domain_min[0]=e->domain_min[1]=e->domain_min[2]=0.0;
            e->domain_max[0]=e->domain_max[1]=e->domain_max[2]=1.0;
            /* gen_sha records the losslessly optimized bytes, which may live
             * in catalog --check scratch while sha records the live source. */
            (void)dot;
            cat->lut_count++;
        }
        file_list_free(&pngs);
    }

    if (rc == 0)
        rc = normalize_custom_lut_profiles(cat);

    file_list_free(&files);
    return rc;
}

static int find_lut_texture(const catalog *cat, const char *profile_label, int size)
{
    int i;
    for (i = 0; i < cat->lut_count; i++)
        if (strcmp(cat->lut[i].label, profile_label) == 0 && cat->lut[i].size == size)
            return i;
    return -1;
}

/* ------------------------------------------------------------------ */
/* .fxh emission                                                       */
/* ------------------------------------------------------------------ */

static void fx_items_string(char *out, size_t cap, const char **labels, int count)
{
    size_t o = 0;
    int i;
    if (cap == 0) return;
    out[o++] = '"';
    out[o] = 0;
    for (i = 0; i < count && o + 2 < cap; i++) {
        int r = snprintf(out + o, cap - o, "%s\\0", labels[i]);
        if (r < 0) break;
        o += (size_t)r;
    }
    if (o + 2 < cap) {
        out[o++] = '"';
        out[o] = 0;
    }
}

static void emit_dirt_dispatch(FILE *f, const catalog *cat)
{
    int i;
    fprintf(f, "// Screen-mapped dirt fetch uses a centered square mapping and a per-texture\n");
    fprintf(f, "// center-crop cover window over each native texture asset. The half-texel\n");
    fprintf(f, "// inset keeps linear filtering from\n");
    fprintf(f, "// bleeding across the crop boundary; an out-of-range combo index clamps to\n");
    fprintf(f, "// the last texture (presets from larger installs degrade gracefully).\n");
    fprintf(f, "float3 EFX_Catalog_DirtSample(float2 uv, uint variant)\n");
    fprintf(f, "{\n");
    fprintf(f, "    float aspect = float(BUFFER_WIDTH) / float(BUFFER_HEIGHT);\n");
    fprintf(f, "    float2 f = 0.5 + (uv - 0.5) * float2(min(aspect, 1.0), min(1.0 / aspect, 1.0));\n");
    fprintf(f, "    if (variant >= (uint)EFX_CATALOG_DIRT_COUNT) variant = (uint)EFX_CATALOG_DIRT_COUNT - 1;\n");
    fprintf(f, "    float3 result = 0.0.xxx;\n");
    for (i = 0; i < cat->dirt_count; i++) {
        const dirt_entry *e = &cat->dirt[i];
        double w = e->w, h = e->h;
        double x0 = (w > h) ? ((w - h) / 2.0) / w : 0.0;
        double y0 = (h > w) ? ((h - w) / 2.0) / h : 0.0;
        double sx = (w > h) ? h / w : 1.0;
        double sy = (h > w) ? w / h : 1.0;
        double ix = 0.5 / (w * sx), iy = 0.5 / (h * sy);
        fprintf(f, "    if (variant == %du) result = tex2Dlod(EFX_Catalog_Dirt%dS, float4(clamp(float2(%.6f, %.6f) + f * float2(%.6f, %.6f), float2(%.6f, %.6f), float2(%.6f, %.6f)), 0.0, 0.0)).rgb;\n",
                i, i, x0, y0, sx, sy, x0 + ix, y0 + iy, x0 + sx - ix, y0 + sy - iy);
    }
    fprintf(f, "    return result;\n");
    fprintf(f, "}\n\n");
}

static void emit_lut_dispatch(FILE *f, const catalog *cat)
{
    int i = 0, pi = 0;
    fprintf(f, "// 2D-arranged 3D LUT lookup: the cube's B slices are laid out as a\n");
    fprintf(f, "// ceil(sqrt(N)) grid of N x N tiles inside the per-LUT texture. Quality 0\n");
    fprintf(f, "// (Performance) uses one nearest-voxel sample of the profile's smallest\n");
    fprintf(f, "// detected tier; other qualities use two bilinear slice samples and\n");
    fprintf(f, "// interpolate along B (equivalent trilinear lookup). The quality ladder\n");
    fprintf(f, "// resolves against the tiers the tool detected for EACH profile - the\n");
    fprintf(f, "// best available cube is chosen at every tier and missing sizes clamp to\n");
    fprintf(f, "// the nearest available one, so single-size custom LUTs render at every\n");
    fprintf(f, "// quality while the built-in profiles use the 17-point / 17-linear / 33 /\n");
    fprintf(f, "// 65 sampling ladder. Per-profile tier metadata is\n");
    fprintf(f, "// emitted as EFX_CATALOG_LUT_PROFILE_<n>_TIERS / _TIER_COUNT defines and\n");
    fprintf(f, "// the EFX_CATALOG_LUT_TIER_INFO summary.\n");
    fprintf(f, "float2 EFX_Catalog_LUTUV(float2 rg, float sliceIndex, float lutSize, float sliceColumns, float2 dims)\n");
    fprintf(f, "{\n");
    fprintf(f, "    float sliceRow = floor(sliceIndex / sliceColumns);\n");
    fprintf(f, "    float sliceColumn = sliceIndex - sliceRow * sliceColumns;\n");
    fprintf(f, "    return (float2(sliceColumn, sliceRow) * lutSize + rg + 0.5) / dims;\n");
    fprintf(f, "}\n");
    fprintf(f, "float3 EFX_Catalog_LUTFetch(sampler2D tex, float2 dims, float lutSize, float sliceColumns,\n");
    fprintf(f, "                            float3 domainMin, float3 domainMax, float3 inputColor, bool nearestSample)\n");
    fprintf(f, "{\n");
    fprintf(f, "    float3 result = inputColor;\n");
    fprintf(f, "    float3 domainRange = max(domainMax - domainMin, EFX_EPSILON.xxx);\n");
    fprintf(f, "    float3 p = saturate((inputColor - domainMin) / domainRange) * (lutSize - 1.0);\n");
    fprintf(f, "    if (nearestSample)\n");
    fprintf(f, "    {\n");
    fprintf(f, "        float3 nearest = floor(p + 0.5);\n");
    fprintf(f, "        result = tex2D(tex, EFX_Catalog_LUTUV(nearest.xy, nearest.z, lutSize, sliceColumns, dims)).rgb;\n");
    fprintf(f, "    }\n");
    fprintf(f, "    else\n");
    fprintf(f, "    {\n");
    fprintf(f, "        float z0 = floor(p.z);\n");
    fprintf(f, "        float z1 = min(z0 + 1.0, lutSize - 1.0);\n");
    fprintf(f, "        float3 c0 = tex2D(tex, EFX_Catalog_LUTUV(p.xy, z0, lutSize, sliceColumns, dims)).rgb;\n");
    fprintf(f, "        float3 c1 = tex2D(tex, EFX_Catalog_LUTUV(p.xy, z1, lutSize, sliceColumns, dims)).rgb;\n");
    fprintf(f, "        result = lerp(c0, c1, p.z - z0);\n");
    fprintf(f, "    }\n");
    fprintf(f, "    return result;\n");
    fprintf(f, "}\n");
    fprintf(f, "float3 EFX_Catalog_LUTSample(float3 inputColor, uint profile, int quality, bool nearestOverride)\n");
    fprintf(f, "{\n");
    fprintf(f, "    float3 result = inputColor;\n");
    while (i < cat->lut_count) {
        /* one profile = one contiguous label group, tiers ascending by size */
        int j = i;
        while (j < cat->lut_count && strcmp(cat->lut[j].label, cat->lut[i].label) == 0) j++;
        pi++;
        fprintf(f, "    if (profile == %du) // %s\n", pi, cat->lut[i].label);
        fprintf(f, "    {\n");
        {
            /* quality 0-3 -> tier offsets {0,0,1,2} clamped to the detected
             * tier count; out-of-range quality falls back to the largest */
            static const int tier_of_quality[4] = {0, 0, 1, 2};
            int n = j - i;
            int t;
            for (t = 0; t < 4; t++) {
                int ti = i + ((tier_of_quality[t] < n) ? tier_of_quality[t] : n - 1);
                const lut_entry *e = &cat->lut[ti];
                int pointLookup = (t == 0);
                char dmn[128], dmx[128];
                snprintf(dmn, sizeof(dmn), e->builtin ? "%.1f, %.1f, %.1f" : "%.17g, %.17g, %.17g",
                         e->domain_min[0], e->domain_min[1], e->domain_min[2]);
                snprintf(dmx, sizeof(dmx), e->builtin ? "%.1f, %.1f, %.1f" : "%.17g, %.17g, %.17g",
                         e->domain_max[0], e->domain_max[1], e->domain_max[2]);
                fprintf(f, "        if (quality == %d) result = EFX_Catalog_LUTFetch(EFX_Catalog_LUT%d%s, float2(%u.0, %u.0), %d.0, %d.0, float3(%s), float3(%s), inputColor, %s);\n",
                        t, ti, pointLookup ? "P" : "L", e->pw, e->ph, e->size, e->cols, dmn, dmx,
                        pointLookup ? "true" : "nearestOverride");
            }
            {
                const lut_entry *e = &cat->lut[j - 1];
                char dmn[128], dmx[128];
                snprintf(dmn, sizeof(dmn), e->builtin ? "%.1f, %.1f, %.1f" : "%.17g, %.17g, %.17g",
                         e->domain_min[0], e->domain_min[1], e->domain_min[2]);
                snprintf(dmx, sizeof(dmx), e->builtin ? "%.1f, %.1f, %.1f" : "%.17g, %.17g, %.17g",
                         e->domain_max[0], e->domain_max[1], e->domain_max[2]);
                fprintf(f, "        if (quality < 0 || quality > 3) result = EFX_Catalog_LUTFetch(EFX_Catalog_LUT%dL, float2(%u.0, %u.0), %d.0, %d.0, float3(%s), float3(%s), inputColor, quality == 0 || nearestOverride);\n",
                        j - 1, e->pw, e->ph, e->size, e->cols, dmn, dmx);
            }
        }
        fprintf(f, "    }\n");
        i = j;
    }
    fprintf(f, "    return result; // Off or unknown profile\n");
    fprintf(f, "}\n\n");
}

/* Opt-in direct .cube sampling block: one RGBA32F texture3D per cube tier
 * (source = the .cube itself; ReShade 5.9+ parses it at effect load) plus a
 * dispatch mirroring the atlas quality ladder. Compiled out unless the
 * consumer defines EFX_LUT_DIRECT_CUBE before including this header; the
 * D3D9 exclusion is a hardware constraint (float volume textures are not
 * linearly filterable there). The emitted fetch de-scales ReShade's loader
 * transform so both storage paths serve identical table values. */
static void emit_lut_direct_block(FILE *f, const catalog *cat)
{
    int i, pi;
    fprintf(f, "// ---- opt-in direct .cube sampling path ------------------------------------\n");
    fprintf(f, "// ReShade (5.9+) parses .cube sources at effect load into RGBA32F texture3D\n");
    fprintf(f, "// data. Compile this block in by defining EFX_LUT_DIRECT_CUBE 1 in\n");
    fprintf(f, "// EchelonFX_ColorTone.fx before including this header (or via ReShade's\n");
    fprintf(f, "// global preprocessor definitions): it costs roughly 4x\n");
    fprintf(f, "// the atlas VRAM (float voxels, resident for every declared tier) and is\n");
    fprintf(f, "// unavailable on D3D9, so the RGBA8 panels remain the default storage.\n");
    fprintf(f, "// The guarded default defers to an explicitly set value.\n");
    fprintf(f, "#ifndef EFX_LUT_DIRECT_CUBE\n");
    fprintf(f, "#define EFX_LUT_DIRECT_CUBE 0\n");
    fprintf(f, "#endif\n");
    fprintf(f, "#if EFX_LUT_DIRECT_CUBE && !EFX_API_D3D9\n");
    fprintf(f, "#define EFX_CATALOG_LUT_DIRECT_AVAILABLE 1\n\n");
    for (i = 0; i < cat->lut_count; i++) {
        if (!cat->lut[i].has_cube) continue;
        fprintf(f, "texture3D EFX_Catalog_LUT%dD < source = \"%s\"; > { Width = %d; Height = %d; Depth = %d; Format = RGBA32F; };\n",
                i, cat->lut[i].source, cat->lut[i].size, cat->lut[i].size, cat->lut[i].size);
        fprintf(f, "sampler3D EFX_Catalog_LUT%dDP { Texture = EFX_Catalog_LUT%dD; MinFilter = Point;  MagFilter = Point;  AddressU = Clamp; AddressV = Clamp; AddressW = Clamp; };\n", i, i);
        fprintf(f, "sampler3D EFX_Catalog_LUT%dDL { Texture = EFX_Catalog_LUT%dD; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; AddressW = Clamp; };\n", i, i);
    }
    fprintf(f, "\n");
    fprintf(f, "// Hardware sampling of the 3D data: Point/Linear map to the same quality\n");
    fprintf(f, "// ladder as the atlas (nearest voxel at Performance, hardware trilinear\n");
    fprintf(f, "// above). The domain de-scale undoes ReShade's loader, which scales every\n");
    fprintf(f, "// parsed row into the cube's declared domain (row * range + min), so both\n");
    fprintf(f, "// storage paths serve identical table values.\n");
    fprintf(f, "float3 EFX_Catalog_LUTDirectFetch(sampler3D tex, float lutSize, float3 domainMin, float3 domainMax,\n");
    fprintf(f, "                                  float3 inputColor, bool nearestSample)\n");
    fprintf(f, "{\n");
    fprintf(f, "    float3 domainRange = max(domainMax - domainMin, EFX_EPSILON.xxx);\n");
    fprintf(f, "    float3 p = saturate((inputColor - domainMin) / domainRange) * (lutSize - 1.0);\n");
    fprintf(f, "    float3 coord = ((nearestSample ? floor(p + 0.5) : p) + 0.5) / lutSize;\n");
    fprintf(f, "    return (tex3D(tex, coord).rgb - domainMin) / domainRange;\n");
    fprintf(f, "}\n");
    fprintf(f, "float3 EFX_Catalog_LUTSampleDirect(float3 inputColor, uint profile, int quality, bool nearestOverride)\n");
    fprintf(f, "{\n");
    fprintf(f, "    float3 result = inputColor;\n");
    i = 0;
    pi = 0;
    while (i < cat->lut_count) {
        /* one profile = one contiguous label group, tiers ascending by size */
        int j = i;
        while (j < cat->lut_count && strcmp(cat->lut[j].label, cat->lut[i].label) == 0) j++;
        pi++;
        int direct_ok = 1, k;
        for (k = i; k < j; k++) if (!cat->lut[k].has_cube) direct_ok = 0;
        fprintf(f, "    if (profile == %du) // %s\n", pi, cat->lut[i].label);
        fprintf(f, "    {\n");
        if (!direct_ok) {
            fprintf(f, "        result = EFX_Catalog_LUTSample(inputColor, profile, quality, nearestOverride); // PNG-only atlas\n");
        } else {
        {
            /* quality 0-3 -> tier offsets {0,0,1,2} clamped to the detected
             * tier count; out-of-range quality falls back to the largest */
            static const int tier_of_quality[4] = {0, 0, 1, 2};
            int n = j - i;
            int t;
            for (t = 0; t < 4; t++) {
                int ti = i + ((tier_of_quality[t] < n) ? tier_of_quality[t] : n - 1);
                const lut_entry *e = &cat->lut[ti];
                int pointLookup = (t == 0);
                char dmn[128], dmx[128];
                snprintf(dmn, sizeof(dmn), e->builtin ? "%.1f, %.1f, %.1f" : "%.17g, %.17g, %.17g",
                         e->domain_min[0], e->domain_min[1], e->domain_min[2]);
                snprintf(dmx, sizeof(dmx), e->builtin ? "%.1f, %.1f, %.1f" : "%.17g, %.17g, %.17g",
                         e->domain_max[0], e->domain_max[1], e->domain_max[2]);
                fprintf(f, "        if (quality == %d) result = EFX_Catalog_LUTDirectFetch(EFX_Catalog_LUT%dD%s, %d.0, float3(%s), float3(%s), inputColor, %s);\n",
                        t, ti, pointLookup ? "P" : "L", e->size, dmn, dmx,
                        pointLookup ? "true" : "nearestOverride");
            }
            {
                const lut_entry *e = &cat->lut[j - 1];
                char dmn[128], dmx[128];
                snprintf(dmn, sizeof(dmn), e->builtin ? "%.1f, %.1f, %.1f" : "%.17g, %.17g, %.17g",
                         e->domain_min[0], e->domain_min[1], e->domain_min[2]);
                snprintf(dmx, sizeof(dmx), e->builtin ? "%.1f, %.1f, %.1f" : "%.17g, %.17g, %.17g",
                         e->domain_max[0], e->domain_max[1], e->domain_max[2]);
                fprintf(f, "        if (quality < 0 || quality > 3) result = EFX_Catalog_LUTDirectFetch(EFX_Catalog_LUT%dDL, %d.0, float3(%s), float3(%s), inputColor, quality == 0 || nearestOverride);\n",
                        j - 1, e->size, dmn, dmx);
            }
        }
        }
        fprintf(f, "    }\n");
        i = j;
    }
    fprintf(f, "    return result; // Off or unknown profile\n");
    fprintf(f, "}\n\n");
    fprintf(f, "#else\n");
    fprintf(f, "#define EFX_CATALOG_LUT_DIRECT_AVAILABLE 0\n");
    fprintf(f, "#endif\n\n");
}

static void emit_fxh_header(FILE *f, const char *title, const char *what, int shippedCount)
{
    const char *section = strcmp(title, "EchelonFX_DirtCatalog.fxh") == 0
        ? "Adaptive Lens | Dirt Texture Catalog"
        : "Color Tone | LUT Catalog";

    /* Keep generated catalog headers aligned with the EchelonFX source headers. */
    fprintf(f,
        "/*===============================================================================\n\n"
        " _____     _          _             _______  __\n"
        "| ____|___| |__   ___| | ___  _ __ |  ___\\ \\/ /\n"
        "|  _| / __| '_ \\ / _ \\ |/ _ \\| '_ \\| |_   \\  /\n"
        "| |__| (__| | | |  __/ | (_) | | | |  _|  /  \\\n"
        "|_____\\___|_| |_|\\___/|_|\\___/|_| |_|_|   /_/\\_\\\n\n"
        "MIT License\n\n"
        "Copyright (c) 2026 Numina Oneiron\n\n"
        "THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR\n"
        "IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,\n"
        "FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE\n"
        "AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER\n"
        "LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,\n"
        "OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE\n"
        "SOFTWARE.\n\n"
        "===============================================================================\n\n");
    fprintf(f, "EchelonFX | %s\n\n", section);
    fprintf(f, "%s\n\n", what);
    fprintf(f, "===============================================================================*/\n\n");
    fprintf(f,
        "/*\n"
        " * %s - GENERATED by the EchelonFX catalog generator.\n"
        " * Do not edit by hand; regenerate with the catalog tool.\n"
        " * Tool version %d.\n"
        " *\n"
        " * Stable-prefix contract: shipped combo indices 0-%d are fixed. User-added\n"
        " * entries append after that prefix (indices %d+), so adding or removing\n"
        " * supplementary files never shifts a shipped preset index. The relative\n"
        " * order of user-added entries is deterministic but is not a preset ABI.\n"
        " */\n",
        title, TOOL_VERSION, shippedCount - 1, shippedCount);
}

static void emit_fxh_dirt(FILE *f, const catalog *cat)
{
    int i;
    emit_fxh_header(f, "EchelonFX_DirtCatalog.fxh",
        "Dirt texture declarations, selector entries and sampling dispatch for the\n"
        "Adaptive Lens effect.",
        cat->dirt_count);
    fprintf(f, "#ifndef EFX_DIRT_CATALOG_FXH_INCLUDED\n");
    fprintf(f, "#define EFX_DIRT_CATALOG_FXH_INCLUDED\n\n");
    fprintf(f, "// ---- provenance (SHA-256 verified by the contract validator) --------------\n");
    for (i = 0; i < cat->dirt_count; i++)
        fprintf(f, "// dirt  %s | %s | sha256 %s | %ux%u\n",
                cat->dirt[i].label, cat->dirt[i].source, cat->dirt[i].sha, cat->dirt[i].w, cat->dirt[i].h);
    fprintf(f, "// ---------------------------------------------------------------------------\n\n");
    fprintf(f, "// ------------------------- lens dirt catalog -------------------------------\n");
    fprintf(f, "#define EFX_CATALOG_DIRT_COUNT %d\n", cat->dirt_count);
    {
        char items[8192];
        const char *labels[MAX_DIRT_TEXTURES];
        for (i = 0; i < cat->dirt_count; i++) labels[i] = cat->dirt[i].label;
        fx_items_string(items, sizeof(items), labels, cat->dirt_count);
        fprintf(f, "#define EFX_CATALOG_DIRT_ITEMS %s\n\n", items);
    }
    for (i = 0; i < cat->dirt_count; i++) {
        fprintf(f, "texture2D EFX_Catalog_Dirt%d < source = \"%s\"; > { Width = %u; Height = %u; Format = RGBA8; };\n",
                i, cat->dirt[i].source, cat->dirt[i].w, cat->dirt[i].h);
        fprintf(f, "sampler2D EFX_Catalog_Dirt%dS { Texture = EFX_Catalog_Dirt%d; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };\n", i, i);
    }
    fprintf(f, "\n");
    emit_dirt_dispatch(f, cat);
    fprintf(f, "#endif // EFX_DIRT_CATALOG_FXH_INCLUDED\n");
}

static void emit_fxh_lut(FILE *f, const catalog *cat)
{
    int i;
    emit_fxh_header(f, "EchelonFX_LUTCatalog.fxh",
        "Color-grading LUT declarations, profile entries and sampling dispatch for\n"
        "Color Tone, including the optional direct .cube sampling path.",
        LUT_STANDARD_COUNT + 1 /* Off + the builtin families = the stable shipped prefix */);
    fprintf(f, "#ifndef EFX_LUT_CATALOG_FXH_INCLUDED\n");
    fprintf(f, "#define EFX_LUT_CATALOG_FXH_INCLUDED\n\n");
    fprintf(f, "// ---- provenance (SHA-256 verified by the contract validator) --------------\n");
    for (i = 0; i < cat->lut_count; i++)
        fprintf(f, "// lut   %s | %s | sha256 %s | generated %s | gen-sha256 %s\n",
                cat->lut[i].key, cat->lut[i].source, cat->lut[i].sha,
                cat->lut[i].gen_source, cat->lut[i].gen_sha);
    fprintf(f, "// ---------------------------------------------------------------------------\n\n");
    fprintf(f, "// --------------------------- LUT catalog -----------------------------------\n");
    fprintf(f, "#define EFX_CATALOG_LUT_PROFILE_COUNT %d\n", cat->lut_profile_count);
    {
        char items[8192];
        const char *labels[MAX_LUT_TEXTURES + 1];
        int n = 0;
        labels[n++] = "Off";
        for (i = 0; i < cat->lut_count; i++) {
            if (i > 0 && strcmp(cat->lut[i].label, cat->lut[i-1].label) == 0) continue;
            labels[n++] = cat->lut[i].label;
        }
        fx_items_string(items, sizeof(items), labels, n);
        fprintf(f, "#define EFX_CATALOG_LUT_ITEMS %s\n\n", items);
    }
    /* per-profile tier metadata: the quality tiers the tool detected for
     * each profile (profile index matches the dispatch: 1 = first profile
     * after Off). Consumers use these to detect which LUT quality tiers
     * are available without parsing the dispatch. */
    {
        char info[16384];
        int o = 0, start = 0, prof = 0;
        info[0] = 0;
        while (start < cat->lut_count) {
            int j = start, k;
            char tiers[256]; /* >= MAX_LUT_TEXTURES tiers x 4 chars */
            int tp = 0;
            while (j < cat->lut_count && strcmp(cat->lut[j].label, cat->lut[start].label) == 0) j++;
            prof++;
            for (k = start; k < j; k++)
                tp += snprintf(tiers + tp, sizeof(tiers) - (size_t)tp, "%s%d", (k > start) ? "," : "", cat->lut[k].size);
            fprintf(f, "#define EFX_CATALOG_LUT_PROFILE_%d_TIER_COUNT %d\n", prof, j - start);
            fprintf(f, "#define EFX_CATALOG_LUT_PROFILE_%d_TIERS \"%s\"\n", prof, tiers);
            o += snprintf(info + o, sizeof(info) - (size_t)o, "%s%s: ", (prof > 1) ? " | " : "", cat->lut[start].label);
            for (k = start; k < j; k++)
                o += snprintf(info + o, sizeof(info) - (size_t)o, "%s%d", (k > start) ? "/" : "", cat->lut[k].size);
            start = j;
        }
        fprintf(f, "#define EFX_CATALOG_LUT_TIER_INFO \"%s\"\n\n", info);
    }
    for (i = 0; i < cat->lut_count; i++) {
        fprintf(f, "texture2D EFX_Catalog_LUT%d < source = \"%s\"; > { Width = %u; Height = %u; Format = RGBA8; };\n",
                i, cat->lut[i].gen_source, cat->lut[i].pw, cat->lut[i].ph);
        fprintf(f, "sampler2D EFX_Catalog_LUT%dP { Texture = EFX_Catalog_LUT%d; MinFilter = Point;  MagFilter = Point;  AddressU = Clamp; AddressV = Clamp; };\n", i, i);
        fprintf(f, "sampler2D EFX_Catalog_LUT%dL { Texture = EFX_Catalog_LUT%d; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };\n", i, i);
    }
    fprintf(f, "\n");
    emit_lut_dispatch(f, cat);
    emit_lut_direct_block(f, cat);
    fprintf(f, "#endif // EFX_LUT_CATALOG_FXH_INCLUDED\n");
}

/* When non-NULL, emit_fxh and cube-panel generation write into this scratch
 * directory instead of the live shader tree. */
/* Write both catalog headers; returns 0 on success. */
static int write_generated_fxh(const char *path, const catalog *cat, int is_lut)
{
    char temp[MAX_PATH_BUF];
    char reason[192];
#if defined(_WIN32)
    unsigned long pid = (unsigned long)GetCurrentProcessId();
#else
    unsigned long pid = (unsigned long)getpid();
#endif
    FILE *f;

    /* Write beside the destination, then replace it atomically. A failed or
     * interrupted generation leaves the previous valid catalog intact
     * instead of truncating it before the replacement is complete. */
    if (snprintf(temp, sizeof(temp), "%s.efx-tmp-%lu", path, pid) >= (int)sizeof(temp))
        return die_env("generated catalog path is too long: %s", path);
    f = fopen(temp, "wb");
    if (!f) return die_env("cannot create temporary catalog %s", temp);
    if (is_lut) emit_fxh_lut(f, cat);
    else emit_fxh_dirt(f, cat);
    if (ferror(f)) {
        fclose(f);
        remove(temp);
        return die_env("write failed while generating %s", path);
    }
    if (fclose(f) != 0) {
        remove(temp);
        return die_env("cannot finish generated catalog %s", path);
    }
#if defined(_WIN32)
    if (!MoveFileExA(temp, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        os_error_text(reason, sizeof(reason));
        remove(temp);
        return die_env("cannot replace generated catalog %s: %s", path, reason);
    }
#else
    if (rename(temp, path) != 0) {
        os_error_text(reason, sizeof(reason));
        remove(temp);
        return die_env("cannot replace generated catalog %s: %s", path, reason);
    }
#endif
    return 0;
}

/* When non-NULL, emit_fxh and cube-panel generation write into this scratch
 * directory instead of the live shader tree. */
static int emit_fxh(const char *root, const catalog *cat, char *dirt_path, size_t cap1, char *lut_path, size_t cap2)
{
    if (snprintf(dirt_path, cap1, "%s/%s", root, FXH_DIRT_REL) >= (int)cap1 ||
        snprintf(lut_path, cap2, "%s/%s", root, FXH_LUT_REL) >= (int)cap2)
        return die_env("generated catalog path exceeds the supported path length");
    if (g_emit_dir_override != NULL) {
        char tmp[MAX_PATH_BUF];
        const char *base;
        snprintf(tmp, sizeof(tmp), "%s", dirt_path);
        base = strrchr(tmp, '/');
        base = base ? base + 1 : tmp;
        if (snprintf(dirt_path, cap1, "%s/%s", g_emit_dir_override, base) >= (int)cap1)
            return die_env("generated dirt catalog path is too long");
        snprintf(tmp, sizeof(tmp), "%s", lut_path);
        base = strrchr(tmp, '/');
        base = base ? base + 1 : tmp;
        if (snprintf(lut_path, cap2, "%s/%s", g_emit_dir_override, base) >= (int)cap2)
            return die_env("generated LUT catalog path is too long");
    }
    if (write_generated_fxh(dirt_path, cat, 0) != 0) return 2;
    if (write_generated_fxh(lut_path, cat, 1) != 0) return 2;
    return 0;
}

/* Former-layout migration: the tool used to emit the LUT panels into
 * Textures/EchelonFX/LUTs/generated/. Since tool version 8 the panels live
 * beside their .cube sources in Textures/EchelonFX/LUTs/ itself. Remove the
 * legacy folder when it only holds duplicates of current catalog panels
 * (fully regenerable content) and report anything else - the folder may
 * hold content from an older custom install that this run cannot verify. */
static void migrate_legacy_generated(const char *root, const catalog *cat)
{
    char gen_dir[MAX_PATH_BUF], full[MAX_PATH_BUF];
    file_list files;
    int i, removed = 0, kept = 0;
    snprintf(gen_dir, sizeof(gen_dir), "%s/%s/%s", root, LUT_DIR_REL, LUT_LEGACY_GEN_SUB);
    if (scan_dir(gen_dir, ".png", &files) < 0) return; /* no legacy folder */
    for (i = 0; i < files.count; i++) {
        int j, found = 0;
        for (j = 0; j < cat->lut_count; j++) {
            const char *base = strrchr(cat->lut[j].gen_source, '/');
            if (base && strcmp(base + 1, files.names[i]) == 0) { found = 1; break; }
        }
        snprintf(full, sizeof(full), "%s/%s", gen_dir, files.names[i]);
        if (found) {
            remove(full);
            removed++;
        } else {
            kept++;
        }
    }
    file_list_free(&files);
    if (removed > 0)
        info("migrated %d legacy LUTs/generated panel(s) to the shared LUTs/ layout", removed);
    if (kept == 0) {
        rmdir(gen_dir); /* succeeds only when nothing else remains */
    } else {
        warn_line("efx_catalog: %d file(s) in the legacy %s subfolder do not belong to the current catalog "
                  "and were kept - review and remove them manually", kept, LUT_LEGACY_GEN_SUB);
    }
}

/* Report PNGs that do not match the supported atlas geometry. Valid
 * unpaired slice-grid PNGs are cataloged as PNG-only LUT profiles. */
static void warn_orphan_panels(const char *root, const catalog *cat)
{
    char lut_dir[MAX_PATH_BUF];
    file_list files;
    int i;
    snprintf(lut_dir, sizeof(lut_dir), "%s/%s", root, LUT_DIR_REL);
    if (scan_dir(lut_dir, ".png", &files) < 0) return;
    for (i = 0; i < files.count; i++) {
        int j, found = 0;
        for (j = 0; j < cat->lut_count; j++) {
            const char *base = strrchr(cat->lut[j].gen_source, '/');
            if (base && strcmp(base + 1, files.names[i]) == 0) { found = 1; break; }
        }
        if (!found)
            warn_line("efx_catalog: unrecognized PNG in LUT directory (kept, not cataloged): %s/%s",
                      LUT_DIR_REL, files.names[i]);
    }
    file_list_free(&files);
}

/* ------------------------------------------------------------------ */
/* Regeneration + freshness                                            */
/* ------------------------------------------------------------------ */

static int regenerate(const char *root, catalog *cat, char *dirt_path, size_t cap1, char *lut_path, size_t cap2)
{
    char dirt_dir[MAX_PATH_BUF], fxh_dir[MAX_PATH_BUF], *slash;
    int rc;
    snprintf(dirt_dir, sizeof(dirt_dir), "%s/%s", root, DIRT_DIR_REL);
    rc = build_dirt_catalog(dirt_dir, cat);
    if (rc != 0) return rc;
    rc = build_lut_catalog(root, cat);
    if (rc != 0) return rc;
    snprintf(fxh_dir, sizeof(fxh_dir), "%s/%s", root, FXH_DIRT_REL);
    slash = strrchr(fxh_dir, '/');
    if (slash) {
        *slash = 0;
        if (ensure_dir(fxh_dir) != 0)
            return die_env("cannot create directory for %s", FXH_DIRT_REL);
    }
    if (emit_fxh(root, cat, dirt_path, cap1, lut_path, cap2) != 0)
        return 2;
    /* mutating runs only: --check generates its headers into a scratch
     * directory and must leave the live tree untouched */
    if (g_emit_dir_override == NULL) {
        migrate_legacy_generated(root, cat);
        warn_orphan_panels(root, cat);
    }
    return 0;
}

static void print_summary(const catalog *cat)
{
    int customs = 0, tiered = 0, i, g = 0;
    for (i = 0; i < cat->lut_count; i++) if (!cat->lut[i].builtin) customs++;
    while (g < cat->lut_count) {
        int j = g;
        while (j < cat->lut_count && strcmp(cat->lut[j].label, cat->lut[g].label) == 0) j++;
        if (j - g > 1) tiered++;
        g = j;
    }
    info("{\"tool\":\"efx_catalog\",\"version\":%d,\"dirtVariants\":%d,\"lutEntries\":%d,\"customLuts\":%d,\"profiles\":%d,\"tieredProfiles\":%d}",
         TOOL_VERSION, cat->dirt_count, cat->lut_count, customs, cat->lut_profile_count, tiered);
}

/* --check snapshots only the live headers it compares. All generated cube
 * panels and optimized source-PNG expectations are written under scratch;
 * live source PNGs and runtime outputs are read-only throughout this pass. */
typedef struct {
    char   path[MAX_PATH_BUF];
    unsigned char *data;
    long long len;
} snapshot_file;

typedef struct {
    snapshot_file files[2];
    int count;
} snapshot;

static void snapshot_free(snapshot *s)
{
    int i;
    for (i = 0; i < s->count; i++) free(s->files[i].data);
    s->count = 0;
}

static void snapshot_take(const char *root, snapshot *s)
{
    s->count = 0;
    snprintf(s->files[s->count].path, MAX_PATH_BUF, "%s/%s", root, FXH_DIRT_REL);
    if (read_whole_file(s->files[s->count].path, &s->files[s->count].data, &s->files[s->count].len) == 0)
        s->count++;
    if (s->count < 2) {
        snprintf(s->files[s->count].path, MAX_PATH_BUF, "%s/%s", root, FXH_LUT_REL);
        if (read_whole_file(s->files[s->count].path, &s->files[s->count].data, &s->files[s->count].len) == 0)
            s->count++;
    }
}

/* A cube-derived panel is a managed runtime asset, not merely a header
 * reference. Compare its on-disk bytes with the deterministic panel produced
 * in scratch; otherwise a damaged or missing PNG could pass --check while the
 * generated header remained unchanged. */
static int generated_panels_match(const char *root, const catalog *cat)
{
    int i;
    char lut_dir[MAX_PATH_BUF];
    snprintf(lut_dir, sizeof(lut_dir), "%s/%s", root, LUT_DIR_REL);
    for (i = 0; i < cat->lut_count; i++) {
        char actual[MAX_PATH_BUF], expected[65];
        const char *base;
        if (!cat->lut[i].has_cube) continue;
        base = strrchr(cat->lut[i].gen_source, '/');
        base = base ? base + 1 : cat->lut[i].gen_source;
        snprintf(actual, sizeof(actual), "%s/%s", lut_dir, base);
        if (sha256_file(actual, expected) != 0 || strcmp(expected, cat->lut[i].gen_sha) != 0) {
            warn_line("efx_catalog: generated LUT panel is missing or stale: %s", actual);
            return 0;
        }
    }
    return 1;
}

/* During --check every unpaired LUT PNG, including an unrecognized PNG
 * which is deliberately not added to the selector, is optimized into scratch.
 * Compare the live copy with that expected output so the check detects work
 * the mutating generator would perform without writing to the source tree. */
static int unpaired_lut_pngs_match(const char *root, const char *scratch)
{
    char lut_dir[MAX_PATH_BUF];
    file_list pngs, cubes;
    int i, rc = 1;
    snprintf(lut_dir, sizeof(lut_dir), "%s/%s", root, LUT_DIR_REL);
    memset(&pngs, 0, sizeof(pngs));
    memset(&cubes, 0, sizeof(cubes));
    if (scan_dir(lut_dir, ".png", &pngs) < 0 || scan_dir(lut_dir, ".cube", &cubes) < 0) {
        file_list_free(&pngs); file_list_free(&cubes);
        return 0;
    }
    for (i = 0; i < pngs.count; i++) {
        char stem[MAX_NAME], cube_name[MAX_NAME], actual[MAX_PATH_BUF], expected[MAX_PATH_BUF];
        char actual_sha[65], expected_sha[65];
        char *dot;
        int k, paired = 0;
        snprintf(stem, sizeof(stem), "%s", pngs.names[i]);
        dot = strrchr(stem, '.'); if (dot) *dot = 0;
        snprintf(cube_name, sizeof(cube_name), "%s.cube", stem);
        for (k = 0; k < cubes.count; k++)
            if (ascii_casecmp(cubes.names[k], cube_name) == 0) { paired = 1; break; }
        if (paired) continue; /* generated_panels_match checks these */
        snprintf(actual, sizeof(actual), "%s/%s", lut_dir, pngs.names[i]);
        snprintf(expected, sizeof(expected), "%s/%s", scratch, pngs.names[i]);
        if (sha256_file(actual, actual_sha) != 0 ||
            sha256_file(expected, expected_sha) != 0 ||
            strcmp(actual_sha, expected_sha) != 0) {
            warn_line("efx_catalog: LUT PNG is not losslessly optimized or its expected copy is missing: %s", actual);
            rc = 0;
            break;
        }
    }
    file_list_free(&pngs); file_list_free(&cubes);
    return rc;
}

static int dirt_pngs_match(const char *root, const char *scratch)
{
    char dirt_dir[MAX_PATH_BUF], expected_dir[MAX_PATH_BUF], actual[MAX_PATH_BUF], expected[MAX_PATH_BUF];
    file_list files;
    int i, rc = 1;
    snprintf(dirt_dir, sizeof(dirt_dir), "%s/%s", root, DIRT_DIR_REL);
    snprintf(expected_dir, sizeof(expected_dir), "%s/dirt", scratch);
    if (ensure_dir(expected_dir) != 0) return 0;
    if (scan_dir(dirt_dir, ".png", &files) < 0) return 0;
    for (i = 0; i < files.count; i++) {
        char actual_sha[65], expected_sha[65];
        snprintf(actual, sizeof(actual), "%s/%s", dirt_dir, files.names[i]);
        snprintf(expected, sizeof(expected), "%s/%s", expected_dir, files.names[i]);
        if (run_texresize_png(root, "--optimize-file", actual, expected) != 0 ||
            sha256_file(actual, actual_sha) != 0 ||
            sha256_file(expected, expected_sha) != 0 ||
            strcmp(actual_sha, expected_sha) != 0) {
            warn_line("efx_catalog: dirt PNG is not losslessly optimized: %s", actual);
            rc = 0;
            break;
        }
    }
    file_list_free(&files);
    return rc;
}

static void rmtree(const char *path);

static int catalog_fresh(const char *root)
{
    snapshot before;
    catalog cat;
    char dirt_path[MAX_PATH_BUF], lut_path[MAX_PATH_BUF];
    int fresh = 1, idx, dims_stale = 0, header_stale = 0, panels_stale = 0;
    char scratch[MAX_PATH_BUF];
    char offender[MAX_NAME];

    memset(&cat, 0, sizeof(cat));
    memset(&before, 0, sizeof(before));

    /* Non-mutating companion of the resize pass: every dirt PNG must
     * already carry the standard resolution. The mutating run standardizes
     * through efx_texresize BEFORE generating (the catalog bakes the IHDR
     * dimensions in), so a deviating file means the catalog is stale even
     * when its bytes still match - reporting it here makes the harness
     * freshness gate's re-run perform the resize. */
    {
        int dims = dirt_dims_standard(root, offender, sizeof(offender));
        if (dims == 2)
            return die_env("cannot scan the lens-dirt folder %s", DIRT_DIR_REL);
        if (dims == 1) {
            dims_stale = 1;
            fresh = 0;
            warn_line("efx_catalog: dirt texture %s deviates from the %dx%d standard "
                      "(the mutating run standardizes through efx_texresize before generating)",
                      offender, g_dirt_std_w, g_dirt_std_h);
        }
    }

    /* The freshness check must be strictly non-mutating (the harness
     * freshness gate compares shader-tree mtimes against report timestamps;
     * an identical-content rewrite made every --check look like a shader
     * edit and tripped the gate). Generate into a scratch directory instead
     * of the live tree and compare against the snapshot of the on-disk
     * headers and cube-derived PNG panels into that same scratch directory;
     * no live shader or texture file is opened for writing. */
    snapshot_take(root, &before);
    snprintf(scratch, sizeof(scratch), "%s/.efx_catalog_check", root);
    if (dir_exists(scratch)) rmtree(scratch);
    if (ensure_dir(scratch) != 0) {
        snapshot_free(&before);
        return die_env("cannot create the --check scratch directory %s", scratch);
    }
    g_emit_dir_override = scratch;
    if (regenerate(root, &cat, dirt_path, sizeof(dirt_path), lut_path, sizeof(lut_path)) != 0) {
        g_emit_dir_override = NULL;
        rmtree(scratch);
        snapshot_free(&before);
        return 2;
    }
    g_emit_dir_override = NULL;
    /* both generated headers must be byte-identical to the live ones (the
     * snapshot stores the CANONICAL header paths; dirt_path/lut_path point
     * into the scratch directory after the override, so the lookup keys on
     * the canonical path while the bytes come from the scratch file) */
    {
        char canon[2][MAX_PATH_BUF];
        const char *paths[2] = {dirt_path, lut_path};
        int i;
        snprintf(canon[0], sizeof(canon[0]), "%s/%s", root, FXH_DIRT_REL);
        snprintf(canon[1], sizeof(canon[1]), "%s/%s", root, FXH_LUT_REL);
        for (i = 0; i < 2 && fresh; i++) {
            unsigned char *after = NULL;
            long long after_len = 0;
            int found = 0;
            if (read_whole_file(paths[i], &after, &after_len) == 0) {
                for (idx = 0; idx < before.count; idx++) {
                    if (strcmp(before.files[idx].path, canon[i]) == 0) {
                        const snapshot_file *fx = &before.files[idx];
                        found = 1;
                        if (!(fx->len == after_len && memcmp(after, fx->data, (size_t)after_len) == 0)) {
                            fresh = 0;
                            header_stale = 1;
                        }
                        break;
                    }
                }
                free(after);
            }
            if (!found) { fresh = 0; header_stale = 1; }
        }
    }
    if (fresh && !generated_panels_match(root, &cat)) {
        fresh = 0;
        panels_stale = 1;
    }
    if (fresh && !unpaired_lut_pngs_match(root, scratch)) {
        fresh = 0;
        panels_stale = 1;
    }
    if (fresh && !dirt_pngs_match(root, scratch)) {
        fresh = 0;
        panels_stale = 1;
    }
    /* Remove generated headers and PNGs together; the live tree was only
     * read during this check. */
    rmtree(scratch);
    if (!fresh) {
        snapshot_free(&before);
        print_summary(&cat);
        if (dims_stale && !header_stale)
            warn_line("efx_catalog: catalog is stale (dirt texture %s deviates from the %dx%d standard "
                      "- the mutating run standardizes it through efx_texresize before generating)",
                      offender, g_dirt_std_w, g_dirt_std_h);
        else if (dims_stale)
            warn_line("efx_catalog: catalog is stale (dirt resolution and generated headers differ)");
        else if (panels_stale)
            warn_line("efx_catalog: catalog is stale (a LUT or dirt PNG requires lossless optimization, or a generated LUT panel differs from its .cube source)");
        else
            warn_line("efx_catalog: catalog is stale (a generated catalog header differs)");
        return 1;
    }
    snapshot_free(&before);
    return 0;
}

/* ------------------------------------------------------------------ */
/* Self-test                                                           */
/* ------------------------------------------------------------------ */

static int make_test_png(unsigned char **out, size_t *len, uint32_t w, uint32_t h)
{
    unsigned char *px = (unsigned char *)malloc((size_t)w * h * 4);
    unsigned char *raw;
    size_t raw_len, off;
    buf_t idat, outb;
    unsigned char zhdr[2] = {0x78, 0x01};
    uint32_t ad, y;
    unsigned char adler[4], ihdr[21];
    uint32_t i;

    memset(&idat, 0, sizeof(idat));
    memset(&outb, 0, sizeof(outb));
    for (i = 0; i < w * h; i++) {
        px[i*4]   = (unsigned char)(i & 0xFF);
        px[i*4+1] = (unsigned char)((i * 7) & 0xFF);
        px[i*4+2] = (unsigned char)((i * 13) & 0xFF);
        px[i*4+3] = 255;
    }
    buf_put(&idat, zhdr, 2);
    raw_len = (size_t)h * (w * 4 + 1);
    raw = (unsigned char *)malloc(raw_len);
    for (y = 0; y < h; y++) {
        raw[(size_t)y * (w * 4 + 1)] = 0;
        memcpy(raw + (size_t)y * (w * 4 + 1) + 1, px + (size_t)y * w * 4, w * 4);
    }
    off = 0;
    while (off < raw_len) {
        size_t block = raw_len - off;
        unsigned char hdr[5];
        if (block > 65535) block = 65535;
        hdr[0] = (off + block >= raw_len) ? 1 : 0;
        hdr[1] = (unsigned char)(block & 0xFF);
        hdr[2] = (unsigned char)((block >> 8) & 0xFF);
        hdr[3] = (unsigned char)(~block & 0xFF);
        hdr[4] = (unsigned char)(((~block) >> 8) & 0xFF);
        buf_put(&idat, hdr, 5);
        buf_put(&idat, raw + off, block);
        off += block;
    }
    ad = adler32_buf(raw, raw_len);
    be32(adler, ad);
    buf_put(&idat, adler, 4);
    free(raw);
    free(px);

    memset(ihdr, 0, sizeof(ihdr));
    be32(ihdr, 13);
    memcpy(ihdr + 4, "IHDR", 4);
    be32(ihdr + 8, w);
    be32(ihdr + 12, h);
    ihdr[16] = 8; ihdr[17] = 6;
    buf_put(&outb, PNG_SIG, 8);
    png_append_chunk(&outb, "IHDR", ihdr + 8, 13);
    png_append_chunk(&outb, "IDAT", idat.d, idat.len);
    png_append_chunk(&outb, "IEND", NULL, 0);
    free(idat.d);
    *out = outb.d;
    *len = outb.len;
    return 0;
}

static int make_test_cube(char **out, size_t *len, int n)
{
    size_t cap = 4096 + (size_t)n * n * n * 48;
    char *s = (char *)malloc(cap);
    size_t o = 0;
    int b, g, r;
    o += (size_t)snprintf(s + o, cap - o, "# self-test cube\nTITLE \"Self Test\"\nLUT_3D_SIZE %d\n", n);
    for (b = 0; b < n; b++)
        for (g = 0; g < n; g++)
            for (r = 0; r < n; r++)
                o += (size_t)snprintf(s + o, cap - o, "%.6f %.6f %.6f\n",
                                      (double)r / (n - 1), (double)g / (n - 1), (double)b / (n - 1));
    *out = s;
    *len = o;
    return 0;
}

/* Best-effort recursive removal of a directory tree (self-test fixture
 * cleanup). Portable: Win32 API on Windows, POSIX dirent elsewhere. */
static void rmtree(const char *path)
{
#if defined(_WIN32)
    char pattern[MAX_PATH_BUF];
    WIN32_FIND_DATAA fd;
    HANDLE h;
    snprintf(pattern, sizeof(pattern), "%s\\*", path);
    h = FindFirstFileA(pattern, &fd);
    if (h == INVALID_HANDLE_VALUE) { remove(path); return; }
    do {
        char full[MAX_PATH_BUF];
        if (strcmp(fd.cFileName, ".") == 0 || strcmp(fd.cFileName, "..") == 0) continue;
        snprintf(full, sizeof(full), "%s\\%s", path, fd.cFileName);
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) rmtree(full);
        else remove(full);
    } while (FindNextFileA(h, &fd));
    FindClose(h);
    RemoveDirectoryA(path);
#else
    DIR *d = opendir(path);
    struct dirent *ent;
    char full[MAX_PATH_BUF];
    if (d) {
        while ((ent = readdir(d)) != NULL) {
            struct stat st;
            if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
            snprintf(full, sizeof(full), "%s/%s", path, ent->d_name);
            if (stat(full, &st) == 0 && S_ISDIR(st.st_mode)) rmtree(full);
            else remove(full);
        }
        closedir(d);
    }
    rmdir(path);
#endif
}

static int run_self_test(void)
{
    int failures = 0, checks = 0;
    catalog *test_cat = (catalog *)malloc(sizeof(catalog));
    char root[MAX_PATH_BUF];
    char dirt_dir[MAX_PATH_BUF], lut_dir[MAX_PATH_BUF];

#define CHECK(cond, msg) do { \
        (checks)++; \
        if (!(cond)) { (failures)++; printf("FAIL: %s\n", (msg)); } \
    } while (0)

    /* The fixtures are small 61x37 PNGs: run the oracles against a matching
     * dirt resolution standard so the --check dims gate accepts them (the
     * production 1920x1080 standard is exercised by the companion-tool
     * checks below and by real runs). */
    g_dirt_std_w = 61;
    g_dirt_std_h = 37;

    /* The catalog model contains fixed-capacity arrays for all discovered
     * textures and LUT metadata. Reuse one heap workspace across this
     * sequential fixture suite instead of reserving several copies in the
     * Windows 1 MiB default thread stack. */
    if (!test_cat) {
        warn_line("self-test: cannot allocate catalog workspace");
        return 2;
    }
    memset(test_cat, 0, sizeof(*test_cat));

    snprintf(root, sizeof(root), ".efx_catalog_selftest");
    snprintf(dirt_dir, sizeof(dirt_dir), "%s/Textures/EchelonFX/LensDirt", root);
    snprintf(lut_dir, sizeof(lut_dir), "%s/Textures/EchelonFX/LUTs", root);

    rmtree(root); /* best-effort pre-clean (portable, all platforms) */
    if (ensure_dir(dirt_dir) != 0 || ensure_dir(lut_dir) != 0) {
        warn_line("self-test: cannot create fixture dirs");
        free(test_cat);
        return 2;
    }

    /* 1. PNG encode + IHDR round trip */
    {
        unsigned char *png;
        size_t len;
        uint32_t w = 0, h = 0;
        char p[MAX_PATH_BUF];
        int i;
        make_test_png(&png, &len, 61, 37);
        snprintf(p, sizeof(p), "%s/%s", dirt_dir, DIRT_STANDARD[0]);
        write_whole_file(p, png, len);
        CHECK(png_read_ihdr(p, &w, &h) == 0 && w == 61 && h == 37, "IHDR round trip (61x37)");
        for (i = 1; i < DIRT_STANDARD_COUNT; i++) {
            snprintf(p, sizeof(p), "%s/%s", dirt_dir, DIRT_STANDARD[i]);
            write_whole_file(p, png, len);
        }
        snprintf(p, sizeof(p), "%s/User Added Overlay.png", dirt_dir);
        write_whole_file(p, png, len);
        free(png);
    }
    /* 2. standard cubes + a custom one */
    {
        int p, s;
        for (p = 0; p < LUT_STANDARD_COUNT; p++) {
            static const int sizes[3] = {17, 33, 65};
            for (s = 0; s < 3; s++) {
                char *cube;
                size_t len;
                char f[MAX_PATH_BUF];
                make_test_cube(&cube, &len, sizes[s]);
                snprintf(f, sizeof(f), "%s/%s", lut_dir, LUT_PROFILE_STEM[p][s]);
                write_whole_file(f, (const unsigned char *)cube, len);
                free(cube);
            }
        }
        {
            char *cube;
            size_t len;
            char f[MAX_PATH_BUF];
            make_test_cube(&cube, &len, 9);
            snprintf(f, sizeof(f), "%s/My Studio Look.cube", lut_dir);
            write_whole_file(f, (const unsigned char *)cube, len);
            free(cube);
        }
        {   /* tiered custom family: three size-suffixed cubes -> ONE profile */
            static const char *tier_names[3] = { "Tiered Look_17.cube", "Tiered Look_33.cube", "Tiered Look_65.cube" };
            static const int tier_sizes[3] = {17, 33, 65};
            int t2;
            for (t2 = 0; t2 < 3; t2++) {
                char *cube;
                size_t len;
                char f[MAX_PATH_BUF];
                make_test_cube(&cube, &len, tier_sizes[t2]);
                snprintf(f, sizeof(f), "%s/%s", lut_dir, tier_names[t2]);
                write_whole_file(f, (const unsigned char *)cube, len);
                free(cube);
            }
        }
        {   /* mixed-format profile: CUBE tier plus a separate PNG tier */
            char *cube;
            size_t len;
            char f[MAX_PATH_BUF];
            make_test_cube(&cube, &len, 17);
            snprintf(f, sizeof(f), "%s/Mixed Family_17.cube", lut_dir);
            write_whole_file(f, (const unsigned char *)cube, len);
            free(cube);
        }
        {   /* single-tier family: suffix present, one detected tier */
            char *cube;
            size_t len;
            char f[MAX_PATH_BUF];
            make_test_cube(&cube, &len, 33);
            snprintf(f, sizeof(f), "%s/Solo Tier_33.cube", lut_dir);
            write_whole_file(f, (const unsigned char *)cube, len);
            free(cube);
        }
    }
    /* --check now verifies that dirt PNGs are already losslessly optimized.
     * The production entry point performs this pass before regenerate(); mirror
     * that ordering here so the fixture's first freshness assertion is valid. */
    {
        char texresize[MAX_PATH_BUF];
        if (locate_texresize(root, texresize, sizeof(texresize)))
            CHECK(standardize_dirt_textures(root) == 0,
                  "self-test standardizes and losslessly optimizes dirt fixtures before catalog generation");
        else
            CHECK(0, "self-test requires the paired efx_texresize executable");
    }
    /* 3. regenerate + inspect (only assert the catalog when generation worked) */
    {
        char fxh[MAX_PATH_BUF], lfxh[MAX_PATH_BUF];
        int generated = (regenerate(root, test_cat, fxh, sizeof(fxh), lfxh, sizeof(lfxh)) == 0);
        CHECK(generated, "regenerate succeeds");
        if (generated) {
            unsigned char *fxh_data;
            long long fxh_len;
            CHECK(test_cat->dirt_count == DIRT_STANDARD_COUNT + 1, "dirt count = 4 standard + 1 user");
            CHECK(strcmp(test_cat->dirt[0].label, "Cosmic Dirty Lens Flare Overlay") == 0, "stable dirt index 0");
            CHECK(strcmp(test_cat->dirt[4].label, "User Added Overlay") == 0, "user file appended after the stable prefix");
            CHECK(test_cat->lut_profile_count == 1 + LUT_STANDARD_COUNT + 4, "profile count = Off + 3 builtin + 4 custom families");
            CHECK(find_lut_texture(test_cat, "Warm Film-Inspired", 17) == 0, "Warm Film 17 texture index 0");
            CHECK(find_lut_texture(test_cat, "Cool Cinema", 33) == 4, "Cool Cinema 33 texture index 4");
            CHECK(test_cat->lut_count == 9 + 1 + 1 + 1 + 3, "texture count = 9 builtin + 1 mixed + 1 suffixless + 1 single + 3 tiers");
            CHECK(strcmp(test_cat->lut[9].label, "Custom: Mixed Family") == 0 && test_cat->lut[9].size == 17 &&
                  test_cat->lut[9].has_cube,
                  "mixed-format family starts with its CUBE tier");
            CHECK(strcmp(test_cat->lut[10].label, "Custom: My Studio Look") == 0 && test_cat->lut[10].size == 9,
                  "suffixless custom keeps its single-tier entry");
            CHECK(strcmp(test_cat->lut[11].label, "Custom: Solo Tier") == 0 && test_cat->lut[11].size == 33,
                  "size-suffixed single-tier custom groups under its family");
            CHECK(strcmp(test_cat->lut[12].label, "Custom: Tiered Look") == 0 && test_cat->lut[12].size == 17 &&
                  strcmp(test_cat->lut[13].label, "Custom: Tiered Look") == 0 && test_cat->lut[13].size == 33 &&
                  strcmp(test_cat->lut[14].label, "Custom: Tiered Look") == 0 && test_cat->lut[14].size == 65,
                  "tiered family merges into ONE profile with ascending tiers");
            CHECK(read_whole_file(fxh, &fxh_data, &fxh_len) == 0, "dirt fxh written");
            CHECK(fxh_data && strstr((const char *)fxh_data, "EchelonFX | Adaptive Lens | Dirt Texture Catalog") != NULL,
                  "dirt catalog uses the standard EchelonFX header template");
            CHECK(fxh_data && strstr((const char *)fxh_data, "MIT License") != NULL,
                  "dirt catalog preserves the MIT license header");
            CHECK(fxh_data && strstr((const char *)fxh_data, "#define EFX_CATALOG_DIRT_COUNT 5") != NULL, "dirt fxh count define");
            CHECK(fxh_data && strstr((const char *)fxh_data, "EchelonFX/LensDirt/User Added Overlay.png") != NULL, "dirt fxh user dirt source");
            {
                int source_index;
                for (source_index = 0; source_index < test_cat->dirt_count; source_index++) {
                    char expected_source[768];
                    snprintf(expected_source, sizeof(expected_source), "source = \"%s\"", test_cat->dirt[source_index].source);
                    CHECK(fxh_data && strstr((const char *)fxh_data, expected_source) != NULL,
                          "every discovered dirt PNG has a texture declaration");
                }
            }
            free(fxh_data);
            CHECK(read_whole_file(lfxh, &fxh_data, &fxh_len) == 0, "lut fxh written");
            CHECK(fxh_data && strstr((const char *)fxh_data, "EchelonFX | Color Tone | LUT Catalog") != NULL,
                  "LUT catalog uses the standard EchelonFX header template");
            CHECK(fxh_data && strstr((const char *)fxh_data, "MIT License") != NULL,
                  "LUT catalog preserves the MIT license header");
            CHECK(fxh_data && strstr((const char *)fxh_data, "Custom: My Studio Look") != NULL, "lut fxh custom LUT label");
            {
                int source_index;
                for (source_index = 0; source_index < test_cat->lut_count; source_index++) {
                    char expected_panel[768];
                    snprintf(expected_panel, sizeof(expected_panel), "source = \"%s\"", test_cat->lut[source_index].gen_source);
                    CHECK(fxh_data && strstr((const char *)fxh_data, expected_panel) != NULL,
                          "every discovered CUBE or valid PNG atlas has a catalog texture declaration");
                }
            }
            CHECK(fxh_data && strstr((const char *)fxh_data, "source = \"EchelonFX/LUTs/EFX_FilmWarm_17.png\"") != NULL, "lut fxh panel source (beside the cube)");
            CHECK(fxh_data && strstr((const char *)fxh_data,
                  "\"Off\\0Warm Film-Inspired\\0Cool Cinema\\0Soft Neutral\\0Custom: Mixed Family\\0Custom: My Studio Look\\0Custom: Solo Tier\\0Custom: Tiered Look\\0\"") != NULL,
                  "tiered family occupies ONE menu position (no per-size entries)");
            CHECK(fxh_data && strstr((const char *)fxh_data, "Custom: Tiered Look_17") == NULL,
                  "per-size custom labels are gone");
            CHECK(fxh_data && strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_PROFILE_4_TIER_COUNT 1") != NULL &&
                  strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_PROFILE_4_TIERS \"17\"") != NULL,
                  "mixed-format profile starts with its detected CUBE tier");
            CHECK(fxh_data && strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_PROFILE_5_TIERS \"9\"") != NULL,
                  "suffixless custom exposes its single detected tier");
            CHECK(fxh_data && strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_PROFILE_6_TIERS \"33\"") != NULL,
                  "single-tier family exposes its detected size");
            CHECK(fxh_data && strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_PROFILE_7_TIER_COUNT 3") != NULL &&
                  strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_PROFILE_7_TIERS \"17,33,65\"") != NULL,
                  "tiered family exposes the full detected ladder");
            CHECK(fxh_data && strstr((const char *)fxh_data, "Custom: Tiered Look: 17/33/65") != NULL,
                  "EFX_CATALOG_LUT_TIER_INFO summarizes every profile's tiers");
            CHECK(fxh_data && strstr((const char *)fxh_data, "if (profile == 7u) // Custom: Tiered Look") != NULL &&
                  strstr((const char *)fxh_data, "EFX_Catalog_LUT12P") != NULL &&
                  strstr((const char *)fxh_data, "EFX_Catalog_LUT14L") != NULL,
                  "tiered profile dispatches across its detected tiers");
            /* v8: opt-in direct .cube block (emitted, gated, default off) */
            CHECK(read_whole_file(lfxh, &fxh_data, &fxh_len) == 0, "lut fxh reread");
            CHECK(fxh_data && strstr((const char *)fxh_data, "#ifndef EFX_LUT_DIRECT_CUBE") != NULL &&
                  strstr((const char *)fxh_data, "#define EFX_LUT_DIRECT_CUBE 0") != NULL,
                  "direct block guard defines a deferred default (external value wins)");
            CHECK(fxh_data && strstr((const char *)fxh_data, "#if EFX_LUT_DIRECT_CUBE && !EFX_API_D3D9") != NULL,
                  "direct block gated on the opt-in define and the D3D9 exclusion");
            CHECK(fxh_data && strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_DIRECT_AVAILABLE 0") != NULL,
                  "availability macro defaults to 0");
            CHECK(fxh_data && strstr((const char *)fxh_data,
                  "texture3D EFX_Catalog_LUT0D < source = \"EchelonFX/LUTs/EFX_FilmWarm_17.cube\"; > { Width = 17; Height = 17; Depth = 17; Format = RGBA32F; };") != NULL,
                  "direct path declares an RGBA32F texture3D per cube source");
            CHECK(fxh_data && strstr((const char *)fxh_data, "sampler3D EFX_Catalog_LUT0DP") != NULL &&
                  strstr((const char *)fxh_data, "sampler3D EFX_Catalog_LUT0DL") != NULL,
                  "direct path declares point/linear sampler3D pairs");
            CHECK(fxh_data && strstr((const char *)fxh_data, "float3 EFX_Catalog_LUTSample(float3 inputColor, uint profile, int quality, bool nearestOverride)") != NULL &&
                  strstr((const char *)fxh_data, "float3 EFX_Catalog_LUTSampleDirect(float3 inputColor, uint profile, int quality, bool nearestOverride)") != NULL &&
                  strstr((const char *)fxh_data, "inputColor, nearestOverride") != NULL &&
                  strstr((const char *)fxh_data, "tex3D(tex, coord)") != NULL,
                  "direct path dispatch mirrors the atlas ladder over tex3D");
            {
                file_list all_cubes;
                memset(&all_cubes, 0, sizeof(all_cubes));
                int cube_scan = scan_dir(lut_dir, ".cube", &all_cubes);
                CHECK(cube_scan >= 0 && all_cubes.count == test_cat->lut_count,
                      "every synthetic CUBE source has one generated catalog texture entry");
                if (cube_scan >= 0) {
                    int cube_index;
                    for (cube_index = 0; cube_index < all_cubes.count; cube_index++) {
                        char cube_rel[512], cube_source[768], panel_path[MAX_PATH_BUF], panel_sha[65];
                        int entry_index = -1, k, panel_cols = 0, panel_rows = 0;
                        uint32_t panel_w = 0, panel_h = 0, want_w = 0, want_h = 0;
                        snprintf(cube_rel, sizeof(cube_rel), "EchelonFX/LUTs/%s", all_cubes.names[cube_index]);
                        snprintf(cube_source, sizeof(cube_source), "source = \"%s\"", cube_rel);
                        CHECK(fxh_data && strstr((const char *)fxh_data, cube_source) != NULL,
                              "direct-cube catalog declares every CUBE source, including custom families");
                        for (k = 0; k < test_cat->lut_count; k++)
                            if (test_cat->lut[k].has_cube && strcmp(test_cat->lut[k].source, cube_rel) == 0) {
                                entry_index = k;
                                break;
                            }
                        CHECK(entry_index >= 0,
                              "each CUBE source maps to a generated LUT catalog entry");
                        if (entry_index >= 0) {
                            snprintf(panel_path, sizeof(panel_path), "%s", test_cat->lut[entry_index].gen_path);
                            panel_dims(test_cat->lut[entry_index].size, &want_w, &want_h, &panel_cols, &panel_rows);
                            CHECK(file_exists(panel_path) == 1 &&
                                  png_read_ihdr(panel_path, &panel_w, &panel_h) == 0 &&
                                  panel_w == want_w && panel_h == want_h,
                                  "every CUBE emits a correctly-sized PNG slice-grid panel");
                            CHECK(sha256_file(panel_path, panel_sha) == 0 &&
                                  strcmp(panel_sha, test_cat->lut[entry_index].gen_sha) == 0,
                                  "every CUBE panel is losslessly optimized before catalog hashing");
                        }
                    }
                    file_list_free(&all_cubes);
                }
            }
            free(fxh_data);
            {
                const char stale[] = "stale catalog output must be replaced";
                unsigned char *dirt_after = NULL, *lut_after = NULL;
                long long dirt_after_len = 0, lut_after_len = 0;
                CHECK(write_whole_file(fxh, (const unsigned char *)stale, sizeof(stale) - 1) == 0 &&
                      write_whole_file(lfxh, (const unsigned char *)stale, sizeof(stale) - 1) == 0,
                      "stale catalog sentinels can be written before overwrite test");
                CHECK(regenerate(root, test_cat, fxh, sizeof(fxh), lfxh, sizeof(lfxh)) == 0,
                      "regeneration replaces both pre-existing catalog files");
                CHECK(read_whole_file(fxh, &dirt_after, &dirt_after_len) == 0 &&
                      strstr((const char *)dirt_after, "EchelonFX | Adaptive Lens | Dirt Texture Catalog") != NULL &&
                      strstr((const char *)dirt_after, stale) == NULL,
                      "dirt catalog overwrite removes stale content and writes the current header");
                CHECK(read_whole_file(lfxh, &lut_after, &lut_after_len) == 0 &&
                      strstr((const char *)lut_after, "EchelonFX | Color Tone | LUT Catalog") != NULL &&
                      strstr((const char *)lut_after, stale) == NULL,
                      "LUT catalog overwrite removes stale content and writes the current header");
                free(dirt_after);
                free(lut_after);
            }
            {
                uint32_t pw, ph, w = 0, h = 0;
                int c, r;
                char p[MAX_PATH_BUF];
                panel_dims(33, &pw, &ph, &c, &r);
                snprintf(p, sizeof(p), "%s/EFX_CoolCinema_33.png", lut_dir);
                CHECK(png_read_ihdr(p, &w, &h) == 0 && w == pw && h == ph, "generated 33-cube panel dims");
                {
                    unsigned char *original = NULL, *after = NULL;
                    long long original_len = 0, after_len = 0;
                    if (read_whole_file(p, &original, &original_len) == 0 && original_len > 32) {
                        original[original_len / 2] ^= 0x01;
                        CHECK(write_whole_file(p, original, (size_t)original_len) == 0,
                              "corrupt generated panel fixture written");
                        CHECK(catalog_fresh(root) == 1,
                              "check-mode detects generated panel mismatch against its cube");
                        CHECK(read_whole_file(p, &after, &after_len) == 0 &&
                              after_len == original_len && memcmp(after, original, (size_t)original_len) == 0,
                              "check-mode leaves corrupted generated panel bytes untouched");
                        free(after); after = NULL;
                        CHECK(regenerate(root, test_cat, fxh, sizeof(fxh), lfxh, sizeof(lfxh)) == 0,
                              "mutating regeneration repairs generated panel");
                        CHECK(catalog_fresh(root) == 0,
                              "repaired generated panel passes freshness check");
                    } else {
                        CHECK(0, "generated panel fixture can be read for corruption test");
                    }
                    free(original);
                    free(after);
                }
            }
            CHECK(catalog_fresh(root) == 0, "check-mode fresh on unchanged tree");
            {   /* v16: PNG-only atlases and their quality tiers become catalog entries. */
                static const int png_tier_sizes[3] = {17, 33, 65};
                char tier_paths[3][MAX_PATH_BUF];
                uint32_t pw, ph;
                int cols, rows, tier_index;
                unsigned char *png = NULL;
                size_t png_len = 0, original_png_len = 0, unknown_len = 0;
                char p_png[MAX_PATH_BUF], p_mixed[MAX_PATH_BUF], p_unknown[MAX_PATH_BUF], out_dirt[MAX_PATH_BUF], out_lut[MAX_PATH_BUF];
                panel_dims(17, &pw, &ph, &cols, &rows);
                make_test_png(&png, &png_len, pw, ph);
                original_png_len = png_len;
                snprintf(p_png, sizeof(p_png), "%s/PNGOnly_17.png", lut_dir);
                write_whole_file(p_png, png, png_len);
                free(png);
                panel_dims(33, &pw, &ph, &cols, &rows);
                make_test_png(&png, &png_len, pw, ph);
                snprintf(p_mixed, sizeof(p_mixed), "%s/Mixed Family_33.png", lut_dir);
                write_whole_file(p_mixed, png, png_len);
                free(png);
                for (tier_index = 0; tier_index < 3; tier_index++) {
                    panel_dims(png_tier_sizes[tier_index], &pw, &ph, &cols, &rows);
                    make_test_png(&png, &png_len, pw, ph);
                    snprintf(tier_paths[tier_index], sizeof(tier_paths[tier_index]),
                             "%s/Tiered PNG_%d.png", lut_dir, png_tier_sizes[tier_index]);
                    write_whole_file(tier_paths[tier_index], png, png_len);
                    free(png);
                }
                make_test_png(&png, &unknown_len, 10, 10); /* valid PNG, not an atlas geometry */
                snprintf(p_unknown, sizeof(p_unknown), "%s/Unlisted Artwork.png", lut_dir);
                write_whole_file(p_unknown, png, unknown_len);
                free(png);
                if (regenerate(root, test_cat, out_dirt, sizeof(out_dirt), out_lut, sizeof(out_lut)) == 0 &&
                    read_whole_file(out_lut, &fxh_data, &fxh_len) == 0) {
                    CHECK(strstr((const char *)fxh_data, "Custom: PNGOnly") != NULL,
                          "valid PNG-only atlas is appended to LUT selector");
                    CHECK(strstr((const char *)fxh_data, "EchelonFX/LUTs/PNGOnly_17.png") != NULL,
                          "PNG-only atlas is referenced by generated header");
                    CHECK(strstr((const char *)fxh_data, "Custom: Mixed Family") != NULL &&
                          strstr((const char *)fxh_data, "EchelonFX/LUTs/Mixed Family_17.png") != NULL &&
                          strstr((const char *)fxh_data, "EchelonFX/LUTs/Mixed Family_33.png") != NULL,
                          "CUBE and PNG tiers share one mixed-format LUT profile");
                    CHECK(strstr((const char *)fxh_data, "Custom: Tiered PNG") != NULL &&
                          strstr((const char *)fxh_data, "EchelonFX/LUTs/Tiered PNG_17.png") != NULL &&
                          strstr((const char *)fxh_data, "EchelonFX/LUTs/Tiered PNG_33.png") != NULL &&
                          strstr((const char *)fxh_data, "EchelonFX/LUTs/Tiered PNG_65.png") != NULL,
                          "all PNG quality tiers of one LUT family are referenced by the generated selector header");
                } else CHECK(0, "PNG-only atlas and tier-family regeneration succeeds");
                CHECK(test_cat->lut_count == 20,
                      "mixed CUBE/PNG family plus PNG-only families contribute six LUT textures");
                CHECK(strcmp(test_cat->lut[9].label, "Custom: Mixed Family") == 0 &&
                      test_cat->lut[9].size == 17 && test_cat->lut[9].has_cube &&
                      strcmp(test_cat->lut[10].label, "Custom: Mixed Family") == 0 &&
                      test_cat->lut[10].size == 33 && !test_cat->lut[10].has_cube,
                      "CUBE and PNG tiers merge into one ascending mixed-format profile");
                CHECK(strcmp(test_cat->lut[12].label, "Custom: PNGOnly") == 0 &&
                      strcmp(test_cat->lut[17].label, "Custom: Tiered PNG") == 0 &&
                      test_cat->lut[17].size == 17 && strcmp(test_cat->lut[18].label, "Custom: Tiered PNG") == 0 &&
                      test_cat->lut[18].size == 33 && strcmp(test_cat->lut[19].label, "Custom: Tiered PNG") == 0 &&
                      test_cat->lut[19].size == 65,
                      "PNG-only families remain grouped with their available tiers in ascending order");
                CHECK(test_cat->lut_profile_count == 10,
                      "mixed-format tiers add one profile rather than separate CUBE and PNG profiles");
                {
                    const char *direct_block = strstr((const char *)fxh_data, "float3 EFX_Catalog_LUTSampleDirect(");
                    const char *mixed_profile = direct_block
                        ? strstr(direct_block, "if (profile == 4u) // Custom: Mixed Family") : NULL;
                    const char *mixed_fallback = mixed_profile
                        ? strstr(mixed_profile, "result = EFX_Catalog_LUTSample(inputColor, profile, quality, nearestOverride); // PNG-only atlas")
                        : NULL;
                    const char *next_profile = mixed_profile
                        ? strstr(mixed_profile + 1, "if (profile == ") : NULL;
                    CHECK(direct_block && mixed_profile && mixed_fallback
                          && (!next_profile || mixed_fallback < next_profile),
                          "mixed-format direct profile falls back to the atlas sampler when one tier is PNG-only");
                    CHECK(strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_PROFILE_4_TIER_COUNT 2") != NULL &&
                          strstr((const char *)fxh_data, "#define EFX_CATALOG_LUT_PROFILE_4_TIERS \"17,33\"") != NULL,
                          "mixed-format profile exposes both detected quality tiers");
                }
                free(fxh_data);
                fxh_data = NULL;
                {
                    unsigned char *optimized = NULL;
                    long long optimized_len = 0;
                    CHECK(read_whole_file(p_png, &optimized, &optimized_len) == 0 &&
                          optimized_len > 0 && (size_t)optimized_len < original_png_len,
                          "PNG-only LUT source is optimized in place before catalog hashing");
                    free(optimized);
                    optimized = NULL;
                    optimized_len = 0;
                    CHECK(read_whole_file(p_unknown, &optimized, &optimized_len) == 0 &&
                          optimized_len > 0 && (size_t)optimized_len < unknown_len,
                          "unrecognized LUT PNG is still optimized but not cataloged");
                    free(optimized);
                    if (read_whole_file(out_lut, &fxh_data, &fxh_len) == 0) {
                        CHECK(strstr((const char *)fxh_data, "Unlisted Artwork") == NULL,
                              "unrecognized PNG is kept out of the LUT selector");
                        free(fxh_data); fxh_data = NULL;
                    } else CHECK(0, "generated LUT catalog can be re-read for orphan check");
                }
                CHECK(catalog_fresh(root) == 0 && file_exists(p_png) == 1,
                      "check-mode preserves optimized PNG-only LUT tiers and validates their catalog");
                remove(p_png);
                remove(p_mixed);
                remove(p_unknown);
                for (tier_index = 0; tier_index < 3; tier_index++) remove(tier_paths[tier_index]);
                {
                    char dirt_source[MAX_PATH_BUF], before_sha[65], after_sha[65];
                    unsigned char *bad = NULL;
                    size_t bad_len = 0;
                    snprintf(dirt_source, sizeof(dirt_source), "%s/%s", dirt_dir, DIRT_STANDARD[0]);
                    sha256_file(dirt_source, before_sha);
                    CHECK(preflight_required_sources(root) == 0,
                          "source preflight validates all dirt and unpaired LUT PNGs before mutation");
                    sha256_file(dirt_source, after_sha);
                    CHECK(strcmp(before_sha, after_sha) == 0,
                          "source preflight never mutates a dirt PNG");
                    make_test_png(&bad, &bad_len, 10, 10);
                    if (bad_len > 36) bad[bad_len - 5] ^= 1u; /* corrupt the IEND chunk type */
                    snprintf(p_unknown, sizeof(p_unknown), "%s/Broken PNG.png", lut_dir);
                    write_whole_file(p_unknown, bad, bad_len);
                    free(bad);
                    CHECK(preflight_required_sources(root) != 0,
                          "source preflight rejects a corrupt unpaired LUT PNG before resizing dirt");
                    sha256_file(dirt_source, after_sha);
                    CHECK(strcmp(before_sha, after_sha) == 0,
                          "failed source preflight leaves dirt textures untouched");
                    remove(p_unknown);
                }
                {
                    unsigned char *duplicate_png = NULL;
                    size_t duplicate_len = 0;
                    char duplicate_path[MAX_PATH_BUF];
                    char dirt_source[MAX_PATH_BUF], before_sha[65], after_sha[65];
                    uint32_t pw, ph;
                    int cols, rows;
                    panel_dims(17, &pw, &ph, &cols, &rows);
                    make_test_png(&duplicate_png, &duplicate_len, pw, ph);
                    snprintf(duplicate_path, sizeof(duplicate_path), "%s/Mixed Family_017.png", lut_dir);
                    write_whole_file(duplicate_path, duplicate_png, duplicate_len);
                    free(duplicate_png);
                    snprintf(dirt_source, sizeof(dirt_source), "%s/%s", dirt_dir, DIRT_STANDARD[0]);
                    sha256_file(dirt_source, before_sha);
                    CHECK(preflight_required_sources(root) != 0,
                          "preflight rejects duplicate family/size tiers across CUBE and PNG sources");
                    sha256_file(dirt_source, after_sha);
                    CHECK(strcmp(before_sha, after_sha) == 0,
                          "cross-format duplicate rejection happens before any dirt resize");
                    remove(duplicate_path);
                }
                CHECK(regenerate(root, test_cat, out_dirt, sizeof(out_dirt), out_lut, sizeof(out_lut)) == 0,
                      "removing PNG-only atlases restores original catalog");
            }
            {   /* v9: a dirt PNG deviating from the resolution standard must
                 * read as stale in --check (the mutating run standardizes it
                 * through efx_texresize before generating) */
                unsigned char *png;
                size_t len;
                char p[MAX_PATH_BUF];
                make_test_png(&png, &len, 64, 40);
                snprintf(p, sizeof(p), "%s/Nonstandard Overlay.png", dirt_dir);
                write_whole_file(p, png, len);
                free(png);
                CHECK(catalog_fresh(root) == 1, "non-standard dirt resolution is stale in --check");
                snprintf(p, sizeof(p), "%s/Nonstandard Overlay.png", dirt_dir);
                remove(p);
                CHECK(catalog_fresh(root) == 0, "restored tree is fresh again");
            }
            {   /* v9: companion resize pass. When the sibling efx_texresize
                 * binary exists next to this test binary (the shipping and
                 * build layouts always place the two tools together), the
                 * fixtures already match the overridden standard, so the
                 * resize pass must be a successful no-op. */
                char tex[MAX_PATH_BUF];
                if (locate_texresize(root, tex, sizeof(tex)))
                    CHECK(standardize_dirt_textures(root) == 0, "companion resize pass succeeds (fixtures already standard)");
                else
                    printf("SKIP: companion resize pass (efx_texresize not found beside the test binary)\n");
            }
            {
                char d2[MAX_PATH_BUF], l2[MAX_PATH_BUF];
                unsigned char *a = NULL, *b = NULL;
                long long la = 0, lb = 0;
                read_whole_file(fxh, &a, &la);
                if (regenerate(root, test_cat, d2, sizeof(d2), l2, sizeof(l2)) == 0 && read_whole_file(fxh, &b, &lb) == 0 && a && b) {
                    CHECK(la == lb && la > 0 && memcmp(a, b, (size_t)la) == 0, "regeneration is byte-identical");
                } else {
                    CHECK(0, "regeneration is byte-identical");
                }
                free(a);
                free(b);
            }
        }
    }
    /* 4. case-collision guard
     * Not representable on case-insensitive filesystems: writing "X.PNG"
     * replaces "x.png" instead of creating a second colliding entry. */
#ifndef _WIN32
    {
        unsigned char *png;
        size_t len;
        char p[MAX_PATH_BUF], dirt[MAX_PATH_BUF];
        make_test_png(&png, &len, 8, 8);
        snprintf(p, sizeof(p), "%s/user added overlay.PNG", dirt_dir);
        write_whole_file(p, png, len);
        free(png);
        snprintf(dirt, sizeof(dirt), "%s/Textures/EchelonFX/LensDirt", root);
        CHECK(build_dirt_catalog(dirt, test_cat) != 0, "case-insensitive collision rejected");
        snprintf(p, sizeof(p), "%s/user added overlay.PNG", dirt_dir);
        remove(p);
    }
#else
    printf("SKIP: case-insensitive collision rejected (case-insensitive filesystem)\n");
#endif
    /* 5. missing standard is fatal */
    {
        char p[MAX_PATH_BUF], dirt[MAX_PATH_BUF];
        snprintf(p, sizeof(p), "%s/%s", dirt_dir, DIRT_STANDARD[2]);
        remove(p);
        snprintf(dirt, sizeof(dirt), "%s/Textures/EchelonFX/LensDirt", root);
        CHECK(build_dirt_catalog(dirt, test_cat) != 0, "missing shipped standard rejected");
    }
    /* 6. tier suffix contradicting the cube content is fatal */
    {
        char *cube;
        size_t len;
        char p[MAX_PATH_BUF];
        make_test_cube(&cube, &len, 17);
        snprintf(p, sizeof(p), "%s/Mismatch_33.cube", lut_dir);
        write_whole_file(p, (const unsigned char *)cube, len);
        free(cube);
        CHECK(build_lut_catalog(root, test_cat) != 0, "tier suffix / LUT_3D_SIZE mismatch rejected");
        remove(p);
    }
    /* 7. two files claiming the same family tier are fatal */
    {
        char *cube;
        size_t len;
        char p[MAX_PATH_BUF];
        make_test_cube(&cube, &len, 33);
        snprintf(p, sizeof(p), "%s/Dup_33.cube", lut_dir);
        write_whole_file(p, (const unsigned char *)cube, len);
        free(cube);
        snprintf(p, sizeof(p), "%s/Dup_033.cube", lut_dir);
        make_test_cube(&cube, &len, 33);
        write_whole_file(p, (const unsigned char *)cube, len);
        free(cube);
        CHECK(build_lut_catalog(root, test_cat) != 0, "duplicate family tier rejected");
        snprintf(p, sizeof(p), "%s/Dup_33.cube", lut_dir);
        remove(p);
        snprintf(p, sizeof(p), "%s/Dup_033.cube", lut_dir);
        remove(p);
    }

    /* 8. legacy generated/ layout migration + orphan panel policy */
    {
        char legacy[MAX_PATH_BUF], p[MAX_PATH_BUF];
        char d3[MAX_PATH_BUF], l3[MAX_PATH_BUF];
        unsigned char *png;
        size_t len;
        int gen_ok;
        /* restore the dirt fixture section 5 removed so generation can run */
        make_test_png(&png, &len, 61, 37);
        snprintf(p, sizeof(p), "%s/%s", dirt_dir, DIRT_STANDARD[2]);
        write_whole_file(p, png, len);
        /* an orphan panel in the shared folder must survive regeneration */
        snprintf(p, sizeof(p), "%s/Orphan_Panel.png", lut_dir);
        write_whole_file(p, png, len);
        free(png);
        /* a legacy generated/ folder holding only regenerable duplicates is
         * migrated away by the next mutating run */
        snprintf(legacy, sizeof(legacy), "%s/Textures/EchelonFX/LUTs/generated", root);
        snprintf(p, sizeof(p), "%s/EFX_FilmWarm_17.png", legacy);
        if (ensure_dir(legacy) == 0 && write_whole_file(p, (const unsigned char *)"legacy", 6) == 0) {
            gen_ok = (regenerate(root, test_cat, d3, sizeof(d3), l3, sizeof(l3)) == 0);
            CHECK(gen_ok, "regenerate succeeds with the legacy layout present");
            if (gen_ok)
                CHECK(!dir_exists(legacy), "legacy LUTs/generated folder migrated away when fully regenerable");
        }
        snprintf(p, sizeof(p), "%s/Orphan_Panel.png", lut_dir);
        CHECK(file_exists(p) == 1, "orphan panel in the shared folder is kept (never deleted)");
        remove(p);
    }

    printf("efx_catalog self-test: %d checks, %d failures\n", checks, failures);
    rmtree(root); /* best-effort cleanup (portable, all platforms) */
    free(test_cat);
    return failures ? 2 : 0;
}

/* ------------------------------------------------------------------ */
/* Watch mode                                                          */
/* ------------------------------------------------------------------ */

static void digest_extension_set(sha256_ctx *ctx, const char *root,
                                 const char *relative_dir, const char *extension,
                                 const char *tag)
{
    char dir[MAX_PATH_BUF], full[MAX_PATH_BUF];
    file_list files;
    int i;
    static const char missing[] = "<directory-unavailable>";
    snprintf(dir, sizeof(dir), "%s/%s", root, relative_dir);
    sha256_update(ctx, tag, strlen(tag) + 1);
    if (scan_dir(dir, extension, &files) < 0) {
        sha256_update(ctx, missing, sizeof(missing));
        return;
    }
    for (i = 0; i < files.count; i++) {
        char file_hash[65];
        sha256_update(ctx, files.names[i], strlen(files.names[i]) + 1);
        snprintf(full, sizeof(full), "%s/%s", dir, files.names[i]);
        if (sha256_file(full, file_hash) == 0)
            sha256_update(ctx, file_hash, sizeof(file_hash));
        else {
            static const char unreadable[] = "<file-unreadable>";
            sha256_update(ctx, unreadable, sizeof(unreadable));
        }
    }
    file_list_free(&files);
}

/* Watch mode hashes actual contents (not just names and lengths), including
 * PNG-only LUT atlases. Same-size edits and panel-only additions therefore
 * trigger regeneration. Hashing is streamed to keep peak memory bounded. */
static void folder_digest(const char *root, char dig[65])
{
    sha256_ctx ctx;
    unsigned char raw[32];
    sha256_init(&ctx);
    digest_extension_set(&ctx, root, DIRT_DIR_REL, ".png", "lens-dirt-png");
    digest_extension_set(&ctx, root, LUT_DIR_REL, ".cube", "lut-cube");
    digest_extension_set(&ctx, root, LUT_DIR_REL, ".png", "lut-png");
    sha256_final(&ctx, raw);
    sha256_hex_digest(raw, dig);
}

static int watch_loop(const char *root, int interval)
{
    char last_digest[65] = "";
    int first = 1;
    info("efx_catalog: watching %s and %s every %ds. Ctrl+C to stop.",
         DIRT_DIR_REL, LUT_DIR_REL, interval);
    for (;;) {
        char dig[65];
        folder_digest(root, dig);
        if (strcmp(dig, last_digest) != 0) {
            catalog cat;
            char dirt_path[MAX_PATH_BUF], lut_path[MAX_PATH_BUF];
            int rc = preflight_required_sources(root);
            if (rc != 0) return rc;
            rc = standardize_dirt_textures(root);
            if (rc != 0) return rc;
            rc = regenerate(root, &cat, dirt_path, sizeof(dirt_path), lut_path, sizeof(lut_path));
            if (rc != 0) return rc;
            /* Keep the digest captured before generation. Standardization or
             * edits made while this pass is running must differ at the next
             * poll and cause a second pass; storing the post-run digest here
             * could silently absorb a concurrent same-size source edit. */
            snprintf(last_digest, sizeof(last_digest), "%s", dig);
            if (!first) info("efx_catalog: change detected - catalog regenerated");
            first = 0;
            print_summary(&cat);
        }
#if defined(_WIN32)
        Sleep((DWORD)(interval * 1000));
#else
        sleep((unsigned)interval);
#endif
    }
}

/* ------------------------------------------------------------------ */
/* main                                                                */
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
    /* The exe may live anywhere inside the tree (Harness/tools/native/
     * efx_catalog, Harness/tools/bin, Shaders/EchelonFX/Tools - the shipped
     * portable build - or a local build directory): walk up until a directory
     * containing Shaders/EchelonFX is found. The corresponding loose texture
     * directories must also exist; a backup restores them as normal files.
     * Falls back to "." (pass --root explicitly). */
    snprintf(walk, sizeof(walk), "%s", exe);
    for (;;) {
        char *cut = strrchr(walk, '/');
        if (!cut) cut = strrchr(walk, '\\');
        if (!cut) break;
        *cut = 0;
        if (walk[0]) {
            char probe[MAX_PATH_BUF];
            snprintf(probe, sizeof(probe), "%s/Shaders/EchelonFX", walk);
            if (dir_exists(probe)) { snprintf(out, cap, "%s", walk); return; }
        }
    }
    snprintf(out, cap, ".");
}

static void print_help(void)
{
    printf("usage: efx_catalog [--root <dir>] [--check] [--self-test] [--watch <seconds>]\n"
           "                   [--quiet] [--version] [-h | --help]\n\n"
           "Generate the EchelonFX dirt and LUT selector headers from loose source assets.\n"
           "A mutating run validates all shipped dirt/.cube sources before resizing,\n"
           "standardizes LensDirt PNGs to 1920x1080, generates optimized atlas PNGs\n"
           "for every .cube, catalogs valid PNG-only LUT atlases, then rewrites both\n"
           "catalog headers. PNG-only LUT atlases must match supported slice-grid\n"
           "geometry (sizes 2..65); unrecognized PNGs are kept but not cataloged.\n\n"
           "--check       Verify generated outputs without modifying the live tree.\n"
           "--watch <s>   Poll source PNG/.cube contents and regenerate on change.\n"
           "--self-test   Run deterministic parser, catalog and resize integration tests.\n"
           "--root <dir>  Explicit project root (default: discover from executable path).\n"
           "--version     Print the source tool version.\n");
}

int main(int argc, char **argv)
{
    char root[MAX_PATH_BUF];
    int do_check = 0, do_selftest = 0, watch = 0, i;

    default_root(root, sizeof(root));
    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--version") == 0) {
            printf("efx_catalog %d\n", TOOL_VERSION);
            return 0;
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            print_help();
            return 0;
        } else if (strcmp(argv[i], "--root") == 0 && i + 1 < argc) {
            snprintf(root, sizeof(root), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--check") == 0) {
            do_check = 1;
        } else if (strcmp(argv[i], "--self-test") == 0) {
            do_selftest = 1;
        } else if (strcmp(argv[i], "--quiet") == 0) {
            g_quiet = 1;
        } else if (strcmp(argv[i], "--watch") == 0) {
            watch = (i + 1 < argc) ? atoi(argv[++i]) : 2;
            if (watch < 1) watch = 1;
        } else {
            return die_usage("unknown or incomplete argument");
        }
    }

    if (do_selftest) return run_self_test();
    if (!dir_exists(root))
        return die_env("codebase root does not exist: %s (pass --root)", root);
    /* Location independence: switch the working directory to the codebase
     * root and operate exclusively with root-relative paths from here on.
     * No drive letter or absolute prefix enters any path string afterwards,
     * so moving the whole tree to another drive or path cannot invalidate
     * anything. Works identically for a derived or an explicit --root (a
     * relative --root still resolves against the caller's working directory
     * because this is the process's first chdir). If chdir fails, fall back
     * to the previous behavior: paths built from the discovered root still
     * resolve. */
    if (efx_chdir(root) == 0)
        snprintf(root, sizeof(root), "%s", ".");
    if (!dir_exists(DIRT_DIR_REL) || !dir_exists(LUT_DIR_REL))
        return die_env("required loose runtime texture folders are missing (%s or %s); restore Textures/EchelonFX from a project backup", DIRT_DIR_REL, LUT_DIR_REL);
    if (watch > 0) return watch_loop(root, watch);
    if (do_check) return catalog_fresh(root);

    /* Runtime texture files are the only canonical source. Validate every
     * shipped baseline and every .cube before allowing the mutating resize
     * pass to touch any dirt PNG. Generated LUT PNGs are outputs, not source
     * prerequisites; they are rebuilt from their matching .cube files. */
    {
        int rc = preflight_required_sources(root);
        if (rc != 0) return rc;
        rc = standardize_dirt_textures(root);
        if (rc != 0) return rc;
    }

    {
        catalog cat;
        char dirt_path[MAX_PATH_BUF], lut_path[MAX_PATH_BUF];
        int rc = regenerate(root, &cat, dirt_path, sizeof(dirt_path), lut_path, sizeof(lut_path));
        if (rc != 0) return rc;
        info("efx_catalog: catalogs generated -> %s, %s", dirt_path, lut_path);
        print_summary(&cat);
    }
    return 0;
}
